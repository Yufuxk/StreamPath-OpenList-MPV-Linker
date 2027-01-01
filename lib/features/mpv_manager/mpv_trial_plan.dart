import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../core/constants.dart';
import '../../data/models/mpv_scheme.dart';
import 'mpv_document.dart';
import 'mpv_installation.dart';

enum MpvTrialSource { saved, draft }

enum MpvTrialFileUse {
  disk,
  draft,
  excludedDraft,
  external,
  unresolved,
  blocked,
}

typedef MpvTrialDraft = ({MpvDocumentSnapshot document, bool invalid});
typedef MpvTrialFile = ({String path, MpvTrialFileUse use});

class MpvTrialPlan {
  MpvTrialPlan._(
    this.scheme,
    this.executable,
    this.video,
    this.source,
    this.files,
    this.documents,
    this._copies,
    this.inputOverride,
  );

  final MpvScheme scheme;
  final String executable, video;
  final MpvTrialSource source;
  final List<MpvTrialFile> files;
  final Map<String, MpvDocumentSnapshot> documents;
  final Map<String, _MpvTrialCopy> _copies;
  final String? inputOverride;

  bool get blocked => files.any((file) => file.use == MpvTrialFileUse.blocked);

  Future<String> materialize(String sessionRoot) async {
    if (blocked) throw const MpvManagerException('trialPlan');
    if (source == MpvTrialSource.saved) return scheme.directory;
    final outputRoot = p.join(sessionRoot, 'config');
    await Isolate.run(() {
      Directory(outputRoot).createSync();
      for (final entry in _copies.entries) {
        final destination = File(p.join(outputRoot, entry.key));
        destination.parent.createSync(recursive: true);
        entry.value.write(destination);
      }
    });
    return outputRoot;
  }
}

Future<MpvTrialPlan> prepareMpvTrial({
  required MpvScheme scheme,
  required String executable,
  required String video,
  required MpvTrialSource source,
  required List<MpvTrialDraft> drafts,
  String? inputOverride,
}) => Isolate.run(
  () => _MpvTrialPlanner(
    scheme,
    executable,
    video,
    source,
    drafts,
    inputOverride,
  ).build(),
);

class _MpvTrialCopy {
  _MpvTrialCopy(this.path, {this.bytes});
  final String path;
  final List<int>? bytes;

  void write(File destination) {
    if (bytes case final data?) {
      destination.writeAsBytesSync(data);
      return;
    }
    final origin = File(path);
    if (!p.equals(origin.resolveSymbolicLinksSync(), path)) {
      throw MpvManagerException('trialPlan', path);
    }
    final input = origin.openSync();
    try {
      final output = destination.openSync(mode: FileMode.write);
      try {
        while (true) {
          final block = input.readSync(256 * 1024);
          if (block.isEmpty) break;
          output.writeFromSync(block);
        }
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
  }
}

class _MpvTrialPlanner {
  _MpvTrialPlanner(
    this.scheme,
    this.executable,
    this.video,
    this.source,
    List<MpvTrialDraft> drafts,
    this.inputOverride,
  ) : drafts = {
        for (final draft in drafts) p.canonicalize(draft.document.path): draft,
      };

  final MpvScheme scheme;
  final String executable, video;
  final MpvTrialSource source;
  final Map<String, MpvTrialDraft> drafts;
  final String? inputOverride;
  final copies = <String, _MpvTrialCopy>{};
  final documents = <String, MpvDocumentSnapshot>{};
  final listed = <MpvTrialFile>{};
  final visited = <String>{};
  final visitedDrafts = <String>{};
  bool get staged => source == MpvTrialSource.draft;
  String get root => scheme.directory;
  static const _processOptions = {'input-ipc-client', 'log-file', 'o'};

  MpvTrialPlan build() {
    final extension = p.extension(video).toLowerCase();
    if (!p.isAbsolute(video) ||
        video.startsWith(r'\\') ||
        !AppConstants.videoExtensions.contains(extension) ||
        !File(video).existsSync()) {
      throw const MpvManagerException('trialVideo');
    }
    if (!Directory(root).existsSync()) {
      throw const MpvManagerException('trialDirectory');
    }
    _config(p.join(root, 'mpv.conf'), MpvDocumentKind.options);
    _config(p.join(root, 'encoding-profiles.conf'), MpvDocumentKind.options);
    if (inputOverride == null) {
      _config(p.join(root, 'input.conf'), MpvDocumentKind.input);
    }
    final trialInput = inputOverride == null
        ? null
        : _reference(inputOverride!, 'input-conf', rewrite: staged);
    for (final directory in ['scripts', 'script-opts', 'shaders', 'fonts']) {
      final directoryPath = p.join(root, directory);
      _asset(directoryPath, optional: true);
      if (staged) {
        for (final draft in drafts.values) {
          if (p.isWithin(directoryPath, draft.document.path)) {
            _asset(draft.document.path);
          }
        }
      }
    }
    for (final entry in drafts.entries) {
      if (visitedDrafts.contains(entry.key)) continue;
      if (p.isWithin(root, entry.value.document.path)) {
        _mark(entry.value.document.path, MpvTrialFileUse.excludedDraft);
      }
    }
    return MpvTrialPlan._(
      scheme,
      executable,
      video,
      source,
      List.of(listed),
      documents,
      copies,
      trialInput,
    );
  }

  void _mark(String path, MpvTrialFileUse use) =>
      listed.add((path: path, use: use));

  String? _resolve(String value) {
    if (value.startsWith('~~/') ||
        value.startsWith('~~home/') ||
        value.startsWith('~~exe_dir/') ||
        value.startsWith('~/') ||
        p.isAbsolute(value) ||
        value.contains('://') ||
        value.isEmpty) {
      return resolveMpvPath(value, [root], executable);
    }
    return p.normalize(p.join(root, value));
  }

  String _reference(
    String value,
    String option, {
    required bool rewrite,
    int depth = 0,
  }) {
    final path = _resolve(value);
    if (path == null) {
      _mark(value, MpvTrialFileUse.unresolved);
      return value;
    }
    final local = p.isWithin(root, path);
    if (option == 'include' || option == 'input-conf') {
      _config(
        path,
        option == 'include' ? MpvDocumentKind.options : MpvDocumentKind.input,
        optional: false,
        depth: depth,
        copyHere: local && rewrite,
      );
    } else if (local && rewrite) {
      _asset(path);
    } else {
      _recordExternal(path, local: local);
    }
    final rooted = value.startsWith('~~/') || value.startsWith('~~home/');
    if (!rewrite || rooted) return value;
    return local
        ? '~~/${p.split(p.relative(path, from: root)).join('/')}'
        : path;
  }

  void _recordExternal(String path, {required bool local}) {
    final disk = FileSystemEntity.typeSync(path);
    _mark(
      path,
      disk == FileSystemEntityType.notFound
          ? MpvTrialFileUse.unresolved
          : local && !staged
          ? MpvTrialFileUse.disk
          : MpvTrialFileUse.external,
    );
    if (staged) {
      for (final draft in drafts.values) {
        if (p.equals(path, draft.document.path) ||
            disk == FileSystemEntityType.directory &&
                p.isWithin(path, draft.document.path)) {
          _mark(draft.document.path, MpvTrialFileUse.blocked);
          visitedDrafts.add(p.canonicalize(draft.document.path));
        }
      }
    }
  }

  void _config(
    String path,
    MpvDocumentKind kind, {
    bool optional = true,
    int depth = 0,
    bool? copyHere,
  }) {
    final local = p.isWithin(root, path);
    final copy = copyHere ?? (local && staged);
    final key = p.canonicalize(path);
    final draft = drafts[key];
    final disk = File(path);
    if (depth > 20) {
      _mark(
        path,
        staged ? MpvTrialFileUse.blocked : MpvTrialFileUse.unresolved,
      );
      return;
    }
    if (draft != null) {
      visitedDrafts.add(key);
      if (staged && (!copy || draft.invalid)) {
        _mark(path, MpvTrialFileUse.blocked);
      } else if (!staged) {
        _mark(path, MpvTrialFileUse.excludedDraft);
      }
    }
    if (!disk.existsSync() && !(copy && draft != null)) {
      if (!optional) _mark(path, MpvTrialFileUse.unresolved);
      return;
    }
    try {
      final realPath = disk.existsSync()
          ? disk.resolveSymbolicLinksSync()
          : path;
      if (copy && !p.equals(realPath, path)) {
        _mark(path, MpvTrialFileUse.blocked);
        return;
      }
      if (!visited.add(p.canonicalize(realPath))) return;
      final externalDraft = drafts[p.canonicalize(realPath)];
      if (staged && !copy && externalDraft != null) {
        _mark(realPath, MpvTrialFileUse.blocked);
      }
      final document = copy && draft != null
          ? draft.document
          : MpvDocumentSnapshot.parse(realPath, disk.readAsBytesSync(), kind);
      documents[realPath] = document;
      _mark(
        path,
        copy && draft != null
            ? MpvTrialFileUse.draft
            : local
            ? MpvTrialFileUse.disk
            : MpvTrialFileUse.external,
      );
      if (document.text == null) {
        _mark(
          path,
          staged ? MpvTrialFileUse.blocked : MpvTrialFileUse.unresolved,
        );
        return;
      }
      final changes = <MpvTextEdit>[];
      if (kind == MpvDocumentKind.options) {
        for (final line in document.entries.where((line) => line.enabled)) {
          if (_processOptions.contains(line.key)) {
            _mark(
              '$path:${line.number} · ${line.key}',
              MpvTrialFileUse.blocked,
            );
          }
          final value = _lineValue(line, rewrite: copy, depth: depth + 1);
          if (copy && value != line.value) {
            changes.addAll(document.setValue(line, value));
          }
        }
      }
      if (copy) {
        copies[p.relative(path, from: root)] = _MpvTrialCopy(
          path,
          bytes: document.apply(changes),
        );
      }
    } on FileSystemException {
      _mark(path, MpvTrialFileUse.blocked);
    }
  }

  String _lineValue(MpvLine line, {required bool rewrite, required int depth}) {
    if (line.key == 'include' || line.key == 'input-conf') {
      return _reference(line.value, line.key, rewrite: rewrite, depth: depth);
    }
    final paths = [
      ...mpvScriptPaths(line.key, line.value),
      ...mpvShaderPaths(line.key, line.value),
    ];
    if (paths.isEmpty) return line.value;
    final mapped = [
      for (final path in paths)
        _reference(path, line.key, rewrite: rewrite, depth: depth),
    ];
    if (mpvSingleShaderOptions.contains(line.key) ||
        line.key == 'script' ||
        line.key == 'scripts-append') {
      return mapped.single;
    }
    final tokens = splitMpvPathTokens(line.value);
    return [
      for (final (index, path) in mapped.indexed)
        path == paths[index] ? tokens[index] : escapeMpvPathToken(path),
    ].join(mpvPathSeparator);
  }

  void _asset(String path, {bool optional = false}) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    final key = p.canonicalize(path);
    final draft = drafts[key];
    if (copies.containsKey(p.relative(path, from: root))) return;
    if (type == FileSystemEntityType.notFound && !(staged && draft != null)) {
      if (!optional) _mark(path, MpvTrialFileUse.unresolved);
      return;
    }
    try {
      if (type == FileSystemEntityType.link) {
        _mark(
          path,
          staged ? MpvTrialFileUse.blocked : MpvTrialFileUse.external,
        );
      } else if (type == FileSystemEntityType.directory) {
        if (!p.equals(Directory(path).resolveSymbolicLinksSync(), path)) {
          _mark(
            path,
            staged ? MpvTrialFileUse.blocked : MpvTrialFileUse.external,
          );
          return;
        }
        for (final child in Directory(path).listSync(followLinks: false)) {
          _asset(child.path);
        }
      } else {
        if (draft != null) {
          visitedDrafts.add(key);
          if (staged && draft.invalid) {
            _mark(path, MpvTrialFileUse.blocked);
            return;
          }
          if (!staged) _mark(path, MpvTrialFileUse.excludedDraft);
        }
        _mark(
          path,
          staged && draft != null
              ? MpvTrialFileUse.draft
              : MpvTrialFileUse.disk,
        );
        if (staged) {
          copies[p.relative(path, from: root)] = _MpvTrialCopy(
            path,
            bytes: draft?.document.bytes,
          );
        }
      }
    } on FileSystemException {
      _mark(path, MpvTrialFileUse.blocked);
    }
  }
}
