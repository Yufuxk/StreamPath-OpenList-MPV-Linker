import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/features/mpv_manager/mpv_diagnostics.dart';
import 'package:streampath/features/mpv_manager/mpv_document.dart';
import 'package:streampath/features/mpv_manager/mpv_file_draft.dart';
import 'package:streampath/features/mpv_manager/mpv_installation.dart';

void main() {
  test('检查当前草稿、include 循环、同名物理块和快捷键区段', () async {
    final temp = Directory.systemTemp.createTempSync('mpv_static_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final dir = Directory(p.join(temp.path, '中文  空格 {配置}'))..createSync();
    final main = File(p.join(dir.path, 'mpv.conf'))
      ..writeAsStringSync(
        'include=~~/more.conf\nvolume=150\nvolume=20\n[anime]\nprofile=base\n[anime]\n'
        'glsl-shader=~~/缺失.glsl\n#glsl-shader=~~/ignored.glsl\nprofile-cond=width > 1000\n',
      );
    File(p.join(dir.path, 'more.conf')).writeAsStringSync(
      'include=~~/mpv.conf\ninclude=~~/absent.conf\n[base]\nprofile=anime\nscript=~~/missing.lua\n',
    );
    File(
      p.join(dir.path, 'input.conf'),
    ).writeAsStringSync('a seek 1\na seek 2\na {other} seek 3\n#a seek 4');
    final snapshot = MpvDocumentSnapshot.parse(
      main.path,
      main.readAsBytesSync(),
      MpvDocumentKind.options,
    );
    final draft = MpvFileDraft(snapshot);
    draft.apply(snapshot, snapshot.replaceText('# 配置😀\n${snapshot.text}'));
    Future<List<MpvDiagnostic>> scan() => scanMpvDiagnostics(
      roots: [dir.path],
      executable: p.join(temp.path, 'mpv.exe'),
      args: ['--volume=60'],
      drafts: [(baseline: draft.baseline, document: draft.document)],
      options: {
        'volume': const MpvOptionInfo('volume', 'Double', 100, 0, 130, []),
      },
      profile: 'anime',
    );
    final issues = await scan();
    Iterable<MpvDiagnostic> withKind(MpvDiagnosticKind kind) =>
        issues.where((issue) => issue.kind == kind);
    final shader = withKind(MpvDiagnosticKind.missingShader).single;
    expect(shader.detail, '~~/缺失.glsl');
    expect(shader.path, p.join(dir.path, '缺失.glsl'));
    expect(shader.location!.line.block, 2);
    expect(shader.location!.line.number, 8);
    expect(shader.location!.document.revision, draft.document.revision);
    expect(
      withKind(
        MpvDiagnosticKind.shortcutConflict,
      ).map((issue) => issue.location!.line.number),
      unorderedEquals([1, 2]),
    );
    for (final kind in [
      MpvDiagnosticKind.duplicate,
      MpvDiagnosticKind.invalidValue,
      MpvDiagnosticKind.missingScript,
      MpvDiagnosticKind.includeCycle,
      MpvDiagnosticKind.missingInclude,
      MpvDiagnosticKind.profileCycle,
      MpvDiagnosticKind.conditionalProfile,
      MpvDiagnosticKind.argumentOverride,
    ]) {
      expect(withKind(kind), isNotEmpty, reason: kind.name);
    }
    expect(withKind(MpvDiagnosticKind.externalChange), isEmpty);
    main.writeAsStringSync('# external\n');
    final changed = await scan();
    expect(
      changed
          .where((issue) => issue.kind == MpvDiagnosticKind.externalChange)
          .single
          .path,
      main.path,
    );
    expect(
      changed
          .where((issue) => issue.kind == MpvDiagnosticKind.missingShader)
          .single
          .location!
          .line
          .number,
      8,
    );
    expect(main.readAsStringSync(), '# external\n');
  });
}
