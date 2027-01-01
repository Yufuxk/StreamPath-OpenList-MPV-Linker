import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/features/mpv_manager/mpv_resource_import.dart';

void main() {
  late Directory fixture;
  late String root, sources;

  File write(String path, String content) => File(p.join(sources, path))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(content);

  setUp(() {
    fixture = Directory.systemTemp.createTempSync('mpv_resource_import_');
    root = p.join(fixture.path, '配置 根');
    sources = p.join(fixture.path, '本地资源');
  });

  tearDown(() => fixture.deleteSync(recursive: true));

  test('preview is read-only and a selected script is published disabled', () async {
    final source = write('示例.lua', 'local o = {}; options.read_options(o, "demo")');
    final opts = write('script-opts/demo.conf', 'active=yes');
    final plan = await previewMpvImport(root, MpvImportKind.script, [source.path]);
    expect(plan.issues, isEmpty);
    expect(plan.items, hasLength(2));
    expect(Directory(root).existsSync(), isFalse);
    expect(plan.items.last.requiredTarget, plan.items.first.target);
    final skipped = await applyMpvImport(plan, {});
    expect(skipped.completed, isEmpty);
    expect(Directory(root).existsSync(), isFalse);

    final result = await applyMpvImport(plan, plan.items.map((item) => item.target).toSet());
    expect(result.failures, isEmpty);
    expect(result.completed, hasLength(2));
    expect(File(p.join(root, 'scripts', '示例.lua.disable')).readAsBytesSync(), source.readAsBytesSync());
    expect(File(p.join(root, 'script-opts', 'demo.conf')).readAsBytesSync(), opts.readAsBytesSync());
    expect(File(p.join(root, 'scripts', '示例.lua')).existsSync(), isFalse);
  }, skip: !Platform.isWindows);

  test('directories keep relative resources and nested GLSL without touching configuration', () async {
    final main = write('script/main.js', 'let value = 1;');
    final icon = write('script/assets/icon.txt', 'icon source');
    Directory(p.join(sources, 'script', 'empty')).createSync();
    final shader = write('pack/pass one/A;测试.glsl', '//!HOOK MAIN');
    final ignored = write('pack/notes.txt', 'do not treat as a shader');
    for (final (kind, name) in [(MpvImportKind.script, 'script'), (MpvImportKind.shader, 'pack')]) {
      final plan = await previewMpvImport(root, kind, [p.join(sources, name)]);
      expect(plan.issues, isEmpty);
      final result = await applyMpvImport(plan, {plan.items.single.target});
      expect(result.failures, isEmpty);
      expect(result.completed, hasLength(1));
    }
    final scriptTarget = p.join(root, 'scripts', 'script.disable');
    expect(File(p.join(scriptTarget, 'main.js')).readAsBytesSync(), main.readAsBytesSync());
    expect(File(p.join(scriptTarget, 'assets', 'icon.txt')).readAsBytesSync(), icon.readAsBytesSync());
    expect(Directory(p.join(scriptTarget, 'empty')).existsSync(), isTrue);
    expect(
      File(p.join(root, 'shaders', 'pack', 'pass one', 'A;测试.glsl')).readAsBytesSync(),
      shader.readAsBytesSync(),
    );
    expect(ignored.existsSync(), isTrue);
    expect(File(p.join(root, 'shaders', 'pack', 'notes.txt')).existsSync(), isFalse);
    expect(File(p.join(root, 'mpv.conf')).existsSync(), isFalse);
  }, skip: !Platform.isWindows);

  test('same-name scripts and existing associated files are kept', () async {
    final first = write('first.lua', 'local opts = {}; options.read_options(opts, "test")');
    final second = write('second.lua', 'return 2');
    write('script-opts/test.conf', 'new=yes');
    final existing = File(p.join(root, 'script-opts', 'test.conf'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('original=yes');
    final disabled = File(p.join(root, 'scripts', 'second.lua.disable'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('original script');
    final plan = await previewMpvImport(root, MpvImportKind.script, [first.path, second.path]);
    expect(plan.items.map((item) => item.problem), [null, 'destinationExists', 'destinationExists']);
    final activeCollision = File(p.join(root, 'scripts', 'first.lua'))..writeAsStringSync('added after preview');
    final result = await applyMpvImport(plan, {plan.items.first.target});
    expect(result.completed, isEmpty);
    expect(result.failures.single.reason, 'destinationExists');
    expect(activeCollision.readAsStringSync(), 'added after preview');
    expect(existing.readAsStringSync(), 'original=yes');
    expect(disabled.readAsStringSync(), 'original script');
  }, skip: !Platform.isWindows);

  test('an interrupted copy leaves completed resources and no partial package', () async {
    final good = write('good.lua', 'return 1');
    final main = write('broken/main.lua', 'return 2');
    final gone = write('broken/z-resource.txt', 'data');
    final plan = await previewMpvImport(root, MpvImportKind.script, [good.path, main.parent.path]);
    gone.deleteSync();
    final result = await applyMpvImport(plan, plan.items.map((item) => item.target).toSet());
    expect(result.completed.single.source, good.path);
    expect(result.failures.single.reason, 'missing');
    expect(File(p.join(root, 'scripts', 'good.lua.disable')).existsSync(), isTrue);
    expect(Directory(p.join(root, 'scripts', 'broken.disable')).existsSync(), isFalse);
    expect(Directory(root).listSync().map((entry) => p.basename(entry.path)), ['scripts']);
  }, skip: !Platform.isWindows);

  test('preview rejects folders without an entry and targets inside the source', () async {
    final resource = write('folder/resource.txt', 'data');
    final noEntry = await previewMpvImport(root, MpvImportKind.script, [resource.parent.path]);
    expect(noEntry.issues.single.reason, 'importScriptEntry');
    final main = write('folder/main.lua', 'return 1');
    final nested = await previewMpvImport(p.join(main.parent.path, 'nested'), MpvImportKind.script, [main.parent.path]);
    expect(nested.issues.single.reason, 'importNestedTarget');
    expect(Directory(root).existsSync(), isFalse);
  });

  test('preview and publication reject a junction out of the selected directory', () async {
    final main = write('folder/main.lua', 'return 1');
    final outside = write('outside/other.lua', 'return 2');
    Future<void> junction(String link, String target) async {
      final result = await Process.run('cmd.exe', ['/d', '/c', 'mklink', '/J', link, target]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }
    final link = p.join(main.parent.path, 'junction');
    await junction(link, outside.parent.path);
    final linkedSource = await previewMpvImport(root, MpvImportKind.script, [main.parent.path]);
    expect(linkedSource.issues.single.reason, 'importLink');
    final plan = await previewMpvImport(root, MpvImportKind.script, [main.path]);
    Directory(root).createSync();
    await junction(p.join(root, 'scripts'), outside.parent.path);
    final result = await applyMpvImport(plan, {plan.items.single.target});
    expect(result.failures.single.reason, 'importLink');
    expect(outside.parent.listSync().map((entry) => p.basename(entry.path)), ['other.lua']);
  }, skip: !Platform.isWindows);
}
