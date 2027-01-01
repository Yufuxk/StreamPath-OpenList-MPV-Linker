import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'mpv_document.dart';
import 'mpv_file_store.dart';
import 'mpv_installation.dart';

enum MpvImportKind { script, shader }

typedef _ImportFile = ({String path, int size, DateTime modified});
typedef MpvImportIssue = ({String path, String reason});

class MpvImportItem {
  const MpvImportItem._(
    this._files, {
    required this.source,
    required this.target,
    required this.directory,
    this.folders = const [],
    this.scriptSibling,
    this.requiredTarget,
    this.problem,
  });

  final String source, target;
  final bool directory;
  final List<_ImportFile> _files;
  final List<String> folders;
  final String? scriptSibling, requiredTarget, problem;

  Iterable<String> get sourceFiles => _files.map((file) => file.path);
}

class MpvImportPlan {
  const MpvImportPlan(this.root, this.kind, this.items, this.issues);

  final String root;
  final MpvImportKind kind;
  final List<MpvImportItem> items;
  final List<MpvImportIssue> issues;
}

class MpvImportResult {
  const MpvImportResult(this.completed, this.failures);

  final List<MpvImportItem> completed;
  final List<MpvImportIssue> failures;
}

Future<MpvImportPlan> previewMpvImport(
  String root,
  MpvImportKind kind,
  List<String> paths,
) => Isolate.run(() => _preview(root, kind, paths));

Future<MpvImportResult> applyMpvImport(
  MpvImportPlan plan,
  Set<String> selectedTargets,
) => Isolate.run(() => _apply(plan, selectedTargets));

MpvImportPlan _preview(String root, MpvImportKind kind, List<String> paths) {
  root = p.normalize(p.absolute(root));
  final items = <MpvImportItem>[];
  final issues = <MpvImportIssue>[];
  final destinations = <String>{};
  final seen = <String>{};

  bool addItem({
    required String source,
    required String target,
    required bool directory,
    required List<_ImportFile> files,
    List<String> folders = const [],
    String? scriptSibling,
    String? requiredTarget,
  }) {
    final destination = p.canonicalize(target);
    final sibling = scriptSibling == null
        ? null
        : p.canonicalize(scriptSibling);
    final problem =
        destinations.contains(destination) ||
            (sibling != null && destinations.contains(sibling)) ||
            _occupied(target) ||
            (scriptSibling != null && _occupied(scriptSibling))
        ? 'destinationExists'
        : null;
    if (problem == null) {
      destinations.add(destination);
      if (sibling != null) destinations.add(sibling);
    }
    items.add(
      MpvImportItem._(
        files,
        source: source,
        target: target,
        directory: directory,
        folders: folders,
        scriptSibling: scriptSibling,
        requiredTarget: requiredTarget,
        problem: problem,
      ),
    );
    return problem == null;
  }

  for (final input in paths) {
    final path = p.normalize(input);
    if (!seen.add(p.canonicalize(path))) continue;
    try {
      if (!p.isAbsolute(path) || path.startsWith(r'\\')) {
        throw const MpvManagerException('importLocalPath');
      }
      final type = _checkedType(path);
      final directory = type == FileSystemEntityType.directory;
      if (directory && (p.equals(path, root) || p.isWithin(path, root))) {
        throw const MpvManagerException('importNestedTarget');
      }
      final name = p.basename(path);
      final activeName = name.toLowerCase().endsWith('.disable')
          ? name.substring(0, name.length - '.disable'.length)
          : name;
      if (activeName.isEmpty) {
        throw const MpvManagerException('importLocalPath');
      }
      final fileList = <_ImportFile>[];
      final folders = <String>[];
      final String? scriptSource;
      if (kind == MpvImportKind.script) {
        scriptSource = directory
            ? _scriptEntry(path)
            : _isScript(activeName)
            ? path
            : null;
        if (scriptSource == null) {
          throw const MpvManagerException('importScriptEntry');
        }
      } else {
        scriptSource = null;
        if (!directory && !_isShader(path)) {
          throw const MpvManagerException('importShaderType');
        }
      }
      if (directory) {
        final pending = [path];
        while (pending.isNotEmpty) {
          final folder = pending.removeLast();
          for (final item in Directory(folder).listSync(followLinks: false)) {
            final child = item.path;
            switch (_checkedType(child)) {
              case FileSystemEntityType.directory:
                pending.add(child);
                if (kind == MpvImportKind.script) folders.add(child);
              case FileSystemEntityType.file:
                if (kind == MpvImportKind.script || _isShader(child)) {
                  fileList.add(_fingerprint(child));
                }
              default:
                throw const MpvManagerException('importLocalPath');
            }
          }
        }
        if (fileList.isEmpty) {
          throw const MpvManagerException('importShaderType');
        }
      } else {
        fileList.add(_fingerprint(path));
      }
      fileList.sort((a, b) => a.path.compareTo(b.path));
      final script = kind == MpvImportKind.script;
      final destinationDirectory = p.join(root, script ? 'scripts' : 'shaders');
      final target = p.join(
        destinationDirectory,
        script ? '$activeName.disable' : name,
      );
      final available = addItem(
        source: path,
        target: target,
        directory: directory,
        files: fileList,
        folders: folders,
        scriptSibling: script ? p.join(destinationDirectory, activeName) : null,
      );
      if (available && scriptSource != null) {
        final options = _associatedOptions(
          scriptSource,
          path,
          activeName,
          directory,
        );
        if (options != null) {
          addItem(
            source: options.path,
            target: p.join(root, 'script-opts', p.basename(options.path)),
            directory: false,
            files: [options],
            requiredTarget: target,
          );
        }
      }
    } on MpvManagerException catch (error) {
      issues.add((path: path, reason: error.code));
    } on FileSystemException {
      issues.add((path: path, reason: 'io'));
    }
  }
  return MpvImportPlan(root, kind, items, issues);
}

MpvImportResult _apply(MpvImportPlan plan, Set<String> selectedTargets) {
  final completed = <MpvImportItem>[];
  final failures = <MpvImportIssue>[];
  for (final item in plan.items) {
    if (item.problem != null || !selectedTargets.contains(item.target)) {
      continue;
    }
    if (item.requiredTarget != null &&
        !completed.any((entry) => entry.target == item.requiredTarget)) {
      failures.add((path: item.target, reason: 'importParentFailed'));
      continue;
    }
    try {
      _copyItem(plan.root, item, failures);
      completed.add(item);
    } on MpvManagerException catch (error) {
      failures.add((path: item.target, reason: error.code));
    } on FileSystemException {
      failures.add((path: item.target, reason: 'io'));
    }
  }
  return MpvImportResult(completed, failures);
}

void _copyItem(String root, MpvImportItem item, List<MpvImportIssue> failures) {
  _checkedType(root, allowMissing: true);
  final destinationParent = p.dirname(item.target);
  _checkedType(destinationParent, allowMissing: true);
  void checkTarget() {
    if (_occupied(item.target) ||
        (item.scriptSibling != null && _occupied(item.scriptSibling!))) {
      throw const MpvManagerException('destinationExists');
    }
  }

  checkTarget();
  Directory(root).createSync(recursive: true);
  _checkedType(root);
  final temporary = Directory(root).createTempSync('.streampath-import-');
  final staged = p.join(temporary.path, 'resource');
  try {
    if (item.directory) Directory(staged).createSync();
    for (final folder in item.folders) {
      if (_checkedType(folder) != FileSystemEntityType.directory) {
        throw const MpvManagerException('importSourceChanged');
      }
      Directory(
        p.join(staged, p.relative(folder, from: item.source)),
      ).createSync(recursive: true);
    }
    for (final file in item._files) {
      if (_fingerprint(file.path) != file) {
        throw const MpvManagerException('importSourceChanged');
      }
      final destination = item.directory
          ? p.join(staged, p.relative(file.path, from: item.source))
          : staged;
      File(destination).parent.createSync(recursive: true);
      _copyBytes(file.path, destination);
      if (_fingerprint(file.path) != file) {
        throw const MpvManagerException('importSourceChanged');
      }
    }
    Directory(destinationParent).createSync(recursive: true);
    _checkedType(destinationParent);
    checkTarget();
    publishMpvPath(staged, item.target);
  } finally {
    try {
      if (temporary.existsSync()) {
        if (!p.isWithin(root, temporary.resolveSymbolicLinksSync())) {
          throw const MpvManagerException('importLink');
        }
        temporary.deleteSync(recursive: true);
      }
    } on FileSystemException {
      failures.add((path: temporary.path, reason: 'importCleanup'));
    } on MpvManagerException {
      failures.add((path: temporary.path, reason: 'importCleanup'));
    }
  }
}

void _copyBytes(String source, String target) {
  final input = File(source).openSync();
  try {
    final output = File(target).openSync(mode: FileMode.write);
    try {
      final bytes = Uint8List(64 * 1024);
      int count;
      while ((count = input.readIntoSync(bytes)) != 0) {
        output.writeFromSync(bytes, 0, count);
      }
      output.flushSync();
    } finally {
      output.closeSync();
    }
  } finally {
    input.closeSync();
  }
}

FileSystemEntityType _checkedType(String path, {bool allowMissing = false}) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    final parent = p.dirname(path);
    if (!allowMissing || p.equals(parent, path)) {
      throw const MpvManagerException('missing');
    }
    if (_checkedType(parent, allowMissing: true) == FileSystemEntityType.file) {
      throw const MpvManagerException('destinationExists');
    }
    return type;
  }
  if (type == FileSystemEntityType.link) {
    throw const MpvManagerException('importLink');
  }
  final physical = type == FileSystemEntityType.directory
      ? Directory(path).resolveSymbolicLinksSync()
      : File(path).resolveSymbolicLinksSync();
  if (!p.equals(path, physical)) {
    throw const MpvManagerException('importLink');
  }
  return type;
}

_ImportFile _fingerprint(String path) {
  if (_checkedType(path) != FileSystemEntityType.file) {
    throw const MpvManagerException('importSourceChanged');
  }
  final stat = FileStat.statSync(path);
  return (path: path, size: stat.size, modified: stat.modified);
}

bool _occupied(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;

bool _isShader(String path) => p.extension(path).toLowerCase() == '.glsl';

bool _isScript(String path) =>
    const {'.lua', '.js'}.contains(p.extension(path).toLowerCase());

String? _scriptEntry(String folder) {
  for (final name in ['main.lua', 'main.js']) {
    final path = p.join(folder, name);
    if (_checkedType(path, allowMissing: true) == FileSystemEntityType.file) {
      return path;
    }
  }
  return null;
}

_ImportFile? _associatedOptions(
  String script,
  String source,
  String name,
  bool directory,
) {
  try {
    final content = File(script).readAsStringSync();
    final identifier = scriptOptionsIdentifier(
      content,
      p.basenameWithoutExtension(name).replaceAll(RegExp('[^a-zA-Z0-9]'), '_'),
    );
    if (identifier == null) return null;
    for (final folder in [if (directory) source, p.dirname(source)]) {
      final path = p.join(folder, 'script-opts', '$identifier.conf');
      if (_checkedType(path, allowMissing: true) == FileSystemEntityType.file) {
        return _fingerprint(path);
      }
    }
    return null;
  } on FormatException {
    return null;
  }
}
