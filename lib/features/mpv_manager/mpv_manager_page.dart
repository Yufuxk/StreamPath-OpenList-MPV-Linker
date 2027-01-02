import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';

import '../../presentation/theme/app_theme.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../../core/errors/app_exception.dart';
import '../../core/utils/window_exit_guard.dart';
import '../../data/models/app_language.dart';
import '../../data/models/mpv_scheme.dart';
import '../../data/models/player_config.dart';
import '../../data/models/playback_media_info.dart';
import '../../domain/services/windows_folder_picker.dart';
import '../../domain/services/diagnostic_service.dart';
import '../../domain/services/playback_startup_trace.dart';
import '../../presentation/localization/app_localizations.dart';
import '../../presentation/localization/app_text.dart';
import '../../presentation/controllers/smooth_wheel_scroll_controller.dart';
import '../../presentation/theme/glass_tokens.dart';
import '../../presentation/widgets/clipboard_history_menu.dart';
import '../../presentation/widgets/code_highlight/code_highlight.dart';
import '../../presentation/widgets/directory_scroll_view.dart';
import '../../presentation/widgets/film_library_layout.dart';
import '../../presentation/widgets/film_segmented_control.dart';
import '../../presentation/widgets/glass_dialog.dart';
import '../../presentation/widgets/glass_surface.dart';
import '../../presentation/widgets/settings_group_card.dart';
import '../../presentation/widgets/section_switcher.dart';
import '../../presentation/widgets/sp_control_bar.dart';
import '../../presentation/widgets/sp_controls.dart';
import '../../presentation/widgets/sp_dialog.dart';
import '../../presentation/widgets/sp_font_picker.dart';
import '../../presentation/widgets/sp_icons.dart';
import '../../presentation/widgets/sp_menu.dart';
import '../../presentation/widgets/sp_notice.dart';
import '../../presentation/widgets/sp_reorderable.dart';
import '../../presentation/widgets/sp_search_field.dart';
import 'mpv_document.dart';
import 'mpv_diagnostics.dart';
import 'mpv_file_draft.dart';
import 'mpv_file_store.dart';
import 'mpv_installation.dart';
import 'mpv_launch_preview.dart';
import 'mpv_option_guides.dart';
import 'mpv_parameter_validation.dart';
import 'mpv_resource_import.dart';
import 'mpv_script_schema.dart';
import 'mpv_text_diff.dart';
import 'mpv_trial_plan.dart';
import 'mpv_trial_session.dart';

part 'mpv_parameter_editor.dart';
part 'mpv_parameter_catalog.dart';
part 'mpv_profiles.dart';
part 'mpv_import_ui.dart';
part 'mpv_resources.dart';
part 'mpv_shortcut_editor.dart';
part 'mpv_shortcut_menu.dart';
part 'mpv_scheme_workspace.dart';
part 'mpv_trial_workspace.dart';

enum _Tab { overview, options, input, scripts, shaders, history, schemes }

enum _DraftExit { save, discard }

typedef _FieldAddress = (String path, int line, bool menu);
typedef _FieldInput = ({String value, String? error, bool pending});

const _labels = ['概览', 'MPV 参数', '快捷键', '本地插件', '着色器', '更改记录', '配置方案'];

CodeLanguage _mpvCodeLanguage(String path, MpvDocumentKind kind) =>
    switch (kind) {
      MpvDocumentKind.options => CodeLanguage.configuration,
      MpvDocumentKind.input => CodeLanguage.inputBindings,
      MpvDocumentKind.scriptOptions => CodeLanguage.scriptOptions,
      MpvDocumentKind.source => CodeLanguage.fromPath(path),
    };

Widget _mpvDiffText(BuildContext context, String diff, CodeLanguage language) =>
    diff.isEmpty
    ? SelectableText(
        context.l10n.text('没有内容变化'),
        contextMenuBuilder: buildSPTextSelectionMenu,
      )
    : CodeText(diff, language: language, isDiff: true);

Widget _mpvDiffViewport(String diff, CodeLanguage language, {Widget? header}) =>
    DirectoryScrollView(
      builder: (controller) =>
          shouldDeferCodeHighlight(diff, language, isDiff: true)
          ? DeferredCodeView(
              diff,
              language: language,
              controller: controller,
              isDiff: true,
              header: header,
            )
          : SingleChildScrollView(
              controller: controller,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ?header,
                  Builder(
                    builder: (context) => _mpvDiffText(context, diff, language),
                  ),
                ],
              ),
            ),
    );

class MpvManagerPage extends StatefulWidget {
  const MpvManagerPage({
    super.key,
    required this.player,
    required this.store,
    this.initialInstallation,
    this.probeFactory,
    this.exitGuards,
    this.previewPlayer,
    this.onSchemesChanged,
  });
  final PlayerConfig player;
  final MpvFileStore store;
  final MpvInstallationContext? initialInstallation;
  final MpvCapabilityProbe Function()? probeFactory;
  final Set<WindowExitGuard>? exitGuards;
  final PlayerConfig? previewPlayer;
  final ValueChanged<MpvSchemeSettings>? onSchemesChanged;
  @override
  State<MpvManagerPage> createState() => _MpvManagerPageState();
}

class _MpvManagerPageState extends State<MpvManagerPage> {
  _Tab _tab = _Tab.overview;
  _Tab _contentTab = _Tab.overview;
  MpvInstallationContext? _installation;
  MpvDocumentSnapshot? _document;
  final _drafts = <String, MpvFileDraft>{};
  final _fieldInputs = <_FieldAddress, _FieldInput>{};
  final _parameters = <String, _ParameterView>{};
  MpvCapabilities? _capabilities;
  MpvCapabilityProbe? _probe;
  MpvCapabilityProbe? _detailProbe;
  final _optionDetails = <String, MpvOptionInfo?>{};
  bool _probingOptions = false;
  String? _crossFileQuery;
  double _crossFileScroll = 0;
  int? _locatedShortcutLine;
  final _shortcutAnchor = GlobalKey();
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _watchDebounce;
  final _search = TextEditingController();
  final _scriptSearch = TextEditingController();
  final _scriptListScroll = ScrollController();
  final _scriptDetailsAnchor = GlobalKey();
  final _scriptConfigAnchor = GlobalKey();
  final _searchFocus = FocusNode();
  String? _error, _probeError, _browseRoot;
  bool _loading = true, _busy = false, _external = false;
  bool _confirmingExit = false;
  ({MpvFileDraft draft, TextEditingValue value})? _sourceBuffer;
  late final WindowExitGuard _exitGuard = (
    needsDecision: _needsExitDecision,
    confirm: _confirmExit,
  );
  String? _lastParameterFile, _lastShortcutFile;
  String? _scriptPath;
  String? _scriptRevealPath;
  bool _independentScriptOptions = false;
  bool? _scriptLoadFilter, _scriptDisabledFilter;
  MpvScriptLoad? _pendingScriptLoad;
  String? _selectedShaderPath;
  (String, String, int, int)? _shaderLookupKey;
  Future<Map<String, (String?, bool)>>? _shaderLookup;
  _ParameterMode _parameterMode = _ParameterMode.form;
  bool _parameterLocationCollapsed = false;
  int _generation = 0, _block = 0;
  int _documentGeneration = 0;
  int _mediaContext = 0;
  MpvMediaCategory? _previewCategory;
  late MpvSchemeSettings _schemes =
      (widget.previewPlayer ?? widget.player).mpvSchemes;
  String? _selectedSchemeId;
  _SchemePane _schemePane = _SchemePane.settings;
  Future<List<MpvDiagnostic>>? _diagnostics;
  Map<String, String>? _checkedDrafts;
  String? _trialVideo;
  MpvTrialSource _trialSource = MpvTrialSource.saved;
  Future<({MpvTrialPlan? plan, String? error})>? _trialPreview;
  Map<String, String>? _trialDraftVersions;
  MpvTrialSession? _trialSession;
  MpvTrialPlan? _runningTrial;
  MpvTrialState? _trialState;
  final _trialLogs = <MpvTrialLog>[];
  MpvTrialLogLevel? _trialMinimumLevel;
  Timer? _trialLogRefresh;
  Future<void> Function()? _stopParameterCheck;
  String _category = '全部参数';
  String _commandCategory = '全部命令';
  List<MpvHistoryEntry> _history = [];

  @override
  void initState() {
    super.initState();
    widget.exitGuards?.add(_exitGuard);
    _installation = widget.initialInstallation;
    unawaited(_scan());
  }

  @override
  void dispose() {
    widget.exitGuards?.remove(_exitGuard);
    _generation++;
    unawaited(_watch?.cancel());
    unawaited(_probe?.close());
    unawaited(_detailProbe?.close());
    _watchDebounce?.cancel();
    _trialLogRefresh?.cancel();
    unawaited(_trialSession?.stop());
    unawaited(_stopParameterCheck?.call());
    _search.dispose();
    _scriptSearch.dispose();
    _scriptListScroll.dispose();
    _searchFocus.dispose();
    for (final view in _parameters.values) {
      view.dispose();
    }
    super.dispose();
  }

  Future<void> _scan() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
      _capabilities = null;
      _probeError = null;
      _probingOptions =
          widget.initialInstallation == null || widget.probeFactory != null;
      _optionDetails.clear();
      _diagnostics = null;
    });
    await _probe?.close();
    await _detailProbe?.close();
    try {
      var installation =
          widget.initialInstallation ??
          await discoverMpv(
            widget.player,
            browseRoot: _browseRoot,
            mediaInfo: switch (_mediaContext) {
              1 => const PlaybackMediaInfo(isSeries: false, isAnime: false),
              2 => const PlaybackMediaInfo(isSeries: true, isAnime: false),
              3 => const PlaybackMediaInfo(isSeries: false, isAnime: true),
              4 => const PlaybackMediaInfo(isSeries: true, isAnime: true),
              _ => null,
            },
          );
      final associations = await widget.store.associations();
      final files = [...installation.files];
      final scripts = installation.scripts.map((script) {
        final config =
            associations[mpvScriptAssociationKey(script.path)] ??
            script.configPath;
        if (config != null &&
            !files.any((file) => p.equals(file.path, config))) {
          files.add(
            MpvManagedFile(
              config,
              MpvDocumentKind.scriptOptions,
              'script-opts',
              exists: File(config).existsSync(),
            ),
          );
        }
        return MpvLocalScript(
          script.path,
          script.source,
          script.automatic,
          script.explicit,
          config,
          schema: script.schema,
          loads: script.loads,
        );
      }).toList();
      installation = MpvInstallationContext(
        installation.executable,
        installation.roots,
        files,
        scripts,
        installation.shaders,
        installation.configDisabled,
        installation.diagnostics,
      );
      final history = await widget.store.history();
      if (!mounted || generation != _generation) return;
      setState(() {
        _installation = installation;
        _history = history;
        _loading = false;
      });
      final previous = switch (_tab) {
        _Tab.options => _lastParameterFile,
        _Tab.input => _lastShortcutFile,
        _ => _document?.path,
      };
      final tabFiles = _tabFiles;
      if (tabFiles.isNotEmpty) {
        await _open(
          tabFiles.firstWhere(
            (f) => f.path == previous,
            orElse: () => _preferredFile(tabFiles),
          ),
        );
      }
      if (!mounted || generation != _generation) return;
      if (_probingOptions) {
        final probe = widget.probeFactory?.call() ?? MpvCapabilityProbe();
        _probe = probe;
        final keys = mpvOptionGuides.keys.toSet();
        try {
          final capabilities = await probe.read(installation.executable, keys);
          if (mounted && generation == _generation) {
            setState(() {
              _capabilities = capabilities;
              _probeError = null;
              _probingOptions = false;
            });
          }
        } on Object catch (error) {
          if (mounted && generation == _generation) {
            setState(() {
              _probeError = _message(error);
              _probingOptions = false;
            });
          }
        }
      }
    } on Object catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _loading = false;
          _error = _message(error);
        });
      }
    }
  }

  void _updateParameter(VoidCallback change) => setState(change);

  List<MpvManagedFile> get _tabFiles => switch (_contentTab) {
    _Tab.options =>
      _installation?.files
              .where((f) => f.kind == MpvDocumentKind.options)
              .toList() ??
          [],
    _Tab.input =>
      _installation?.files
              .where((f) => f.kind == MpvDocumentKind.input)
              .toList() ??
          [],
    _Tab.scripts => _scriptOptionFiles,
    _Tab.shaders =>
      _installation?.files
              .where((f) => f.kind == MpvDocumentKind.options)
              .toList() ??
          [],
    _ => [],
  };

  MpvFileDraft? get _activeDraft {
    final document = _document;
    return document == null ? null : _drafts[p.canonicalize(document.path)];
  }

  bool _hasInvalidFormFields(MpvFileDraft draft) {
    final path = p.canonicalize(draft.document.path);
    return _fieldInputs.entries.any(
      (input) => input.key.$1 == path && input.value.pending,
    );
  }

  _ParameterView? _parameterView(MpvFileDraft draft) =>
      _parameters[p.canonicalize(draft.document.path)];

  bool _hasInvalidFields(MpvFileDraft draft) =>
      _hasInvalidFormFields(draft) ||
      (_parameterView(draft)?.composing ?? false);

  void _clearFieldInputs(String path) {
    final key = p.canonicalize(path);
    _fieldInputs.removeWhere((field, _) => field.$1 == key);
  }

  bool _hasChanges(MpvFileDraft draft) =>
      draft.isDirty || _hasInvalidFields(draft);

  MpvFileDraft _useDisk(MpvDocumentSnapshot disk, {bool discard = false}) {
    final key = p.canonicalize(disk.path);
    final existing = _drafts[key];
    if (!discard &&
        existing != null &&
        (_hasChanges(existing) || existing.matchesDisk(disk))) {
      return existing;
    }
    _clearFieldInputs(disk.path);
    return _drafts[key] = MpvFileDraft(disk);
  }

  Future<void> _open(MpvManagedFile file, {bool discard = false}) async {
    final generation = ++_documentGeneration;
    await _watch?.cancel();
    _watch = null;
    final document = await widget.store.load(file.path, file.kind);
    if (!mounted || generation != _documentGeneration) return;
    final draft = _useDisk(document, discard: discard);
    setState(() {
      _rememberParameterLocation();
      _document = draft.document;
      _block = 0;
      _commandCategory = '全部命令';
      _locatedShortcutLine = null;
      _external = !draft.matchesDisk(document);
      if (_contentTab == _Tab.options || _contentTab == _Tab.input) {
        if (!discard && _contentTab == _Tab.options) {
          _lastParameterFile = file.path;
        }
        if (!discard && _contentTab == _Tab.input) {
          _lastShortcutFile = file.path;
        }
        final view = _parameters.putIfAbsent(
          p.canonicalize(document.path),
          () => _ParameterView(draft.document),
        );
        if (discard) view.composing = false;
        if (!view.composing) view.syncSource(draft.document.text ?? '');
        _block = view.block;
        if (_contentTab == _Tab.options) _category = view.category;
        if (_contentTab == _Tab.input &&
            draft.document.entries.any(
              (line) => _inputCategory(line) == view.category,
            )) {
          _commandCategory = view.category;
        }
        if (view.checkedRevision != draft.document.revision) {
          view.checkedShortcuts.clear();
        }
        _search.value = view.search;
        _validateBlock(draft.document);
        _refreshChangedLines(draft, view);
      }
    });
    final parent = File(document.path).parent;
    if (parent.existsSync()) {
      _watch = parent.watch().listen(
        (_) {
          _watchDebounce?.cancel();
          _watchDebounce = Timer(
            const Duration(milliseconds: 180),
            () => unawaited(_checkExternal()),
          );
        },
        onError: (Object error) {
          if (mounted) _notice(_message(error));
        },
      );
    }
  }

  Future<void> _checkExternal() async {
    final draft = _activeDraft;
    if (!mounted || draft == null || _busy) return;
    final baseline = draft.baseline;
    try {
      final fresh = await widget.store.load(baseline.path, baseline.kind);
      if (mounted &&
          !_busy &&
          identical(draft, _activeDraft) &&
          identical(baseline, draft.baseline)) {
        final external = !draft.matchesDisk(fresh);
        if (external != _external) setState(() => _external = external);
      }
    } on FileSystemException catch (error) {
      if (mounted) _notice(_message(error));
    }
  }

  String _message(Object error) {
    if (error is Error) Error.throwWithStackTrace(error, StackTrace.current);
    final code = error is MpvManagerException ? error.code : 'io';
    return switch (code) {
      'busy' => '记录操作尚未完成，请稍后再试。',
      'conflict' => '文件已在外部修改，草稿已保留。',
      'staleDraft' => '草稿已更新，请从当前内容重新操作。',
      'invalidField' => '请先完成或撤销当前文件中无效的输入。',
      'draftInUse' => '请先保存或放弃此文件的草稿。',
      'encoding' => '文件不是有效 UTF-8，已保留原文件并设为只读。',
      'executable' => '无法解析 MPV，请先保存有效的播放器路径。',
      'probe' => '无法读取 MPV 参数信息，可继续使用文本编辑。',
      'singleLine' || 'commandComment' || 'key' => '输入格式无效，请检查参数名、命令和换行。',
      'destinationExists' => '目标文件已存在，未覆盖任何文件。',
      'scriptLink' => '链接脚本请在加载声明中管理，不能直接重命名。',
      'scriptReferenced' => '该脚本有显式加载声明，请先处理相关配置。',
      'archiveFailed' => '文件已写入，但历史归档失败；请检查同目录的恢复文件。',
      'historyReadFailed' => '文件已写入，但无法刷新更改记录。',
      'globalProfile' => '[default] 用于恢复全局设置。',
      'probeChanged' => 'MPV 版本已变化，请重新扫描。',
      'menuPath' => '菜单路径或命令无效，请检查层级与引号。',
      'replaceFailed' => '文件替换失败，请检查权限、占用及同目录的恢复文件。',
      _ => '操作失败，请检查文件是否存在、目录权限和磁盘空间。',
    };
  }

  void _notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(message)));
    }
  }

  Future<void> _stage(
    MpvDocumentSnapshot document,
    List<MpvTextEdit> edits,
  ) async {
    if (_busy) throw const MpvManagerException('busy');
    final draft = _drafts[p.canonicalize(document.path)]!;
    if (_hasInvalidFields(draft)) {
      throw const MpvManagerException('invalidField');
    }
    if (draft.apply(document, edits)) {
      setState(() {
        _clearFieldInputs(document.path);
        _syncDocument(draft);
      });
    }
  }

  void _syncDocument(MpvFileDraft draft) {
    final view = _parameterView(draft);
    if (view != null) {
      if (!view.composing) view.syncSource(draft.document.text ?? '');
      _refreshChangedLines(draft, view);
      if (view.checkedRevision != draft.document.revision) {
        view.checkedShortcuts.clear();
      }
    }
    if (!identical(draft, _activeDraft)) return;
    final fresh = _document = draft.document;
    _validateBlock(fresh);
    if (fresh.kind == MpvDocumentKind.input &&
        !fresh.entries.any(
          (line) => _inputCategory(line) == _commandCategory,
        )) {
      _commandCategory = '全部命令';
    }
  }

  void _validateBlock(MpvDocumentSnapshot fresh) {
    if (_block != 0 &&
        !fresh.lines.any(
          (line) => line.kind == MpvLineKind.section && line.block == _block,
        )) {
      _block = 0;
    }
  }

  Future<void> _saveDrafts(List<MpvFileDraft> drafts) async {
    if (_busy) throw const MpvManagerException('busy');
    setState(() => _busy = true);
    var savedAny = false;
    try {
      for (final draft in drafts) {
        if (_hasInvalidFields(draft)) {
          throw const MpvManagerException('invalidField');
        }
        if (!draft.isDirty) continue;
        final document = draft.document;
        late final MpvDocumentSnapshot saved;
        try {
          saved = await widget.store.commit(
            draft.baseline,
            draft.editsForSave(),
          );
        } on MpvManagerException catch (error) {
          if (error.code == 'conflict' && identical(draft, _activeDraft)) {
            if (mounted) setState(() => _external = true);
          }
          if (error.code == 'archiveFailed') {
            // 文件已经发布，采用本次写入值作为基线。
            draft.markSaved(
              MpvDocumentSnapshot.parse(
                document.path,
                document.bytes,
                document.kind,
              ),
            );
            if (mounted) {
              setState(() {
                _clearFieldInputs(document.path);
                _syncDocument(draft);
                if (identical(draft, _activeDraft)) _external = false;
              });
            }
          }
          rethrow;
        }
        draft.markSaved(saved);
        savedAny = true;
        if (!mounted) return;
        setState(() {
          _clearFieldInputs(saved.path);
          _syncDocument(draft);
          if (identical(draft, _activeDraft)) _external = false;
        });
        try {
          final history = await widget.store.history();
          if (!mounted) return;
          setState(() => _history = history);
        } on FileSystemException {
          throw const MpvManagerException('historyReadFailed');
        } on FormatException {
          throw const MpvManagerException('historyReadFailed');
        }
      }
      if (savedAny) _notice('已保存，重新启动播放器后生效。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _undo(MpvFileDraft draft) {
    if (_busy) return;
    setState(() {
      final pending = _hasInvalidFields(draft);
      _clearFieldInputs(draft.document.path);
      if (pending) {
        draft.endEditGroup();
        final view = _parameterView(draft);
        if (view != null && view.composing) {
          view.composing = false;
          view.syncSource(draft.document.text!);
        }
      } else if (draft.canUndo) {
        draft.undo();
        _syncDocument(draft);
      }
    });
  }

  void _redo(MpvFileDraft draft) {
    if (_busy || _hasInvalidFields(draft) || !draft.canRedo) return;
    setState(() {
      _clearFieldInputs(draft.document.path);
      draft.redo();
      _syncDocument(draft);
    });
  }

  Future<void> _reload(MpvFileDraft draft) async {
    if (_hasChanges(draft) && await _confirm('放弃此文件草稿并重新加载？') != true) {
      return;
    }
    if (!mounted) return;
    final doc = draft.document;
    await _open(MpvManagedFile(doc.path, doc.kind, ''), discard: true);
  }

  bool get _sourceBufferChanged {
    final buffer = _sourceBuffer;
    return buffer != null &&
        (buffer.value.text != buffer.draft.document.text ||
            !buffer.value.composing.isCollapsed);
  }

  bool _needsExitDecision() =>
      mounted &&
      (_busy ||
          _trialSession != null ||
          _stopParameterCheck != null ||
          _sourceBufferChanged ||
          _confirmingExit ||
          _drafts.values.any(_hasChanges));

  Future<void> _leaveRoute() async {
    if (await _confirmExit() && mounted) Navigator.of(context).pop();
  }

  Future<bool> _confirmExit() async {
    if (!mounted) return true;
    if (_busy || _confirmingExit) return false;
    await _stopParameterCheck?.call();
    await _trialSession?.stop();
    if (!mounted) return true;
    final buffer = _sourceBufferChanged ? _sourceBuffer : null;
    final changed = {
      ..._drafts.values.where(_hasChanges),
      if (buffer != null) buffer.draft,
    }.toList();
    if (changed.isEmpty) return true;
    _confirmingExit = true;
    try {
      late Future<_DraftExit?> transition;
      final action = await showGlassDialog<_DraftExit>(
        context: context,
        builder: (dialogContext) {
          transition = ModalRoute.of<_DraftExit>(dialogContext)!.completed;
          return SPDialog(
            title: const AppText('未保存的文件'),
            content: DirectoryScrollView(
              builder: (controller) => SingleChildScrollView(
                controller: controller,
                child: SelectableText(
                  changed.map((draft) => draft.document.path).join('\n'),
                  contextMenuBuilder: buildSPTextSelectionMenu,
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const AppText('取消'),
              ),
              TextButton(
                onPressed: () =>
                    Navigator.of(dialogContext).pop(_DraftExit.discard),
                child: const AppText('放弃并离开'),
              ),
              FilledButton(
                onPressed: () =>
                    Navigator.of(dialogContext).pop(_DraftExit.save),
                child: const AppText('保存并离开'),
              ),
            ],
          );
        },
      );
      if (action == null) return false;
      await transition;
      if (!mounted) return true;
      if (action == _DraftExit.save) {
        if (buffer != null) {
          if (!buffer.value.composing.isCollapsed) {
            throw const MpvManagerException('invalidField');
          }
          final document = buffer.draft.document;
          await _stage(document, document.replaceText(buffer.value.text));
        }
        await _saveDrafts(changed);
      }
      return true;
    } on MpvManagerException catch (error) {
      await _showExitSaveResult(changed, _message(error));
      return false;
    } on FileSystemException catch (error) {
      await _showExitSaveResult(changed, _message(error));
      return false;
    } finally {
      _confirmingExit = false;
    }
  }

  Future<void> _showExitSaveResult(
    List<MpvFileDraft> attempted,
    String error,
  ) async {
    if (!mounted) return;
    if (attempted.length == 1) {
      _notice(error);
      return;
    }
    final saved = <String>[], pending = <String>[];
    for (final draft in attempted) {
      final hasBuffer = _sourceBuffer?.draft == draft && _sourceBufferChanged;
      (_hasChanges(draft) || hasBuffer ? pending : saved).add(
        draft.document.path,
      );
    }
    final message = [
      context.l10n.text(error),
      if (saved.isNotEmpty) ...['', context.l10n.text('已写入的文件'), ...saved],
      if (pending.isNotEmpty) ...['', context.l10n.text('未保存的文件'), ...pending],
    ].join('\n');
    await showGlassDialog<void>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('文件保存结果'),
        content: DirectoryScrollView(
          builder: (controller) => SingleChildScrollView(
            controller: controller,
            child: SelectableText(
              message,
              contextMenuBuilder: buildSPTextSelectionMenu,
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
  }

  Future<void> _perform(Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (error) {
      if (mounted) _notice(_message(error));
    }
  }

  void _select(_Tab tab) {
    if (_tab == tab) return;
    _activeDraft?.endEditGroup();
    _documentGeneration++;
    setState(() => _tab = tab);
  }

  void _activate(_Tab tab) {
    if (!mounted || tab != _tab) return;
    setState(() {
      _rememberParameterLocation();
      _contentTab = tab;
      _document = null;
      _search.clear();
    });
    final scriptLoad = _pendingScriptLoad;
    _pendingScriptLoad = null;
    if (tab == _Tab.options && scriptLoad != null) {
      unawaited(_perform(() => _openScriptLoad(scriptLoad)));
      return;
    }
    final files = _tabFiles;
    if (files.isNotEmpty) {
      final file = tab == _Tab.options || tab == _Tab.input
          ? files.firstWhere(
              (file) =>
                  file.path ==
                  (tab == _Tab.options
                      ? _lastParameterFile
                      : _lastShortcutFile),
              orElse: () => _preferredFile(files),
            )
          : _preferredFile(files);
      unawaited(_perform(() => _open(file)));
    }
  }

  MpvManagedFile _preferredFile(List<MpvManagedFile> files) {
    final main = files.where((file) => file.origin == 'mpv.conf');
    return main.isEmpty ? files.first : main.last;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<void>(
      canPop: !_needsExitDecision(),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leaveRoute());
      },
      child: FocusScope(
        autofocus: true,
        onKeyEvent: (_, event) => _handleDraftShortcut(event),
        child: _scaffold(),
      ),
    );
  }

  KeyEventResult _handleDraftShortcut(KeyEvent event) {
    final draft = _activeDraft;
    if (draft == null || _tab != _contentTab) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (const SingleActivator(
      LogicalKeyboardKey.keyS,
      control: true,
    ).accepts(event, keyboard)) {
      if (_hasChanges(draft) && !_busy) {
        unawaited(_perform(() => _saveDrafts([draft])));
      }
      return KeyEventResult.handled;
    }
    if (_searchFocus.hasFocus) return KeyEventResult.ignored;
    if (const SingleActivator(
      LogicalKeyboardKey.keyZ,
      control: true,
    ).accepts(event, keyboard)) {
      _undo(draft);
      return KeyEventResult.handled;
    }
    if (const SingleActivator(
      LogicalKeyboardKey.keyY,
      control: true,
    ).accepts(event, keyboard)) {
      _redo(draft);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _scaffold() {
    return Scaffold(
      appBar: FilmSubpageAppBar(
        sidebarInset: 0,
        backgroundColor:
            Theme.of(context).appBarTheme.backgroundColor ?? Colors.transparent,
        title: const AppText('MPV 本地管理器'),
        actions: [
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 10),
            child: Center(
              child: SPButton(
                onPressed: _loading || _busy || _tab != _contentTab
                    ? null
                    : _scan,
                icon: const Icon(SPIcons.refresh, size: 16),
                label: const AppText('重新扫描'),
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(),
                child: LayoutBuilder(
                  builder: (context, constraints) => SizedBox(
                    height: MediaQuery.textScalerOf(context).scale(14) + 42,
                    child: DirectoryScrollView(
                      scrollDirection: Axis.horizontal,
                      builder: (controller) => SingleChildScrollView(
                        controller: controller,
                        scrollDirection: Axis.horizontal,
                        child: Align(
                          alignment: Alignment.center,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minWidth: constraints.maxWidth,
                            ),
                            child: FilmSegmentedControl<_Tab>(
                              segments: [
                                for (final tab in _Tab.values)
                                  ButtonSegment(
                                    value: tab,
                                    label: AppText(
                                      _labels[tab.index],
                                      textAlign: TextAlign.center,
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontFamily: Theme.of(
                                          context,
                                        ).textTheme.labelLarge?.fontFamily,
                                        fontSize: 14,
                                        fontWeight: AppTheme.fontWeight(
                                          context,
                                          FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                              selected: _tab,
                              onSelectionChanged: _busy ? (_) {} : _select,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            child: StreamPathSectionSwitcher<_Tab>(
              selected: _tab,
              order: _Tab.values,
              shellBuilder: (_, _) => const SizedBox.expand(),
              contentBuilder: (_, tab) =>
                  tab == _contentTab ? _body() : const SizedBox.expand(),
              onSettled: (tab) => scheduleMicrotask(() => _activate(tab)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    if (_contentTab == _Tab.schemes) return _schemesWorkspace();
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) return Center(child: AppText(_error!));
    if (_contentTab != _Tab.scripts &&
        _tabFiles.isNotEmpty &&
        _document == null) {
      return const SizedBox.expand();
    }
    if (_contentTab == _Tab.options) return _parameterWorkspace();
    if (_contentTab == _Tab.scripts) return _scriptWorkspace();
    if (_contentTab == _Tab.input && _activeDraft != null) {
      final draft = _activeDraft!;
      final view = _parameterView(draft)!;
      if (view.shortcutMode != _ShortcutMode.bindings) {
        return _shortcutWorkspace(draft, view);
      }
    }
    return DirectoryScrollView(
      key: ValueKey(_tab),
      controller: _contentTab == _Tab.input && _activeDraft != null
          ? _parameterView(_activeDraft!)?.formScroll
          : null,
      builder: (controller) => ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
        children: [
          for (final child in _content())
            Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1200),
                child: SizedBox(width: double.infinity, child: child),
              ),
            ),
        ],
      ),
    );
  }

  void _rememberParameterLocation() {
    final draft = _activeDraft;
    if (draft == null ||
        (_contentTab != _Tab.options && _contentTab != _Tab.input)) {
      return;
    }
    final view = _parameterView(draft);
    if (view == null) return;
    view.block = _block;
    view.category = _contentTab == _Tab.input ? _commandCategory : _category;
    view.search = _search.value;
  }

  void _refreshChangedLines(MpvFileDraft draft, _ParameterView view) {
    final key = '${draft.baseline.revision}:${draft.document.revision}';
    if (key == view.changeKey) return;
    view.changeKey = key;
    view.changeTimer?.cancel();
    if (!draft.isDirty) {
      view.changedLines.value = const {};
      return;
    }
    final before = draft.baseline.text!, after = draft.document.text!;
    view.changeTimer = Timer(const Duration(milliseconds: 160), () async {
      final lines = await mpvChangedLines(before, after);
      if (mounted && view.changeKey == key) view.changedLines.value = lines;
    });
  }

  void _onParameterSource(
    MpvFileDraft draft,
    _ParameterView view,
    TextEditingValue value,
  ) {
    if (_busy || _hasInvalidFormFields(draft)) return;
    if (!value.composing.isCollapsed) {
      if (!view.composing) setState(() => view.composing = true);
      return;
    }
    final composed = view.composing;
    view.composing = false;
    final base = draft.editBase(_sourceEditGroup);
    final changed = draft.apply(
      base,
      base.replaceText(value.text),
      group: _sourceEditGroup,
    );
    if (changed || composed) {
      setState(() {
        view.selectedLine = _lineForSelection(
          draft.document,
          value.selection,
        )?.number;
        view.revealLine = null;
        _syncDocument(draft);
      });
    }
  }

  MpvLine? _lineForSelection(MpvDocumentSnapshot doc, TextSelection selection) {
    if (!selection.isValid || doc.lines.isEmpty) return null;
    final offset =
        utf8.encode(doc.text!.substring(0, selection.extentOffset)).length +
        (doc.hasBom ? 3 : 0);
    for (final line in doc.lines) {
      if (offset < line.end || offset == line.contentEnd) return line;
    }
    return null;
  }

  void _setParameterMode(MpvFileDraft draft, _ParameterMode mode) {
    if (_parameterMode == mode) return;
    draft.endEditGroup();
    setState(() {
      _parameterMode = mode;
      if (mode != _ParameterMode.split) {
        _parameterView(draft)!.preferSourceWhenStackedIsTooShort =
            mode == _ParameterMode.source;
      }
    });
  }

  void _locateSource(MpvFileDraft draft, _ParameterView view, MpvLine line) {
    if (view.composing) return;
    if (draft.document.kind == MpvDocumentKind.input) {
      _switchShortcutView(draft, _ShortcutMode.source);
    } else if (_parameterMode == _ParameterMode.form) {
      _setParameterMode(draft, _ParameterMode.source);
    }
    final doc = draft.document;
    final start = _sourceOffset(doc, line.start);
    final end = _sourceOffset(doc, line.contentEnd);
    view.source.selection = TextSelection(baseOffset: start, extentOffset: end);
    setState(() {
      view.selectedLine = line.number;
      view.preferSourceWhenStackedIsTooShort = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(draft, _activeDraft)) {
        view.sourceFocus.requestFocus();
      }
    });
  }

  int _sourceOffset(MpvDocumentSnapshot doc, int end) {
    var offset = 0;
    // 文档字节已验证为 UTF-8，四字节字符在编辑器中占两个代码单元。
    for (var i = doc.hasBom ? 3 : 0; i < end; i++) {
      final byte = doc.bytes[i];
      if (byte & 0xc0 != 0x80) offset += byte >= 0xf0 ? 2 : 1;
    }
    return offset;
  }

  void _locateForm(MpvFileDraft draft, _ParameterView view) {
    if (view.composing) return;
    final line = _lineForSelection(draft.document, view.source.selection);
    if (line == null || line.kind != MpvLineKind.entry) {
      _notice('光标所在行没有可定位的参数。');
      return;
    }
    if (_parameterMode == _ParameterMode.source) {
      _setParameterMode(draft, _ParameterMode.form);
    }
    setState(() {
      _block = line.block;
      view.list = _ParameterList.configured;
      view.selectedLine = line.number;
      view.revealLine = line.number;
      view.formTarget = line.number;
      view.preferSourceWhenStackedIsTooShort = false;
    });
  }

  Widget _parameterWorkspace() {
    final draft = _activeDraft;
    if (draft == null) {
      return const Center(child: AppText('没有找到可管理的文件。'));
    }
    final doc = draft.document;
    final view = _parameterView(draft)!;
    final invalid = doc.lines
        .where((line) => line.kind == MpvLineKind.invalid)
        .toList();
    final formDisabled =
        _busy || _external || view.composing || invalid.isNotEmpty;
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppTheme.pageInset,
        8,
        AppTheme.pageInset,
        AppTheme.pageInset,
      ),
      child: LayoutBuilder(
        key: const ValueKey('mpv-parameter-workspace'),
        builder: (context, constraints) {
          final side =
              constraints.maxWidth >= 920 * scale &&
              !_parameterLocationCollapsed;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SPControlBar(
                key: const ValueKey('mpv-parameter-toolbar'),
                maxWidth: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        spacing: 24,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Wrap(
                            spacing: 16,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final mode in _ParameterMode.values)
                                    SPButton.dialog(
                                      selected: _parameterMode == mode,
                                      onPressed: () =>
                                          _setParameterMode(draft, mode),
                                      label: AppText(
                                        _parameterModeLabels[mode.index],
                                      ),
                                    ),
                                ],
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  SPButton(
                                    onPressed: formDisabled || doc.text == null
                                        ? null
                                        : _add,
                                    label: const AppText('新增项目'),
                                  ),
                                  SPButton(
                                    onPressed: formDisabled || doc.text == null
                                        ? null
                                        : _addProfile,
                                    label: const AppText('新增 profile'),
                                  ),
                                  SPButton(
                                    onPressed: _busy
                                        ? null
                                        : () => _perform(() => _reload(draft)),
                                    label: const AppText('重新加载'),
                                  ),
                                ],
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (constraints.maxWidth >= 920 * scale)
                                    IconButton(
                                      tooltip: context.l10n.text(
                                        side ? '收起定位栏' : '展开定位栏',
                                      ),
                                      onPressed: () => setState(
                                        () =>
                                            _parameterLocationCollapsed = side,
                                      ),
                                      icon: Icon(
                                        side
                                            ? SPIcons.chevronDown
                                            : SPIcons.chevronRight,
                                      ),
                                    ),
                                  _parameterTools(),
                                ],
                              ),
                            ],
                          ),
                          _draftControls(draft, primarySave: true),
                        ],
                      ),
                    ),
                    if (doc.text == null)
                      const AppText('文件不是有效 UTF-8，已保留原文件并设为只读。')
                    else if (invalid.isNotEmpty)
                      TextButton(
                        onPressed: view.composing
                            ? null
                            : () => _locateSource(draft, view, invalid.first),
                        child: Text(
                          context.l10n.format('第 {line} 行无法解析，请在源码中修正。', {
                            'line': invalid.first.number,
                          }),
                        ),
                      )
                    else if (view.composing)
                      const AppText('请先完成输入法组合。'),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (!side) ...[
                _parameterLocation(draft, horizontal: true),
                const SizedBox(height: 12),
              ],
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (side) ...[
                      SizedBox(
                        width: (225 * scale).clamp(225.0, 320.0),
                        child: _parameterSurface(
                          DirectoryScrollView(
                            builder: (controller) => SingleChildScrollView(
                              controller: controller,
                              padding: const EdgeInsets.all(12),
                              child: _parameterLocation(
                                draft,
                                horizontal: false,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: _parameterPanes(draft, view, scale, formDisabled),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _parameterLocation(MpvFileDraft draft, {required bool horizontal}) {
    final doc = draft.document;
    final files = _tabFiles;
    final current = files.firstWhere(
      (file) => file.path == _lastParameterFile,
      orElse: () => _preferredFile(files),
    );
    final file = _ManagerField(
      label: '配置文件',
      child: Row(
        children: [
          Expanded(
            child: SPDropdownButtonFormField<String>(
              key: ValueKey(('parameter-file', current.path)),
              initialValue: current.path,
              isExpanded: true,
              items: [
                for (final candidate in files)
                  DropdownMenuItem(
                    value: candidate.path,
                    child: Tooltip(
                      message: candidate.path,
                      child: Text(
                        (candidate.path == current.path
                                ? draft.baseline.exists
                                : candidate.exists)
                            ? p.basename(candidate.path)
                            : context.l10n.format('{path}（尚不存在）', {
                                'path': p.basename(candidate.path),
                              }),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (path) {
                      if (path != null && path != current.path) {
                        unawaited(
                          _perform(
                            () => _open(
                              files.firstWhere((file) => file.path == path),
                            ),
                          ),
                        );
                      }
                    },
            ),
          ),
          IconButton(
            tooltip: context.l10n.text('复制路径'),
            onPressed: () =>
                Clipboard.setData(ClipboardData(text: draft.document.path)),
            icon: const Icon(SPIcons.copy),
          ),
        ],
      ),
    );
    final scope = _ManagerField(
      label: '编辑作用域',
      child: SPDropdownButtonFormField<int>(
        key: ValueKey((doc.path, _block)),
        initialValue: _block,
        isExpanded: true,
        items: [
          const DropdownMenuItem(value: 0, child: AppText('全局设置')),
          for (final line in doc.profiles)
            DropdownMenuItem(
              value: line.block,
              child: Text(
                line.scope == 'default'
                    ? '${context.l10n.text('全局设置')} [default] · ${line.number}'
                    : '[${line.scope}] · ${line.number}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: _busy
            ? null
            : (block) {
                if (block == null || block == _block) return;
                final view = _parameterView(draft)!;
                setState(() {
                  _block = block;
                  view.selectedLine = null;
                  view.revealLine = null;
                  view.formPosition = 0;
                  if (view.formScroll.hasClients) view.formScroll.jumpTo(0);
                });
                if (_parameterMode == _ParameterMode.source) {
                  final line = doc.lines
                      .where((line) => block == 0 || line.block == block)
                      .firstOrNull;
                  if (line != null) _locateSource(draft, view, line);
                }
              },
      ),
    );
    return horizontal
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 3, child: file),
              const SizedBox(width: 12),
              Expanded(flex: 2, child: scope),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [file, const SizedBox(height: 12), scope],
          );
  }

  Widget _parameterSurface(Widget child) => GlassSurface(
    level: GlassSurfaceLevel.content,
    showShadow: false,
    borderRadius: AppTheme.panelRadius,
    border: Border.all(color: Theme.of(context).glass.borderColor),
    clipBehavior: Clip.antiAlias,
    child: child,
  );

  Widget _parameterPanes(
    MpvFileDraft draft,
    _ParameterView view,
    double scale,
    bool formDisabled,
  ) => LayoutBuilder(
    builder: (context, constraints) {
      final horizontal = constraints.maxWidth >= 690 * scale;
      final splitRequested = _parameterMode == _ParameterMode.split;
      final split =
          splitRequested &&
          (horizontal || constraints.maxHeight >= 230 + (scale - 1) * 105);
      final sourceOnly =
          _parameterMode == _ParameterMode.source ||
          (splitRequested && !split && view.preferSourceWhenStackedIsTooShort);
      const gap = 12.0;
      final size = constraints.biggest;
      final half =
          ((horizontal ? size.width : size.height) - gap).clamp(
            0.0,
            double.infinity,
          ) /
          2;
      final form = !split
          ? Offset.zero & size
          : horizontal
          ? Rect.fromLTWH(0, 0, half, size.height)
          : Rect.fromLTWH(0, 0, size.width, half);
      final source = !split
          ? Offset.zero & size
          : horizontal
          ? Rect.fromLTWH(half + gap, 0, half, size.height)
          : Rect.fromLTWH(0, half + gap, size.width, half);
      return Stack(
        children: [
          Positioned.fromRect(
            rect: form,
            child: Visibility(
              visible: !sourceOnly,
              maintainState: true,
              child: _parameterSurface(
                _parameterForm(draft, view, scale, formDisabled),
              ),
            ),
          ),
          Positioned.fromRect(
            rect: source,
            child: Visibility(
              visible: split || sourceOnly,
              maintainState: true,
              child: _parameterSurface(
                draft.document.text == null
                    ? const Center(child: AppText('文件不是有效 UTF-8，已保留原文件并设为只读。'))
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton(
                              onPressed: view.composing
                                  ? null
                                  : () => _locateForm(draft, view),
                              child: const AppText('在表单中定位'),
                            ),
                          ),
                          Expanded(
                            child: _ParameterSource(
                              key: ValueKey(draft.document.path),
                              view: view,
                              readOnly: _busy || _hasInvalidFormFields(draft),
                              onInput: (value) =>
                                  _onParameterSource(draft, view, value),
                              onBlur: draft.endEditGroup,
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _parameterForm(
    MpvFileDraft draft,
    _ParameterView view,
    double scale,
    bool disabled,
  ) {
    final doc = draft.document;
    final entries = doc.entries
        .where(
          (line) =>
              line.block == _block &&
              (_isConfiguredOption(doc, line) ||
                  view.revealLine == line.number),
        )
        .toList();
    return ValueListenableBuilder(
      valueListenable: view.changedLines,
      builder: (context, changed, _) => LayoutBuilder(
        builder: (context, constraints) {
          final shown = view.list == _ParameterList.modified
              ? entries.where((line) => changed.contains(line.number)).toList()
              : entries;
          final names = view.list == _ParameterList.available
              ? _capabilities?.optionNames ?? const <String>[]
              : shown.map((line) => line.key);
          final categories = {
            '全部参数',
            ...(names.map(_catalogCategory).toSet().toList()..sort()),
          };
          final category = categories.contains(_category) ? _category : '全部参数';
          final matches = shown
              .where(
                (line) =>
                    view.revealLine == line.number ||
                    (category == '全部参数' ||
                            _catalogCategory(line.key) == category) &&
                        _matchesParameter(line.key, line.value, _search.text),
              )
              .toList();
          final narrow = constraints.maxWidth < 440 * scale;
          final baseHeight =
              (narrow ? 88.0 : 60.0) + (scale - 1) * (narrow ? 68 : 40);
          double rowHeight(int index) =>
              baseHeight +
              (_parameterFieldError(doc, matches[index]) == null
                  ? 0
                  : 32 * scale);
          final target = view.formTarget;
          if (target != null && view.list != _ParameterList.available) {
            final index = matches.indexWhere((entry) => entry.number == target);
            if (index >= 0) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted ||
                    !identical(draft, _activeDraft) ||
                    view.formTarget != target ||
                    !view.formScroll.hasClients) {
                  return;
                }
                view.formTarget = null;
                var pixels = 0.0;
                for (var row = 0; row < index; row++) {
                  pixels += rowHeight(row);
                }
                view.formScroll.jumpTo(
                  pixels.clamp(0.0, view.formScroll.position.maxScrollExtent),
                );
              });
            }
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(8),
                child: Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: AppTheme.controlHeight + (scale - 1) * 20,
                        child: SPSearchField(
                          controller: _search,
                          focusNode: _searchFocus,
                          hintText: context.l10n.text(switch (view.list) {
                            _ParameterList.configured => '搜索参数',
                            _ParameterList.available => '搜索可用参数',
                            _ParameterList.modified => '搜索已修改参数',
                          }),
                          onSearch: (_) => setState(() {}),
                          onChanged: (_) => setState(() {
                            view.selectedLine = null;
                            view.revealLine = null;
                          }),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: 200 * scale),
                        child: SPDropdownButtonFormField<String>(
                          key: ValueKey((
                            'parameter-category',
                            categories.join(','),
                            _category,
                          )),
                          initialValue: category,
                          isExpanded: true,
                          items: [
                            for (final category in categories)
                              DropdownMenuItem(
                                value: category,
                                child: AppText(category, maxLines: 1),
                              ),
                          ],
                          onChanged: (value) {
                            if (value == null) return;
                            setState(() {
                              _category = value;
                              view.selectedLine = null;
                              view.revealLine = null;
                            });
                          },
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _parameterListMenu(view),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: view.list == _ParameterList.available
                    ? _availableOptions(draft, disabled, category)
                    : matches.isEmpty
                    ? Center(
                        child: AppText(
                          view.list == _ParameterList.modified
                              ? '此作用域没有匹配的已修改参数，移除的声明可在差异中查看。'
                              : '此作用域没有匹配项目，可新增参数或打开源码。',
                        ),
                      )
                    : _ParameterFormList(
                        key: ValueKey(doc.path),
                        view: view,
                        count: matches.length,
                        rowHeight: rowHeight,
                        rowBuilder: (context, index) => _parameterRow(
                          draft,
                          view,
                          matches[index],
                          disabled,
                          narrow,
                        ),
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  String? _parameterFieldError(MpvDocumentSnapshot doc, MpvLine line) =>
      _fieldInputs[(p.canonicalize(doc.path), line.number, false)]?.error;

  Widget _parameterRow(
    MpvFileDraft draft,
    _ParameterView view,
    MpvLine line,
    bool disabled,
    bool narrow,
  ) {
    final doc = draft.document;
    final info = _optionInfo(line.key);
    final guide = mpvOptionGuides[line.key];
    final identity = Expanded(
      child: Tooltip(
        message: [
          line.key,
          if (guide != null) context.l10n.text(guide.description),
          if (info != null)
            context.l10n.format('类型：{type} · 默认：{value}', {
              'type': info.type,
              'value': info.defaultValue ?? '—',
            }),
        ].join('\n'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              line.key,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Text(
              context.l10n.format('第 {line} 行', {'line': line.number}),
              maxLines: 1,
            ),
          ],
        ),
      ),
    );
    final toggle = Tooltip(
      message: context.l10n.text('启用此行'),
      child: Switch(
        value: line.enabled,
        onChanged: disabled
            ? null
            : (value) =>
                  _perform(() => _stage(doc, doc.setEnabled(line, value))),
      ),
    );
    final locate = IconButton(
      tooltip: context.l10n.text('在源码中定位'),
      onPressed: view.composing ? null : () => _locateSource(draft, view, line),
      icon: const Icon(SPIcons.document),
    );
    final actions = SPPopupMenuButton<VoidCallback>(
      tooltip: context.l10n.text('参数操作'),
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        PopupMenuItem(
          value: () => _perform(
            () => _showOptionDetails(
              line.key,
              draft,
              currentLine: line,
              canEdit: !disabled,
            ),
          ),
          child: const SPMenuItemContent(
            icon: SPIcons.info,
            child: AppText('参数详情'),
          ),
        ),
        PopupMenuItem(
          enabled: !disabled,
          value: () => _changeKey(doc, line),
          child: const SPMenuItemContent(
            icon: SPIcons.edit,
            child: AppText('修改名称'),
          ),
        ),
        PopupMenuItem(
          enabled: !disabled,
          value: () => _delete(doc, line),
          child: const SPMenuItemContent(
            icon: SPIcons.delete,
            child: AppText('删除'),
          ),
        ),
      ],
    );
    final value = _entryValue(doc, line, info, disabled, parameterView: view);
    return ValueListenableBuilder(
      valueListenable: view.changedLines,
      builder: (context, changedLines, _) {
        final scheme = Theme.of(context).colorScheme;
        final changed = changedLines.contains(line.number);
        final selected = view.selectedLine == line.number;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: selected
                ? AppTheme.accentForeground(scheme).withValues(alpha: .08)
                : null,
            border: Border(
              left: BorderSide(
                color: changed
                    ? AppTheme.accentForeground(scheme)
                    : Colors.transparent,
                width: 2,
              ),
              bottom: BorderSide(color: Theme.of(context).glass.borderColor),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            child: narrow
                ? Column(
                    children: [
                      Expanded(
                        child: Row(
                          children: [toggle, identity, locate, actions],
                        ),
                      ),
                      value,
                    ],
                  )
                : Row(
                    children: [
                      toggle,
                      const SizedBox(width: 8),
                      identity,
                      const SizedBox(width: 10),
                      Expanded(flex: 2, child: value),
                      locate,
                      actions,
                    ],
                  ),
          ),
        );
      },
    );
  }

  List<Widget> _content() => switch (_contentTab) {
    _Tab.overview => _overview(),
    _Tab.options => [],
    _Tab.input => _editor(),
    _Tab.scripts => [],
    _Tab.shaders => _shaders(),
    _Tab.history => _historyWidgets(),
    _Tab.schemes => [],
  };

  List<Widget> _overview() {
    final theme = Theme.of(context);
    final detail = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    final installation = _installation!;
    return [
      SettingsGroupCard(
        icon: SPIcons.playerSettings,
        title: '当前 MPV',
        description: '管理本地已有文件，修改不会重启或中断当前播放。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _capabilities?.version ??
                  context.l10n.text(_probeError ?? '正在读取参数信息…'),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            SelectableText(
              installation.executable,
              style: detail,
              contextMenuBuilder: buildSPTextSelectionMenu,
            ),
            const SizedBox(height: 12),
            const Divider(height: 1),
            const SizedBox(height: 12),
            AppText('StreamPath 的会话参数和条件 profile 可能覆盖文件中的设置。', style: detail),
            if (!widget.player.argInjectionAllEnabled)
              AppText('启动参数按媒体分类注入，实际配置来源可能随播放分类变化。', style: detail),
            if (!widget.player.argInjectionAllEnabled) ...[
              const SizedBox(height: 12),
              _ManagerField(
                label: '启动参数上下文',
                child: SPDropdownButtonFormField<int>(
                  initialValue: _mediaContext,
                  isExpanded: true,

                  items: [
                    for (var i = 0; i < 5; i++)
                      DropdownMenuItem(
                        value: i,
                        child: AppText(
                          ['无分类元数据', '电影', '剧集', '动漫电影', '动漫剧集'][i],
                        ),
                      ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) {
                          if (value != null) {
                            setState(() => _mediaContext = value);
                            unawaited(_scan());
                          }
                        },
                ),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                SPButton(onPressed: _browse, label: const AppText('浏览其他配置目录')),
                if (_browseRoot != null)
                  SPButton(
                    onPressed: () {
                      _browseRoot = null;
                      unawaited(_scan());
                    },
                    label: const AppText('返回播放器配置目录'),
                  ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      SettingsGroupCard(
        icon: SPIcons.apps,
        title: '配置来源',
        description: '显示原始路径和加载依据；浏览目录不会更改播放器启动参数。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final root in installation.roots)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: SelectableText(
                  root,
                  style: theme.textTheme.titleSmall,
                  contextMenuBuilder: buildSPTextSelectionMenu,
                ),
              ),
            if (installation.configDisabled)
              const AppText('启动参数关闭了配置读取，文件改动暂不参与播放。'),
            if (_browseRoot != null) const AppText('此目录仅供浏览，未改变当前播放器的配置来源。'),
            for (final file in installation.files)
              ListTile(
                title: Text(p.basename(file.path)),
                subtitle: Text(
                  [
                    if (!p.equals(file.origin, p.basename(file.path)))
                      file.origin,
                    file.exists
                        ? file.path
                        : context.l10n.format('{path}（尚不存在）', {
                            'path': file.path,
                          }),
                  ].join('\n'),
                  style: detail,
                ),
                trailing: SPButton(
                  onPressed: () => _source(file.path, file.kind),
                  icon: const Icon(SPIcons.document, size: 16),
                  label: const AppText('源码'),
                ),
              ),
            for (final diagnostic in installation.diagnostics)
              AppText(switch (diagnostic) {
                'notFile' => '引用目标是目录，未作为配置文件读取。',
                'includeDepth' => 'include 层级超出限制，请通过源码查看。',
                'encoding' => '文件不是有效 UTF-8，已保留原文件并设为只读。',
                'noAutoScripts' => '此目录当前未自动加载脚本，文件启停不会覆盖全局设置。',
                _ => '仅管理本地文件，远程引用未读取。',
              }),
          ],
        ),
      ),
    ];
  }

  Future<void> _browse() async {
    final path = await _ask('浏览其他配置目录', '目录路径', '');
    if (path == null || !mounted) return;
    if (!await Directory(path).exists()) {
      _notice('操作失败，请检查文件是否存在、目录权限和磁盘空间。');
      return;
    }
    _browseRoot = path;
    await _scan();
  }

  List<Widget> _fileControls() {
    final files = _tabFiles;
    final doc = _document;
    if (files.isEmpty || doc == null) return [const AppText('没有找到可管理的文件。')];
    final inputView = doc.kind == MpvDocumentKind.input
        ? _parameterView(_activeDraft!)!
        : null;
    final sourceView = inputView?.shortcutMode == _ShortcutMode.source;
    final scope = _ManagerField(
      label: '编辑作用域',
      child: SPDropdownButtonFormField<int>(
        key: ValueKey('${doc.path}-scope-$_block'),
        initialValue: _block,
        isExpanded: true,
        items: [
          const DropdownMenuItem(value: 0, child: AppText('全局设置')),
          for (final line in doc.lines.where(
            (l) => l.kind == MpvLineKind.section,
          ))
            DropdownMenuItem(
              value: line.block,
              child: Text('[${line.scope}] · ${line.number}'),
            ),
        ],
        onChanged: (value) {
          if (value != null) setState(() => _block = value);
        },
      ),
    );
    final category = _ManagerField(
      label: doc.kind == MpvDocumentKind.input ? '命令分类' : '参数分类',
      child: SPDropdownButtonFormField<String>(
        key: ValueKey((doc.path, _commandCategory, _category)),
        initialValue: doc.kind == MpvDocumentKind.input
            ? (doc.entries.any(
                    (line) => _inputCategory(line) == _commandCategory,
                  )
                  ? _commandCategory
                  : '全部命令')
            : _category,
        isExpanded: true,
        items: [
          for (final name
              in doc.kind == MpvDocumentKind.input
                  ? [
                      '全部命令',
                      ...doc.entries
                          .map(_inputCategory)
                          .where((name) => name != '全部命令')
                          .toSet(),
                    ]
                  : ['全部参数', '视频', '音频', '字幕', '窗口', '网络与缓存', '其他参数'])
            DropdownMenuItem(value: name, child: AppText(name)),
        ],
        onChanged: (value) {
          if (value != null) {
            setState(() {
              if (doc.kind == MpvDocumentKind.input) {
                _commandCategory = value;
              } else {
                _category = value;
              }
            });
          }
        },
      ),
    );
    return [
      SettingsGroupCard(
        icon: SPIcons.playerSettings,
        title: '配置与筛选',
        description: '选择源文件与编辑范围，手动保存文件草稿。',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ManagerField(
              label: '配置文件',
              child: SPDropdownButtonFormField<String>(
                key: ValueKey('files-${_tab.name}-${doc.path}'),
                initialValue: files.any((f) => f.path == doc.path)
                    ? doc.path
                    : files.first.path,
                isExpanded: true,
                items: files
                    .map(
                      (f) => DropdownMenuItem(
                        value: f.path,
                        child: Text(
                          (f.path == doc.path
                                  ? _activeDraft!.baseline.exists
                                  : f.exists)
                              ? f.path
                              : context.l10n.format('{path}（尚不存在）', {
                                  'path': f.path,
                                }),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) {
                          unawaited(
                            _perform(
                              () => _open(
                                files.firstWhere((f) => f.path == value),
                              ),
                            ),
                          );
                        }
                      },
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (inputView != null)
                  for (final (mode, label) in _shortcutModes)
                    SPButton.dialog(
                      selected: mode == inputView.shortcutMode,
                      onPressed: () => _switchShortcutView(_activeDraft!, mode),
                      label: AppText(label),
                    )
                else
                  SPButton(
                    onPressed: () => _source(doc.path, doc.kind),
                    icon: const Icon(SPIcons.document, size: 16),
                    label: const AppText('源码'),
                  ),
                SPButton(
                  onPressed: _busy
                      ? null
                      : () => _perform(() => _reload(_activeDraft!)),
                  icon: const Icon(SPIcons.refresh, size: 16),
                  label: const AppText('重新加载'),
                ),
                if (!sourceView)
                  SPButton(
                    onPressed:
                        _busy ||
                            _external ||
                            doc.text == null ||
                            (inputView?.composing ?? false)
                        ? null
                        : _add,
                    label: const AppText('新增项目'),
                  ),
                if (doc.kind == MpvDocumentKind.options)
                  SPButton(
                    onPressed: _busy || _external || doc.text == null
                        ? null
                        : _addProfile,
                    label: const AppText('新增 profile'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            _draftControls(_activeDraft!),
            if (inputView?.composing == true) const AppText('请先完成输入法组合。'),
            if (doc.text == null) _description('文件不是有效 UTF-8，已保留原文件并设为只读。'),
            if (doc.lines.any((l) => l.kind == MpvLineKind.invalid))
              _description('部分行无法解析，已保留原文，可通过源码编辑。'),
            if (!_activeDraft!.baseline.exists) _description('文件尚不存在，保存草稿时创建。'),
            if (doc.kind == MpvDocumentKind.options) ...[
              const SizedBox(height: 16),
              if (_tab == _Tab.shaders)
                scope
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final wide =
                        constraints.maxWidth >=
                        680 * MediaQuery.textScalerOf(context).scale(1);
                    return wide
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: scope),
                              const SizedBox(width: 16),
                              Expanded(child: category),
                            ],
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              scope,
                              const SizedBox(height: 16),
                              category,
                            ],
                          );
                  },
                ),
            ],
            if (inputView != null && !sourceView) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: category),
                  const SizedBox(width: 8),
                  Expanded(child: _shortcutSections(doc, inputView)),
                ],
              ),
            ],
            if (_tab != _Tab.shaders && !sourceView) ...[
              const SizedBox(height: 16),
              _ManagerField(
                label: '搜索参数、按键或命令',
                child: TextField(
                  controller: _search,
                  focusNode: _searchFocus,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
            if (inputView != null &&
                !sourceView &&
                inputView.checkedShortcuts.isNotEmpty)
              _shortcutBulkActions(doc, inputView),
          ],
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  Widget _draftControls(MpvFileDraft draft, {bool primarySave = false}) {
    final invalid = _hasInvalidFields(draft);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SPButton(
          kind: primarySave ? SPButtonKind.primary : SPButtonKind.secondary,
          onPressed: !_busy && draft.isDirty && !invalid
              ? () => _perform(() => _saveDrafts([draft]))
              : null,
          label: const AppText('保存文件'),
        ),
        SPButton(
          onPressed: !_busy && (draft.canUndo || invalid)
              ? () => _undo(draft)
              : null,
          label: const AppText('撤销'),
        ),
        SPButton(
          onPressed: !_busy && draft.canRedo && !invalid
              ? () => _redo(draft)
              : null,
          label: const AppText('重做'),
        ),
        SPButton(
          onPressed: !draft.isDirty
              ? null
              : () => _showTextDiff(
                  draft.baseline.text!,
                  draft.document.text!,
                  language: _mpvCodeLanguage(
                    draft.document.path,
                    draft.document.kind,
                  ),
                ),
          label: const AppText('查看差异'),
        ),
        SPButton(
          onPressed: _busy || !_hasChanges(draft)
              ? null
              : () => _perform(() => _reload(draft)),
          label: const AppText('放弃修改'),
        ),
        if (_hasChanges(draft)) const AppText('有未保存修改'),
        if (_external) ...[
          const AppText('文件已在外部修改，草稿已保留。'),
          SPButton(
            onPressed: () => _perform(() => _showDiskDiff(draft)),
            label: const AppText('查看磁盘差异'),
          ),
        ],
      ],
    );
  }

  List<Widget> _editor() {
    final doc = _document;
    final schema = _currentScriptSchema;
    final entries =
        doc?.entries
            .where(
              (line) =>
                  (doc.kind != MpvDocumentKind.options ||
                      line.block == _block &&
                          (line.enabled ||
                              line.value.isNotEmpty ||
                              _capabilities?.optionNames.contains(line.key) ==
                                  true ||
                              latin1
                                  .decode(
                                    doc.bytes.sublist(
                                      line.start,
                                      line.contentEnd,
                                    ),
                                  )
                                  .contains('=')) &&
                          (_category == '全部参数' ||
                              _optionCategory(line.key) == _category)) &&
                  (doc.kind != MpvDocumentKind.input
                      ? '${line.key} ${line.value} ${line.menuPath}'
                            .toLowerCase()
                            .contains(_search.text.toLowerCase())
                      : _matchesShortcut(line, _parameterView(_activeDraft!)!)),
            )
            .toList() ??
        [];
    return [
      ..._fileControls(),
      if (schema != null && doc != null) ...[
        const AppText('已验证的插件参数'),
        const AppText('只有匹配已验证脚本内容时才提供类型化控件。'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final option in schema.options.values.where(
              (option) => !doc.entries.any((line) => line.key == option.name),
            ))
              SPButton(
                onPressed: _busy || _external || doc.text == null
                    ? null
                    : () => _perform(
                        () => _stage(
                          doc,
                          doc.addEntry(option.name, '${option.defaultValue}'),
                        ),
                      ),
                label: Text(
                  context.l10n.format('添加 {name}', {'name': option.name}),
                ),
              ),
          ],
        ),
      ],
      if (doc != null)
        for (final line in entries)
          if (doc.kind == MpvDocumentKind.input &&
              line.number == _locatedShortcutLine)
            DecoratedBox(
              key: _shortcutAnchor,
              decoration: BoxDecoration(
                color: Theme.of(
                  context,
                ).colorScheme.primary.withValues(alpha: .12),
                borderRadius: AppTheme.controlRadius,
              ),
              child: _entry(doc, line),
            )
          else
            _entry(doc, line),
      if (entries.isEmpty) const AppText('此作用域没有匹配项目，可新增参数或打开源码。'),
    ];
  }

  Widget _entry(MpvDocumentSnapshot doc, MpvLine line) {
    final info = doc.kind == MpvDocumentKind.scriptOptions
        ? _currentScriptSchema?.options[line.key]
        : _capabilities?.options[line.key];
    final view = doc.kind == MpvDocumentKind.input
        ? _parameterView(_activeDraft!)
        : null;
    final disabled =
        _busy || _external || doc.text == null || (view?.composing ?? false);
    final conflicts =
        doc.kind == MpvDocumentKind.input &&
        line.enabled &&
        !line.menuOnly &&
        doc
            .inputConflicts(line.key, line.inputSection, except: line)
            .isNotEmpty;
    final theme = Theme.of(context);
    final actions = Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        SPButton(
          onPressed: disabled || line.menuOnly
              ? null
              : () => _changeKey(doc, line),
          label: AppText(doc.kind == MpvDocumentKind.input ? '修改按键' : '修改名称'),
        ),
        if (view == null)
          SPButton(
            onPressed: disabled ? null : () => _delete(doc, line),
            label: const AppText('删除'),
          ),
        if (view != null) _shortcutRowTools(doc, view, line, disabled),
      ],
    );
    final identity = Row(
      children: [
        if (view != null)
          Checkbox(
            semanticLabel: context.l10n.format('选择第 {line} 行', {
              'line': line.number,
            }),
            value: view.checkedShortcuts.contains(line.number),
            onChanged: disabled ? null : (_) => _checkShortcut(doc, view, line),
          ),
        Tooltip(
          message: context.l10n.text('启用此行'),
          child: Switch(
            value: line.enabled,
            onChanged: disabled || line.menuOnly
                ? null
                : (value) =>
                      _perform(() => _stage(doc, doc.setEnabled(line, value))),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                line.menuOnly ? context.l10n.text('仅菜单项') : line.key,
                style: theme.textTheme.titleSmall,
                contextMenuBuilder: buildSPTextSelectionMenu,
              ),
              const SizedBox(height: 4),
              Text(
                '${context.l10n.format('第 {line} 行', {'line': line.number})}${line.inputSection.isEmpty ? '' : ' · {${line.inputSection}}'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide =
                  constraints.maxWidth >=
                  1050 * MediaQuery.textScalerOf(context).scale(1);
              final input = doc.kind == MpvDocumentKind.input;
              final value = _entryValue(doc, line, info, disabled);
              Widget field(String label, Widget child) => wide
                  ? Tooltip(
                      message: context.l10n.text(label),
                      child: Semantics(
                        label: context.l10n.text(label),
                        child: child,
                      ),
                    )
                  : _ManagerField(label: label, child: child);
              final metadata = info == null
                  ? ''
                  : context.l10n.format('类型：{type} · 默认：{value}', {
                      'type': info.type,
                      'value': info.defaultValue ?? '',
                    });
              final name = metadata.isEmpty
                  ? identity
                  : Tooltip(message: metadata, child: identity);
              final fieldWidth = wide
                  ? (constraints.maxWidth - 210 - 210 - (input ? 36 : 24)) /
                        (input ? 2 : 1)
                  : constraints.maxWidth;
              return Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: wide ? 210 : constraints.maxWidth,
                    child: name,
                  ),
                  SizedBox(
                    width: fieldWidth,
                    child: field(input ? '命令' : '参数值', value),
                  ),
                  if (input)
                    SizedBox(
                      width: fieldWidth,
                      child: field(
                        '菜单路径',
                        _valueField(doc, line, enabled: !disabled, menu: true),
                      ),
                    ),
                  SizedBox(
                    width: wide ? 210 : constraints.maxWidth,
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: actions,
                    ),
                  ),
                  if (conflicts)
                    const AppText('此 section 中存在同名按键，后续声明或脚本可能覆盖它。'),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _entryValue(
    MpvDocumentSnapshot doc,
    MpvLine line,
    MpvOptionInfo? info,
    bool disabled, {
    _ParameterView? parameterView,
  }) {
    if (info?.type == 'Flag' && ['yes', 'no', ''].contains(line.value)) {
      return SPDropdownButtonFormField<String>(
        key: ValueKey('${doc.revision}-${line.start}-flag'),
        initialValue: line.value.isEmpty ? 'yes' : line.value,
        isExpanded: true,
        items: const [
          DropdownMenuItem(value: 'yes', child: Text('yes')),
          DropdownMenuItem(value: 'no', child: Text('no')),
        ],
        onChanged: disabled
            ? null
            : (value) {
                if (value != null) {
                  unawaited(
                    _perform(() => _stage(doc, doc.setValue(line, value))),
                  );
                }
              },
      );
    }
    if (info?.type == 'Choices' && info!.choices.contains(line.value)) {
      return SPDropdownButtonFormField<String>(
        key: ValueKey('${doc.revision}-${line.start}-choice'),
        initialValue: line.value,
        isExpanded: true,
        items: info.choices
            .map(
              (choice) => DropdownMenuItem(value: choice, child: Text(choice)),
            )
            .toList(),
        onChanged: disabled
            ? null
            : (value) {
                if (value != null) {
                  unawaited(
                    _perform(() => _stage(doc, doc.setValue(line, value))),
                  );
                }
              },
      );
    }
    return _valueField(
      doc,
      line,
      enabled: !disabled,
      validate: info?.validate,
      parameterView: parameterView,
    );
  }

  Widget _valueField(
    MpvDocumentSnapshot doc,
    MpvLine line, {
    required bool enabled,
    bool menu = false,
    String? Function(String)? validate,
    _ParameterView? parameterView,
  }) {
    final address = (p.canonicalize(doc.path), line.number, menu);
    final draft = _drafts[address.$1]!;
    final input = _fieldInputs[address];
    return _DraftValueField(
      key: ValueKey(address),
      value: input?.value ?? (menu ? line.menuPath : line.value),
      error: input?.error,
      enabled: enabled,
      compact: parameterView != null,
      initialSelection: parameterView?.selections[line.number],
      onSelection: parameterView == null
          ? null
          : (selection) => parameterView.selections[line.number] = selection,
      onBlur: () {
        draft.endEditGroup();
        if (_fieldInputs[address]?.pending == false) {
          _fieldInputs.remove(address);
        }
      },
      onInput: (input) {
        if (_busy) return;
        final value = input.text;
        if (!input.composing.isCollapsed) {
          setState(
            () => _fieldInputs[address] = (
              value: value,
              error: null,
              pending: true,
            ),
          );
          return;
        }
        try {
          if (validate?.call(value) != null) {
            setState(
              () => _fieldInputs[address] = (
                value: value,
                error: '参数值不符合当前 MPV 的类型或范围。',
                pending: true,
              ),
            );
            return;
          }
          if (!menu &&
              doc.kind == MpvDocumentKind.input &&
              !line.menuOnly &&
              value.trim().isEmpty) {
            throw const MpvManagerException('singleLine');
          }
          final current = draft.editBase(address);
          final target = current.lines[line.number - 1];
          final edits = menu
              ? current.setMenuPath(target, value)
              : current.setValue(target, value);
          final updated = draft.apply(current, edits, group: address);
          final rendered = draft.document.lines[line.number - 1];
          final displayed = menu ? rendered.menuPath : rendered.value;
          final retained = displayed != value;
          final hadInput = _fieldInputs.remove(address) != null;
          if (retained) {
            _fieldInputs[address] = (value: value, error: null, pending: false);
          }
          if (updated || hadInput || retained) {
            setState(() => _syncDocument(draft));
          }
        } on MpvManagerException catch (error) {
          setState(
            () => _fieldInputs[address] = (
              value: value,
              error: _message(error),
              pending: true,
            ),
          );
        }
      },
    );
  }

  Widget _description(String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: AppText(
      text,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Future<void> _changeKey(MpvDocumentSnapshot doc, MpvLine line) async {
    final value = await _ask(
      doc.kind == MpvDocumentKind.input ? '修改按键' : '修改名称',
      '名称或按键',
      line.key,
      recordKey: doc.kind == MpvDocumentKind.input,
    );
    if (value != null) {
      await _perform(() async {
        if (doc.kind == MpvDocumentKind.input &&
            value != line.key &&
            !await _confirmShortcutKey(
              doc,
              value,
              line.inputSection,
              except: line,
            )) {
          return;
        }
        await _stage(doc, doc.setKey(line, value));
      });
    }
  }

  Future<void> _delete(MpvDocumentSnapshot doc, MpvLine line) async {
    if (await _confirm('删除此项仅移除对应行，其他内容保持原样。') == true) {
      await _perform(() => _stage(doc, doc.remove(line)));
    }
  }

  Future<void> _addProfile() async {
    final doc = _document!;
    final name = await _ask('新增 profile', '名称或按键', '');
    if (name == null) return;
    await _perform(() async {
      final documents = await _optionDocuments();
      if (!mounted || !await _confirmSharedProfileName(name, documents)) return;
      await _stage(doc, doc.addProfile(name));
      if (!mounted) return;
      final section = _document!.lines.lastWhere(
        (line) => line.kind == MpvLineKind.section,
      );
      setState(() => _block = section.block);
    });
  }

  Future<void> _add() async {
    final doc = _document!;
    if (doc.kind == MpvDocumentKind.input) {
      await _perform(() => _addShortcut(doc));
      return;
    }
    final block = _block;
    final value = await showGlassDialog<(String, String)>(
      context: context,
      builder: (_) => _AddEntryDialog(
        optionNames: doc.kind == MpvDocumentKind.scriptOptions
            ? _currentScriptSchema?.options.keys.toList() ?? []
            : _capabilities?.optionNames ?? [],
      ),
    );
    if (value != null) {
      await _perform(() async {
        if (doc.kind == MpvDocumentKind.options) {
          final line = doc.entries
              .where(
                (line) =>
                    line.block == block &&
                    line.key == value.$1 &&
                    _isConfiguredOption(doc, line),
              )
              .firstOrNull;
          if (line != null) {
            _notice('此作用域已有同名参数，已定位原声明。');
            final file = _tabFiles.firstWhere(
              (file) => file.path == _lastParameterFile,
            );
            await _jumpToOption(((file, doc), line));
            return;
          }
        }
        await _stage(doc, doc.addEntry(value.$1, value.$2, block: block));
      });
    }
  }

  Widget _resourceCard({
    required String title,
    required String path,
    Widget? leading,
    bool selected = false,
    required List<Widget> actions,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Card(
      margin: EdgeInsets.zero,
      color: selected
          ? Color.alphaBlend(
              Theme.of(context).colorScheme.primary.withValues(alpha: .12),
              Theme.of(context).cardTheme.color ?? Theme.of(context).cardColor,
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (leading != null) ...[leading, const SizedBox(width: 12)],
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SelectableText(
              path,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              contextMenuBuilder: buildSPTextSelectionMenu,
            ),
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, children: actions),
          ],
        ),
      ),
    ),
  );

  List<Widget> _historyWidgets() => [
    _description('恢复会核对当前内容；外部修改过的文件不会被旧备份覆盖。'),
    if (_history.isEmpty) const AppText('暂无更改记录。'),
    for (final entry in _history)
      _resourceCard(
        title: p.basename(entry.path),
        path: '${entry.time.toLocal()}\n${entry.path}',
        actions: [
          SPButton(
            onPressed: () => _showDiff(entry),
            label: const AppText('查看差异'),
          ),
          SPButton(
            onPressed: _busy
                ? null
                : () async {
                    await _perform(() async {
                      _requireCleanDraft(entry.path);
                      if (await _showTextDiff(
                                utf8.decode(entry.after),
                                utf8.decode(entry.before),
                                language: _mpvCodeLanguage(
                                  entry.path,
                                  entry.kind,
                                ),
                                confirmRestore: true,
                              ) !=
                              true ||
                          !mounted) {
                        return;
                      }
                      await widget.store.restore(entry);
                      await _scan();
                    });
                  },
            label: const AppText('恢复文件'),
          ),
        ],
      ),
  ];

  void _requireCleanDraft(String path) {
    final draft = _drafts[p.canonicalize(path)];
    if (draft != null && _hasChanges(draft)) {
      throw const MpvManagerException('draftInUse');
    }
  }

  Future<void> _showDiff(MpvHistoryEntry entry) async {
    await _showTextDiff(
      utf8.decode(entry.before),
      utf8.decode(entry.after),
      language: _mpvCodeLanguage(entry.path, entry.kind),
    );
  }

  Future<void> _showDiskDiff(MpvFileDraft draft) async {
    final doc = draft.document;
    final disk = await widget.store.load(doc.path, doc.kind);
    if (!mounted) return;
    if (disk.text == null) throw const MpvManagerException('encoding');
    await _showTextDiff(
      disk.text!,
      doc.text ?? '',
      language: _mpvCodeLanguage(doc.path, doc.kind),
      diskDiff: true,
    );
  }

  Future<bool?> _showTextDiff(
    String before,
    String after, {
    required CodeLanguage language,
    bool confirmRestore = false,
    bool diskDiff = false,
    String? confirmProfileAction,
    List<String> profileImpact = const [],
    List<String> compareProfiles = const [],
    String? confirmMenuAction,
    bool bindingPriorityChanged = false,
  }) async {
    final diff = await mpvTextDiff(before, after);
    if (!mounted) return null;
    return showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: AppText(
          confirmMenuAction != null
              ? '预览菜单变更'
              : confirmProfileAction != null
              ? 'Profile 变更预览'
              : compareProfiles.isNotEmpty
              ? '比较 Profile 块'
              : confirmRestore
              ? '恢复此版本的修改前内容？'
              : diskDiff
              ? '磁盘内容与草稿'
              : '查看差异',
        ),
        content: SizedBox(
          width: 850,
          height: 450,
          child: _mpvDiffViewport(
            diff,
            language,
            header: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (bindingPriorityChanged)
                  const AppText('此次变更可能影响同区段同键绑定的优先级。'),
                if (profileImpact.isNotEmpty) ...[
                  const AppText('受影响的声明与已知引用'),
                  for (final item in profileImpact) SelectableText(item),
                  const SizedBox(height: 12),
                  const AppText('只修改选中的配置块，引用保持原文。'),
                  const SizedBox(height: 12),
                ],
                for (final profile in compareProfiles) SelectableText(profile),
                if (compareProfiles.isNotEmpty) const SizedBox(height: 12),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const AppText('关闭'),
          ),
          if (confirmRestore ||
              confirmProfileAction != null ||
              confirmMenuAction != null)
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: AppText(
                confirmMenuAction ?? confirmProfileAction ?? '恢复文件',
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _source(
    String path,
    MpvDocumentKind kind, {
    MpvDiagnosticLocation? target,
  }) => _perform(() async {
    if (_busy) return;
    final disk = await widget.store.load(path, kind);
    if (!mounted) return;
    if (target != null) {
      final existing = _drafts[p.canonicalize(disk.path)];
      final current = existing != null && _hasChanges(existing)
          ? existing.document
          : disk;
      if (current.path != target.document.path ||
          current.revision != target.document.revision ||
          current.exists != target.document.exists) {
        setState(() => _diagnostics = null);
        _notice('定位目标已修改，请重新查找。');
        return;
      }
    }
    late final MpvFileDraft draft;
    setState(() {
      draft = _useDisk(disk);
      _syncDocument(draft);
      if (identical(draft, _activeDraft)) _external = !draft.matchesDisk(disk);
    });
    final doc = draft.document;
    if (doc.text == null) {
      _notice('文件不是有效 UTF-8，已保留原文件并设为只读。');
      return;
    }
    draft.endEditGroup();
    try {
      await showGlassDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _SourceDialog(
          document: doc,
          selection: target == null
              ? null
              : TextSelection(
                  baseOffset: _sourceOffset(doc, target.line.start),
                  extentOffset: _sourceOffset(doc, target.line.contentEnd),
                ),
          onEdit: (value) => _sourceBuffer = (draft: draft, value: value),
          apply: (text) {
            final current = draft.document;
            return _stage(current, current.replaceText(text));
          },
          save: () => _saveDrafts([draft]),
          diskDiff: () => _showDiskDiff(draft),
          errorText: _message,
        ),
      );
    } finally {
      _sourceBuffer = null;
    }
  });

  Future<bool?> _confirm(String message) => showGlassDialog<bool>(
    context: context,
    builder: (dialogContext) => SPDialog(
      content: AppText(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const AppText('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const AppText('确定'),
        ),
      ],
    ),
  );

  Future<String?> _ask(
    String title,
    String label,
    String initial, {
    bool recordKey = false,
  }) => showGlassDialog<String>(
    context: context,
    builder: (_) => _ValueDialog(title, label, initial, recordKey: recordKey),
  );
}

/// 与设置页一致的独立标签，避免浮动标签越过控件和滚动裁剪边界。
class _ManagerField extends StatelessWidget {
  const _ManagerField({required this.label, required this.child});
  final String label;
  final Widget child;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: ExcludeSemantics(
          child: AppText(
            label,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              fontSize: 13,
              fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
      Semantics(label: context.l10n.text(label), child: child),
    ],
  );
}

class _DraftValueField extends StatefulWidget {
  const _DraftValueField({
    super.key,
    required this.value,
    required this.enabled,
    required this.error,
    required this.onInput,
    required this.onBlur,
    this.compact = false,
    this.initialSelection,
    this.onSelection,
  });
  final String value;
  final bool enabled;
  final String? error;
  final ValueChanged<TextEditingValue> onInput;
  final VoidCallback onBlur;
  final bool compact;
  final TextSelection? initialSelection;
  final ValueChanged<TextSelection>? onSelection;
  @override
  State<_DraftValueField> createState() => _DraftValueFieldState();
}

class _DraftValueFieldState extends State<_DraftValueField> {
  late final _controller = TextEditingController(text: widget.value);
  final _focus = FocusNode();
  late TextEditingValue _lastValue;
  @override
  void initState() {
    super.initState();
    final selection = widget.initialSelection;
    if (selection != null &&
        selection.isValid &&
        selection.end <= widget.value.length) {
      _controller.selection = selection;
    }
    _lastValue = _controller.value;
    _controller.addListener(_changed);
    _focus.addListener(_blur);
  }

  void _blur() {
    if (!_focus.hasFocus) widget.onBlur();
  }

  void _changed() {
    final value = _controller.value;
    final previous = _lastValue;
    _lastValue = value;
    if (value.selection != previous.selection) {
      widget.onSelection?.call(value.selection);
    }
    if (value.text != previous.text ||
        value.composing.isCollapsed != previous.composing.isCollapsed) {
      widget.onInput(value);
    }
  }

  @override
  void didUpdateWidget(_DraftValueField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value == _controller.text) return;
    final selection = _controller.selection;
    _lastValue = TextEditingValue(
      text: widget.value,
      selection: TextSelection(
        baseOffset: selection.baseOffset.clamp(0, widget.value.length),
        extentOffset: selection.extentOffset.clamp(0, widget.value.length),
      ),
    );
    _controller.value = _lastValue;
  }

  @override
  void dispose() {
    _focus.removeListener(_blur);
    _focus.dispose();
    _controller.removeListener(_changed);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: _controller,
    focusNode: _focus,
    enabled: widget.enabled,
    contextMenuBuilder: buildClipboardHistoryMenu,
    minLines: 1,
    maxLines: widget.compact ? 1 : 3,
    keyboardType: TextInputType.text,
    textInputAction: TextInputAction.done,
    decoration: InputDecoration(
      errorText: widget.error == null ? null : context.l10n.text(widget.error!),
    ),
  );
}

class _ValueDialog extends StatefulWidget {
  const _ValueDialog(
    this.title,
    this.label,
    this.initial, {
    this.recordKey = false,
    this.startRecording = false,
  });
  final String title, label, initial;
  final bool recordKey;
  final bool startRecording;
  @override
  State<_ValueDialog> createState() => _ValueDialogState();
}

class _ValueDialogState extends State<_ValueDialog> {
  late final _controller = TextEditingController(text: widget.initial);
  late bool _recording = widget.startRecording;
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SPDialog(
    title: AppText(widget.title),
    content: SizedBox(
      width: 500,
      child: Focus(
        onKeyEvent: (_, event) {
          if (!_recording || event is! KeyDownEvent) {
            return KeyEventResult.ignored;
          }
          final key = event.logicalKey;
          if ([
            LogicalKeyboardKey.controlLeft,
            LogicalKeyboardKey.controlRight,
            LogicalKeyboardKey.shiftLeft,
            LogicalKeyboardKey.shiftRight,
            LogicalKeyboardKey.altLeft,
            LogicalKeyboardKey.altRight,
            LogicalKeyboardKey.metaLeft,
            LogicalKeyboardKey.metaRight,
          ].contains(key)) {
            return KeyEventResult.handled;
          }
          final names = {
            LogicalKeyboardKey.arrowLeft: 'LEFT',
            LogicalKeyboardKey.arrowRight: 'RIGHT',
            LogicalKeyboardKey.arrowUp: 'UP',
            LogicalKeyboardKey.arrowDown: 'DOWN',
            LogicalKeyboardKey.space: 'SPACE',
            LogicalKeyboardKey.enter: 'ENTER',
            LogicalKeyboardKey.escape: 'ESC',
            LogicalKeyboardKey.backspace: 'BS',
            LogicalKeyboardKey.delete: 'DEL',
            LogicalKeyboardKey.pageUp: 'PGUP',
            LogicalKeyboardKey.pageDown: 'PGDWN',
            LogicalKeyboardKey.home: 'HOME',
            LogicalKeyboardKey.end: 'END',
            LogicalKeyboardKey.tab: 'TAB',
            LogicalKeyboardKey.numpad0: 'KP0',
            LogicalKeyboardKey.numpad1: 'KP1',
            LogicalKeyboardKey.numpad2: 'KP2',
            LogicalKeyboardKey.numpad3: 'KP3',
            LogicalKeyboardKey.numpad4: 'KP4',
            LogicalKeyboardKey.numpad5: 'KP5',
            LogicalKeyboardKey.numpad6: 'KP6',
            LogicalKeyboardKey.numpad7: 'KP7',
            LogicalKeyboardKey.numpad8: 'KP8',
            LogicalKeyboardKey.numpad9: 'KP9',
            LogicalKeyboardKey.numpadDecimal: 'KP_DEC',
            LogicalKeyboardKey.numpadEnter: 'KP_ENTER',
            LogicalKeyboardKey.numpadAdd: 'KP_ADD',
            LogicalKeyboardKey.numpadSubtract: 'KP_SUBTRACT',
            LogicalKeyboardKey.numpadMultiply: 'KP_MULTIPLY',
            LogicalKeyboardKey.numpadDivide: 'KP_DIVIDE',
          };
          final keyboard = HardwareKeyboard.instance;
          var name = names[key] ?? key.keyLabel;
          final character = event.character;
          final printable =
              character != null &&
              character.runes.length == 1 &&
              character.runes.single >= 32 &&
              character.runes.single != 127;
          if (printable && !names.containsKey(key)) name = character;
          if (name.length == 1) {
            name = printable
                ? name
                : keyboard.isShiftPressed
                ? name.toUpperCase()
                : name.toLowerCase();
          }
          if (name == '#') name = 'SHARP';
          _controller.text =
              '${keyboard.isControlPressed ? 'Ctrl+' : ''}${keyboard.isAltPressed ? 'Alt+' : ''}${keyboard.isMetaPressed ? 'Meta+' : ''}${keyboard.isShiftPressed && !printable && name.length > 1 ? 'Shift+' : ''}$name';
          setState(() => _recording = false);
          return KeyEventResult.handled;
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _ManagerField(
              label: widget.label,
              child: TextField(
                controller: _controller,
                autofocus: true,
                contextMenuBuilder: buildClipboardHistoryMenu,
              ),
            ),
            if (widget.recordKey) ...[
              const SizedBox(height: 12),
              SPButton(
                onPressed: () => setState(() => _recording = !_recording),
                label: AppText(_recording ? '请按下快捷键…' : '录入快捷键'),
              ),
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
        onPressed: () => Navigator.of(context).pop(_controller.text),
        child: const AppText('确定'),
      ),
    ],
  );
}

class _AddEntryDialog extends StatefulWidget {
  const _AddEntryDialog({required this.optionNames});
  final List<String> optionNames;
  @override
  State<_AddEntryDialog> createState() => _AddEntryDialogState();
}

class _AddEntryDialogState extends State<_AddEntryDialog> {
  final _key = TextEditingController(),
      _value = TextEditingController(),
      _filter = TextEditingController();
  @override
  void dispose() {
    _key.dispose();
    _value.dispose();
    _filter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final choices = widget.optionNames
        .where((name) => name.contains(_filter.text))
        .take(80)
        .toList();
    return SPDialog(
      title: const AppText('新增项目'),
      content: SizedBox(
        width: 600,
        child: DirectoryScrollView(
          builder: (controller) => ListView(
            shrinkWrap: true,
            controller: controller,
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            children: [
              _ManagerField(
                label: '名称或按键',
                child: TextField(
                  controller: _key,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                ),
              ),
              const SizedBox(height: 16),
              _ManagerField(
                label: '参数值',
                child: TextField(
                  controller: _value,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                ),
              ),
              const SizedBox(height: 16),
              _ManagerField(
                label: '搜索可用选项或命令',
                child: TextField(
                  controller: _filter,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                  onChanged: (_) => setState(() {}),
                ),
              ),
              if (choices.isNotEmpty) ...[
                const SizedBox(height: 16),
                _ManagerField(
                  label: '选择建议',
                  child: SPDropdownButtonFormField<String>(
                    key: ValueKey(_filter.text),
                    isExpanded: true,
                    items: choices
                        .map(
                          (name) =>
                              DropdownMenuItem(value: name, child: Text(name)),
                        )
                        .toList(),
                    onChanged: (name) {
                      if (name != null) {
                        _key.text = name;
                      }
                    },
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
          child: const AppText('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop((_key.text, _value.text)),
          child: const AppText('确定'),
        ),
      ],
    );
  }
}

class _SourceDialog extends StatefulWidget {
  const _SourceDialog({
    required this.document,
    required this.onEdit,
    required this.apply,
    required this.save,
    required this.diskDiff,
    required this.errorText,
    this.selection,
  });
  final MpvDocumentSnapshot document;
  final ValueChanged<TextEditingValue> onEdit;
  final Future<void> Function(String) apply;
  final Future<void> Function() save;
  final Future<void> Function() diskDiff;
  final String Function(Object) errorText;
  final TextSelection? selection;
  @override
  State<_SourceDialog> createState() => _SourceDialogState();
}

class _SourceDialogState extends State<_SourceDialog> {
  final _sourceFocus = FocusNode();
  late final _language = _mpvCodeLanguage(
    widget.document.path,
    widget.document.kind,
  );
  late final _deferredSource = shouldDeferCodeHighlight(
    widget.document.text!,
    _language,
  );
  late bool _browsing = _deferredSource && widget.selection == null;
  late final _text = CodeEditingController.fromValue(
    language: _language,
    value: TextEditingValue(
      text: widget.document.text!,
      selection: widget.selection ?? const TextSelection.collapsed(offset: -1),
    ),
  );
  bool _saving = false;
  Future<String>? _preview;
  String? _error;
  bool _conflict = false;

  @override
  void initState() {
    super.initState();
    _text.addListener(_reportInput);
    if (widget.selection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _sourceFocus.requestFocus();
      });
    }
  }

  void _reportInput() => widget.onEdit(_text.value);

  Future<void> _finish({required bool save}) async {
    if (_saving) return;
    if (!_text.value.composing.isCollapsed) {
      setState(() => _error = '请先完成输入法组合。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _conflict = false;
    });
    try {
      await widget.apply(_text.text);
      if (save) await widget.save();
      if (mounted) Navigator.of(context).pop();
    } on MpvManagerException catch (error) {
      if (mounted) {
        setState(() {
          _error = widget.errorText(error);
          _conflict = error.code == 'conflict';
        });
      }
    } on FileSystemException catch (error) {
      if (mounted) setState(() => _error = widget.errorText(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _text.removeListener(_reportInput);
    _text.dispose();
    _sourceFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () {
          if (!_browsing) unawaited(_finish(save: true));
        },
      },
      child: Focus(autofocus: widget.selection == null, child: _dialog()),
    ),
  );

  Widget _dialog() => SPDialog(
    title: Tooltip(
      message: widget.document.path,
      child: Text(
        widget.document.path,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    content: SizedBox(
      width: 1000,
      height: 550,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const AppText('将源码修改应用到文件草稿，或显式保存文件。'),
          if (_error != null) AppText(_error!),
          if (_conflict)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: SPButton(
                onPressed: () async {
                  try {
                    await widget.diskDiff();
                  } on MpvManagerException catch (error) {
                    if (mounted) {
                      setState(() => _error = widget.errorText(error));
                    }
                  } on FileSystemException catch (error) {
                    if (mounted) {
                      setState(() => _error = widget.errorText(error));
                    }
                  }
                },
                label: const AppText('查看磁盘差异'),
              ),
            ),
          const SizedBox(height: 12),
          Expanded(child: _sourceContent()),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      if (_deferredSource && _preview == null)
        TextButton(
          onPressed: _saving
              ? null
              : () {
                  setState(() => _browsing = !_browsing);
                  if (!_browsing) _sourceFocus.requestFocus();
                },
          child: AppText(_browsing ? '编辑源码' : '源码'),
        ),
      if (_browsing)
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: _text.text)),
          child: const AppText('复制全文'),
        )
      else ...[
        TextButton(
          onPressed: _saving
              ? null
              : () => setState(() {
                  _preview = _preview == null
                      ? mpvTextDiff(widget.document.text!, _text.text)
                      : null;
                }),
          child: AppText(_preview != null ? '继续编辑' : '查看差异'),
        ),
        FilledButton(
          onPressed: _saving ? null : () => _finish(save: false),
          child: const AppText('应用到草稿'),
        ),
        TextButton(
          onPressed: _saving ? null : () => _finish(save: true),
          child: const AppText('保存文件'),
        ),
      ],
    ],
  );

  Widget _sourceContent() {
    if (_preview != null) {
      return FutureBuilder<String>(
        future: _preview,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return AppText(widget.errorText(snapshot.error!));
          }
          final diff = snapshot.data;
          if (diff == null) return const SizedBox.shrink();
          return _mpvDiffViewport(diff, _language);
        },
      );
    }
    return DirectoryScrollView(
      builder: (controller) => _browsing
          ? DeferredCodeView(
              _text.text,
              language: _language,
              controller: controller,
              padding: const EdgeInsets.all(12),
            )
          : SingleChildScrollView(
              controller: controller,
              child: TextField(
                controller: _text,
                focusNode: _sourceFocus,
                enabled: !_saving,
                maxLines: null,
                minLines: 20,
                contextMenuBuilder: buildClipboardHistoryMenu,
                style: codeTextStyle(context),
                decoration: const InputDecoration(border: OutlineInputBorder()),
              ),
            ),
    );
  }
}

String _optionCategory(String key) {
  if (RegExp(r'^(sub-|sid$|slang$|ass-|embeddedfonts)').hasMatch(key)) {
    return '字幕';
  }
  if (RegExp(r'^(audio-|ao$|af$|aid$|alang$|volume|mute$)').hasMatch(key)) {
    return '音频';
  }
  if (RegExp(
    r'^(cache|demuxer-|stream-|network-|http-|ytdl|tls-)',
  ).hasMatch(key)) {
    return '网络与缓存';
  }
  if (RegExp(
    r'^(window|fullscreen|fs$|border|ontop|geometry|autofit|screen|keepaspect|title)',
  ).hasMatch(key)) {
    return '窗口';
  }
  if (RegExp(
    r'^(video-|vo$|vf$|hwdec|gpu-|glsl-|scale|cscale|dscale|deband|interpolation|tone-mapping|target-|dither)',
  ).hasMatch(key)) {
    return '视频';
  }
  return '其他参数';
}

String _inputCategory(MpvLine line) {
  if (line.menuParts case final parts?) return parts.first.name;
  final command = line.value;
  final property = RegExp(
    r'(?:set|cycle|add|multiply|cycle-values)\s+([\w-]+)',
  ).firstMatch(command)?[1];
  if (property != null && _optionCategory(property) != '其他参数') {
    return _optionCategory(property);
  }
  if (RegExp(r'glsl-|shader|Anime4K', caseSensitive: false).hasMatch(command)) {
    return '着色器';
  }
  if (RegExp(
    r'^(?:seek|playlist-|frame-|stop|quit|revert-seek|ab-loop)',
  ).hasMatch(command)) {
    return '播放与导航';
  }
  if (RegExp(r'^(?:loadfile|loadlist|sub-add|audio-add)').hasMatch(command)) {
    return '文件';
  }
  if (RegExp(r'^(?:script-binding|script-message)').hasMatch(command)) {
    return '脚本命令';
  }
  return '其他命令';
}
