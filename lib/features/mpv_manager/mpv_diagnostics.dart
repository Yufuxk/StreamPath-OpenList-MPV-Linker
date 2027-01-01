import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'mpv_document.dart';
import 'mpv_installation.dart';

enum MpvDiagnosticSeverity { error, warning, info }

enum MpvDiagnosticKind {
  missingDirectory,
  missingInclude,
  includeCycle,
  includeDepth,
  missingInput,
  missingShader,
  missingScript,
  unknownPath,
  readFailure,
  encoding,
  invalidLine,
  invalidValue,
  duplicate,
  shortcutConflict,
  missingProfile,
  profileCycle,
  conditionalProfile,
  dynamicScript,
  argumentOverride,
  externalChange,
}

typedef MpvDiagnosticDraft = ({
  MpvDocumentSnapshot baseline,
  MpvDocumentSnapshot document,
});

typedef MpvDiagnosticLocation = ({MpvDocumentSnapshot document, MpvLine line});

typedef MpvDiagnostic = ({
  MpvDiagnosticSeverity severity,
  MpvDiagnosticKind kind,
  MpvDiagnosticLocation? location,
  String detail,
  String? path,
});

Future<List<MpvDiagnostic>> scanMpvDiagnostics({
  required List<String> roots,
  required String executable,
  required List<String> args,
  required List<MpvDiagnosticDraft> drafts,
  required Map<String, MpvOptionInfo> options,
  String? schemeDirectory,
  String? profile,
}) => Isolate.run(
  () => _MpvDiagnosticScan(
    roots,
    executable,
    args,
    drafts,
    options,
    schemeDirectory,
    profile,
  ).run(),
);

class _MpvDiagnosticScan {
  _MpvDiagnosticScan(
    this.roots,
    this.executable,
    this.args,
    List<MpvDiagnosticDraft> drafts,
    this.options,
    this.schemeDirectory,
    this.profile,
  ) : drafts = {
        for (final draft in drafts) p.canonicalize(draft.document.path): draft,
      };

  final List<String> roots, args;
  final String executable;
  final Map<String, MpvDiagnosticDraft> drafts;
  final Map<String, MpvOptionInfo> options;
  final String? schemeDirectory, profile;
  final _issues = <MpvDiagnostic>[];
  final _visited = <String>{};
  final _including = <String>{};
  final _profiles = <String>{};
  final _profileRefs = <(String, String, MpvDiagnosticLocation)>[];
  final _launchOptions = <String, String>{};
  (String, MpvDiagnosticLocation?)? _input;

  static final _option = RegExp(r'^--([\w-]+)(?:=(.*))?$');

  List<MpvDiagnostic> run() {
    if (schemeDirectory case final directory?) {
      if (!Directory(directory).existsSync()) {
        _add(
          MpvDiagnosticSeverity.error,
          MpvDiagnosticKind.missingDirectory,
          path: directory,
        );
      }
    }
    final references = <(String, String)>[];
    var fileLocal = false;
    for (final arg in args.takeWhile((value) => value != '--')) {
      if (arg == '--{') fileLocal = true;
      if (arg == '--}') fileLocal = false;
      final match = _option.firstMatch(arg);
      if (match != null && !fileLocal) {
        final key = match[1]!;
        final value = match[2] ?? 'yes';
        _launchOptions[key] = value;
        references.add((key, value));
      }
    }
    for (final root in roots.reversed) {
      _visit(p.join(root, 'mpv.conf'), MpvDocumentKind.options);
    }
    for (final (key, value) in references) {
      if (key == 'include') {
        final path = _readableReference(
          value,
          MpvDiagnosticKind.missingInclude,
        );
        if (path != null) _visit(path, MpvDocumentKind.options);
      }
      _resources(key, value);
    }
    if (_launchOptions['input-conf'] case final input?) _input = (input, null);
    if (_input case (final value, final location)) {
      final path = _readableReference(
        value,
        MpvDiagnosticKind.missingInput,
        location: location,
      );
      if (path != null) _visit(path, MpvDocumentKind.input);
    } else {
      for (final root in roots) {
        final path = p.join(root, 'input.conf');
        if (File(path).existsSync() ||
            drafts.containsKey(p.canonicalize(path))) {
          _visit(path, MpvDocumentKind.input);
          break;
        }
      }
    }
    _checkProfiles();
    _issues.sort((a, b) => a.severity.index.compareTo(b.severity.index));
    return _issues;
  }

  void _add(
    MpvDiagnosticSeverity severity,
    MpvDiagnosticKind kind, {
    MpvDiagnosticLocation? location,
    String detail = '',
    String? path,
  }) => _issues.add((
    severity: severity,
    kind: kind,
    location: location,
    detail: detail,
    path: path,
  ));

  void _visit(
    String path,
    MpvDocumentKind kind, {
    MpvDiagnosticLocation? includedFrom,
  }) {
    try {
      final file = File(path);
      final exists = file.existsSync();
      final resolved = exists
          ? file.resolveSymbolicLinksSync()
          : p.join(
              file.parent.existsSync()
                  ? file.parent.resolveSymbolicLinksSync()
                  : p.absolute(file.parent.path),
              p.basename(path),
            );
      final key = p.canonicalize(resolved);
      if (_including.contains(key)) {
        _add(
          MpvDiagnosticSeverity.error,
          MpvDiagnosticKind.includeCycle,
          location: includedFrom,
          path: resolved,
        );
        return;
      }
      if (_including.length > 20) {
        _add(
          MpvDiagnosticSeverity.warning,
          MpvDiagnosticKind.includeDepth,
          location: includedFrom,
          path: resolved,
        );
        return;
      }
      if (!_visited.add(key)) return;
      final draft = drafts[key];
      if (!exists && draft == null) return;
      final disk = MpvDocumentSnapshot.parse(
        resolved,
        exists ? file.readAsBytesSync() : [],
        kind,
        exists: exists,
      );
      if (draft != null &&
          (disk.exists != draft.baseline.exists ||
              disk.revision != draft.baseline.revision)) {
        _add(
          MpvDiagnosticSeverity.warning,
          MpvDiagnosticKind.externalChange,
          path: resolved,
        );
      }
      final document =
          draft != null && draft.baseline.revision != draft.document.revision
          ? draft.document
          : disk;
      if (document.text == null) {
        _add(
          MpvDiagnosticSeverity.error,
          MpvDiagnosticKind.encoding,
          path: resolved,
        );
        return;
      }
      _including.add(key);
      try {
        _document(document);
      } finally {
        _including.remove(key);
      }
    } on FileSystemException {
      _add(
        MpvDiagnosticSeverity.error,
        MpvDiagnosticKind.readFailure,
        location: includedFrom,
        path: path,
      );
    }
  }

  void _document(MpvDocumentSnapshot document) {
    final keys = <(int, String), MpvLine>{};
    final alreadyReported = <int>{};
    _profiles.addAll(document.profiles.map((header) => header.scope));
    for (final line in document.lines) {
      final location = (document: document, line: line);
      if (line.kind == MpvLineKind.invalid) {
        _add(
          MpvDiagnosticSeverity.error,
          MpvDiagnosticKind.invalidLine,
          location: location,
        );
      }
      if (!line.enabled || line.kind != MpvLineKind.entry || line.menuOnly) {
        continue;
      }
      if (document.kind == MpvDocumentKind.input) {
        if (!alreadyReported.add(line.number)) continue;
        final conflicts = document.inputConflicts(
          line.key,
          line.effectiveInputSection,
          except: line,
        );
        if (conflicts.isNotEmpty) {
          _add(
            MpvDiagnosticSeverity.warning,
            MpvDiagnosticKind.shortcutConflict,
            location: location,
            detail: line.key,
          );
          for (final other in conflicts) {
            alreadyReported.add(other.number);
            _add(
              MpvDiagnosticSeverity.warning,
              MpvDiagnosticKind.shortcutConflict,
              location: (document: document, line: other),
              detail: other.key,
            );
          }
        }
        continue;
      }
      final key = line.key;
      final value = line.value;
      if (key == 'include') {
        final path = _readableReference(
          value,
          MpvDiagnosticKind.missingInclude,
          location: location,
        );
        if (path != null) {
          _visit(path, MpvDocumentKind.options, includedFrom: location);
        }
        continue;
      }
      if (key == 'profile') {
        for (final name in value.split(',').map((name) => name.trim())) {
          if (name.isNotEmpty) _profileRefs.add((line.scope, name, location));
        }
        continue;
      }
      if (key == 'profile-cond') {
        _add(
          MpvDiagnosticSeverity.info,
          MpvDiagnosticKind.conditionalProfile,
          location: location,
        );
      }
      if (key == 'input-conf' &&
          (line.scope.isEmpty || line.scope == 'default')) {
        _input = (value, location);
      } else if (key == 'input-conf') {
        _readableReference(
          value,
          MpvDiagnosticKind.missingInput,
          location: location,
        );
      }
      if (options[key]?.validate(
            value.isEmpty && options[key]?.type == 'Flag' ? 'yes' : value,
          ) !=
          null) {
        _add(
          MpvDiagnosticSeverity.error,
          MpvDiagnosticKind.invalidValue,
          location: location,
          detail: key,
        );
      }
      if (!_repeatableOption.hasMatch(key)) {
        if (keys[(line.block, key)] case final earlier?) {
          _add(
            MpvDiagnosticSeverity.warning,
            MpvDiagnosticKind.duplicate,
            location: location,
            detail: '$key · ${earlier.number}',
          );
        }
        keys[(line.block, key)] = line;
      }
      if (_launchOptions[key] case final override? when override != value) {
        _add(
          MpvDiagnosticSeverity.info,
          MpvDiagnosticKind.argumentOverride,
          location: location,
          detail: key,
        );
      }
      _resources(key, value, location: location);
    }
  }

  void _resources(String key, String value, {MpvDiagnosticLocation? location}) {
    for (final shader in mpvShaderPaths(key, value)) {
      _readableReference(
        shader,
        MpvDiagnosticKind.missingShader,
        location: location,
      );
    }
    for (final script in mpvScriptPaths(key, value)) {
      final path = _readableReference(
        script,
        MpvDiagnosticKind.missingScript,
        location: location,
        allowScriptDirectory: true,
      );
      if (path != null) {
        _add(
          MpvDiagnosticSeverity.info,
          MpvDiagnosticKind.dynamicScript,
          location: location,
          path: path,
        );
      }
    }
  }

  String? _readableReference(
    String raw,
    MpvDiagnosticKind kind, {
    MpvDiagnosticLocation? location,
    bool allowScriptDirectory = false,
  }) {
    try {
      final path = raw.contains(RegExp(r'\{(?:url|subfile|start)\}'))
          ? null
          : resolveMpvPath(raw, roots, executable);
      if (path == null) {
        _add(
          MpvDiagnosticSeverity.info,
          MpvDiagnosticKind.unknownPath,
          location: location,
          detail: raw,
        );
        return null;
      }
      final file = File(path);
      if (file.existsSync() ||
          ((kind == MpvDiagnosticKind.missingInclude ||
                  kind == MpvDiagnosticKind.missingInput) &&
              drafts.containsKey(p.canonicalize(path))) ||
          (allowScriptDirectory &&
              (File(p.join(path, 'main.lua')).existsSync() ||
                  File(p.join(path, 'main.js')).existsSync()))) {
        return path;
      }
      _add(
        MpvDiagnosticSeverity.error,
        kind,
        location: location,
        detail: raw,
        path: path,
      );
      return null;
    } on FileSystemException {
      _add(
        MpvDiagnosticSeverity.error,
        MpvDiagnosticKind.readFailure,
        location: location,
        detail: raw,
      );
      return null;
    }
  }

  void _checkProfiles() {
    final edges = <String, List<(String, MpvDiagnosticLocation)>>{};
    for (final (from, to, location) in _profileRefs) {
      if (_profiles.contains(to)) {
        (edges[from] ??= []).add((to, location));
      } else {
        _add(
          MpvDiagnosticSeverity.warning,
          MpvDiagnosticKind.missingProfile,
          location: location,
          detail: to,
        );
      }
    }
    if (profile case final name? when !_profiles.contains(name)) {
      _add(
        MpvDiagnosticSeverity.warning,
        MpvDiagnosticKind.missingProfile,
        detail: name,
      );
    }
    final visiting = <String>{};
    final seen = <String>{};
    void visit(String name) {
      if (!seen.add(name)) return;
      visiting.add(name);
      for (final (to, location)
          in edges[name] ?? const <(String, MpvDiagnosticLocation)>[]) {
        if (visiting.contains(to)) {
          _add(
            MpvDiagnosticSeverity.error,
            MpvDiagnosticKind.profileCycle,
            location: location,
            detail: to,
          );
        } else {
          visit(to);
        }
      }
      visiting.remove(name);
    }

    for (final name in edges.keys) {
      visit(name);
    }
  }
}

final _repeatableOption = RegExp(
  r'^(?:script|glsl-shader)$|-(?:append|add|pre|del|remove)$',
);
