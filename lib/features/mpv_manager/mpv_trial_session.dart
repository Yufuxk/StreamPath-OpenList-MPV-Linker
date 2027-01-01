import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../domain/services/diagnostic_service.dart';
import '../../domain/services/mpv_session_controller.dart';
import 'mpv_diagnostics.dart';
import 'mpv_document.dart';
import 'mpv_launch_preview.dart';
import 'mpv_trial_plan.dart';

enum MpvTrialPhase {
  preparing,
  opening,
  playing,
  finished,
  stopped,
  launchError,
  loadError,
  playbackError,
}

enum MpvTrialLogLevel { error, warning, info }

typedef MpvTrialLog = ({
  MpvTrialLogLevel level,
  String message,
  MpvDiagnosticLocation? location,
});

typedef MpvTrialState = ({MpvTrialPhase phase, String? version, int? pid});

/// 生命周期仅持有本次 Process、私有 IPC 和本次临时目录。
class MpvTrialSession {
  MpvTrialSession(
    this.plan, {
    required this.onState,
    required this.onLog,
    this.temporaryBase,
  });

  final MpvTrialPlan plan;
  final void Function(MpvTrialState) onState;
  final void Function(MpvTrialLog) onLog;
  final Directory? temporaryBase;
  Process? _process;
  MpvSessionController? _ipc;
  Future<void>? _work;
  Future<void>? _terminating;
  bool _stopRequested = false;
  String? _version, _configRoot, _pipe, _end, _endError;
  int? _exit;
  bool _opening = false, _loaded = false;

  Future<void> start() => _work ??= _run();

  Future<void> stop() async {
    _stopRequested = true;
    final process = _process;
    if (process != null) await _terminate(process);
    await _work;
  }

  void _state(MpvTrialPhase phase) =>
      onState((phase: phase, version: _version, pid: _process?.pid));

  Future<void> _run() async {
    Directory? sandbox;
    StreamSubscription<String>? out, err;
    var outcome = MpvTrialPhase.launchError;
    _state(MpvTrialPhase.preparing);
    try {
      if (plan.blocked || _stopRequested) return;
      sandbox = await (temporaryBase ?? Directory.systemTemp).createTemp(
        'streampath-mpv-trial-',
      );
      final root = sandbox.path;
      final config = _configRoot = await plan.materialize(root);
      if (_stopRequested) return;
      final watch = await Directory(p.join(root, 'watch_later')).create();
      final pipe = _pipe =
          r'\\.\pipe\streampath-mpv-trial-'
          '${pid}_${p.basename(root)}';
      final schemeArgs = mpvSchemeArguments(plan.scheme, configRoot: config);
      final process = _process = await Process.start(
        plan.executable,
        [
          schemeArgs.directory,
          ?schemeArgs.profile,
          if (plan.inputOverride case final input?) '--input-conf=$input',
          '--idle=yes',
          '--no-keep-open',
          '--no-force-window',
          '--no-input-terminal',
          '--terminal=yes',
          '--msg-color=no',
          '--msg-level=all=info',
          '--no-use-filedir-conf',
          '--resume-playback=no',
          '--save-position-on-quit=no',
          '--watch-later-directory=${watch.path}',
          '--screenshot-directory=${p.join(root, 'screenshots')}',
          '--input-ipc-server=$pipe',
        ],
        workingDirectory: plan.scheme.directory,
        environment: {
          'MPV_HOME': root,
          'XDG_STATE_HOME': p.join(root, 'state'),
          'XDG_CACHE_HOME': p.join(root, 'cache'),
        },
      );
      unawaited(process.exitCode.then((code) => _exit = code));
      out = _lines(process.stdout).listen((line) {
        if (_ipc?.isConnected != true) _log(MpvTrialLogLevel.info, line);
      });
      err = _lines(
        process.stderr,
      ).listen((line) => _log(MpvTrialLogLevel.warning, line));
      if (_stopRequested) return;
      final ipc = _ipc = MpvSessionController(
        pipeName: pipe,
        onPlaybackEvent: _event,
      );
      final connected = await Future.any([
        ipc.connect(
          timeout: const Duration(seconds: 5),
          retryInterval: const Duration(milliseconds: 70),
        ),
        process.exitCode.then((_) => false),
      ]);
      if (_stopRequested) return;
      if (!connected || ipc.serverProcessId != process.pid) {
        _log(
          MpvTrialLogLevel.error,
          'MPV did not open the trial IPC${_exit == null ? '' : ' (exit $_exit)'}',
        );
        return;
      }
      _version = await ipc.getProperty('mpv-version') as String?;
      await ipc.command(['request_log_messages', 'info']);
      _opening = true;
      _state(MpvTrialPhase.opening);
      await ipc.command(['loadfile', plan.video, 'replace']);
      final untilLoaded = DateTime.now().add(const Duration(seconds: 15));
      while (!_stopRequested && _exit == null && _end == null) {
        if (!_loaded && DateTime.now().isAfter(untilLoaded)) {
          throw TimeoutException('MPV did not load the trial video');
        }
        await Future<void>.delayed(const Duration(milliseconds: 180));
        if (!_stopRequested && _exit == null) {
          await ipc.getProperty('idle-active');
        }
      }
      if (_endError case final error?) _log(MpvTrialLogLevel.error, error);
      outcome = _end == 'error' || (_exit != null && _exit != 0)
          ? _loaded
                ? MpvTrialPhase.playbackError
                : MpvTrialPhase.loadError
          : _loaded
          ? MpvTrialPhase.finished
          : MpvTrialPhase.loadError;
    } on ProcessException catch (error) {
      _log(MpvTrialLogLevel.error, 'MPV launch error ${error.errorCode}');
    } on FileSystemException catch (error) {
      _log(MpvTrialLogLevel.error, error.message);
    } on MpvManagerException catch (error) {
      _log(MpvTrialLogLevel.error, error.detail);
    } on TimeoutException catch (error) {
      outcome = _loaded
          ? MpvTrialPhase.playbackError
          : _opening
          ? MpvTrialPhase.loadError
          : MpvTrialPhase.launchError;
      _log(MpvTrialLogLevel.error, error.message ?? 'MPV response timed out');
    } on StateError catch (error) {
      if (_loaded) {
        outcome = (_end == 'quit' || _exit == 0)
            ? MpvTrialPhase.finished
            : MpvTrialPhase.playbackError;
      } else if (_opening) {
        outcome = MpvTrialPhase.loadError;
      }
      if (!_stopRequested && outcome != MpvTrialPhase.finished) {
        _log(MpvTrialLogLevel.error, error.message);
      }
    } finally {
      final process = _process;
      if (process != null) await _terminate(process);
      await _ipc?.dispose();
      await out?.cancel();
      await err?.cancel();
      try {
        await sandbox?.delete(recursive: true);
      } on FileSystemException catch (error) {
        _log(
          MpvTrialLogLevel.error,
          'Trial directory cleanup failed: ${error.path}',
        );
      }
      _state(_stopRequested ? MpvTrialPhase.stopped : outcome);
      _process = null;
    }
  }

  Future<void> _terminate(Process process) => _terminating ??= _quit(process);

  Future<void> _quit(Process process) async {
    if (_exit == null) {
      final ipc = _ipc;
      if (ipc != null && ipc.serverProcessId == process.pid) {
        // quit 可能先关闭管道，进程退出码是回收依据。
        unawaited(
          ipc.command(['quit']).then<void>((_) {}, onError: (Object _) {}),
        );
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
          return;
        } on TimeoutException {
          process.kill();
        }
      } else {
        process.kill();
      }
    }
    await process.exitCode;
  }

  void _event(Map<String, dynamic> event) {
    switch (event['event']) {
      case 'file-loaded':
        _loaded = true;
        _state(MpvTrialPhase.playing);
      case 'end-file':
        _end = event['reason'] as String?;
        _endError = event['file_error'] as String?;
      case 'log-message':
        if (event['text'] case final String message) {
          final level = switch (event['level']) {
            'fatal' || 'error' => MpvTrialLogLevel.error,
            'warn' => MpvTrialLogLevel.warning,
            _ => MpvTrialLogLevel.info,
          };
          _log(level, message);
        }
    }
  }

  void _log(MpvTrialLogLevel level, String raw) {
    if (raw.trim().isEmpty || _commandLine.hasMatch(raw)) return;
    final clipped = raw.length > 2048 ? raw.substring(0, 2048) : raw;
    final message = sanitizeMpvTrialLog(clipped, pipeName: _pipe);
    MpvDiagnosticLocation? location;
    for (final entry in plan.documents.entries) {
      final configRoot = _configRoot;
      final staged =
          configRoot != null && p.isWithin(plan.scheme.directory, entry.key)
          ? p.join(
              configRoot,
              p.relative(entry.key, from: plan.scheme.directory),
            )
          : entry.key;
      final match = RegExp(
        '${RegExp.escape(staged)}:(\\d+)',
        caseSensitive: !Platform.isWindows,
      ).firstMatch(clipped);
      if (match == null) continue;
      final document = entry.value;
      final line = int.parse(match[1]!);
      if (line >= 1 && line <= document.lines.length) {
        location = (document: document, line: document.lines[line - 1]);
      }
      break;
    }
    onLog((level: level, message: message, location: location));
  }
}

Stream<String> _lines(Stream<List<int>> stream) => stream
    .transform(const Utf8Decoder(allowMalformed: true))
    .transform(const LineSplitter());

final _commandLine = RegExp(
  r'command[ -]?line (?:options|arguments)',
  caseSensitive: false,
);
final _pipeToken = RegExp(r'\\\\\.\\pipe\\[^\s"\x27]+', caseSensitive: false);
final _credentials = RegExp(
  r'(?:proxy-authorization|cookie|api[_-]?key|secret|authorization)\s*[:=].*',
  caseSensitive: false,
);

String sanitizeMpvTrialLog(String text, {String? pipeName}) {
  final visible = pipeName == null ? text : text.replaceAll(pipeName, '[IPC]');
  return redactDiagnosticText(
    visible
        .replaceAll(_pipeToken, '[IPC]')
        .replaceAll(_credentials, '[REDACTED_AUTH]'),
  ).trim();
}
