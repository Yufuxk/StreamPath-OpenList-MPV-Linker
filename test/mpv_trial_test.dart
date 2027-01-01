import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/data/models/mpv_scheme.dart';
import 'package:streampath/features/mpv_manager/mpv_document.dart';
import 'package:streampath/features/mpv_manager/mpv_parameter_validation.dart';
import 'package:streampath/features/mpv_manager/mpv_trial_plan.dart';
import 'package:streampath/features/mpv_manager/mpv_trial_session.dart';

void main() {
  late Directory temp;
  late Directory schemeRoot;
  late MpvScheme scheme;
  late File video;
  late File conf;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('sp_trial_test_');
    schemeRoot = Directory(p.join(temp.path, '配置  {备份}'))..createSync();
    scheme = MpvScheme(
      'test',
      'Example',
      schemeRoot.resolveSymbolicLinksSync(),
      profile: 'anime',
    );
    video = File(p.join(temp.path, 'example.mp4'))..writeAsBytesSync([0]);
    conf = File(p.join(scheme.directory, 'mpv.conf'))
      ..writeAsStringSync('[anime]\r\nsub-font-size=20\r\n');
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Future<MpvTrialPlan> plan({
    required MpvTrialSource source,
    List<MpvTrialDraft> drafts = const [],
    String? input,
  }) => prepareMpvTrial(
    scheme: scheme,
    executable: p.join(temp.path, 'mpv.exe'),
    video: video.path,
    source: source,
    drafts: drafts,
    inputOverride: input,
  );

  test(
    'staged trial freezes draft bytes, rewrites owned references and keeps source unchanged',
    () async {
      final original = conf.readAsBytesSync();
      final nested = File(p.join(scheme.directory, 'sub', '动漫  {草稿}.conf'));
      final input = File(p.join(scheme.directory, 'input shortcut.conf'))
        ..writeAsStringSync('a seek 2\n');
      byRelative(scheme, 'shaders/A.glsl', '// shader');
      byRelative(scheme, 'watch_later/account', 'not a trial resource');
      byRelative(scheme, 'state/playback', 'not a trial resource');
      final mainText =
          'include="${nested.path}"\r\n[anime]\nsub-font-size=35\r\n';
      final mainDraft = MpvDocumentSnapshot.parse(conf.path, [
        ...[239, 187, 191],
        ...utf8.encode(mainText),
      ], MpvDocumentKind.options);
      final includeDraft = MpvDocumentSnapshot.parse(
        nested.path,
        utf8.encode('glsl-shader=~~/shaders/A.glsl\n'),
        MpvDocumentKind.options,
        exists: false,
      );
      final edits = [
        (document: mainDraft, invalid: false),
        (document: includeDraft, invalid: false),
      ];
      final saved = await plan(
        source: MpvTrialSource.saved,
        drafts: edits,
        input: input.path,
      );
      expect(saved.blocked, isFalse);
      expect(
        saved.files,
        contains((path: conf.path, use: MpvTrialFileUse.excludedDraft)),
      );
      expect(await saved.materialize(temp.path), scheme.directory);
      final staged = await plan(
        source: MpvTrialSource.draft,
        drafts: edits,
        input: input.path,
      );
      expect(staged.blocked, isFalse);
      expect(staged.inputOverride, '~~/input shortcut.conf');
      final root = await staged.materialize(temp.path);
      final rewritten = MpvDocumentSnapshot.parse(
        p.join(root, 'mpv.conf'),
        File(p.join(root, 'mpv.conf')).readAsBytesSync(),
        MpvDocumentKind.options,
      );
      expect(rewritten.hasBom, isTrue);
      expect(rewritten.entries.first.value, '~~/sub/动漫  {草稿}.conf');
      expect(rewritten.entries.last.value, '35');
      expect(
        File(p.join(root, 'sub', p.basename(nested.path))).readAsBytesSync(),
        includeDraft.bytes,
      );
      expect(File(p.join(root, 'shaders', 'A.glsl')).existsSync(), isTrue);
      expect(File(p.join(root, 'input shortcut.conf')).existsSync(), isTrue);
      expect(Directory(p.join(root, 'watch_later')).existsSync(), isFalse);
      expect(Directory(p.join(root, 'state')).existsSync(), isFalse);
      expect(conf.readAsBytesSync(), original);
      expect(nested.existsSync(), isFalse);
    },
  );

  test(
    'external referenced draft and protected options are reported rather than applied silently',
    () async {
      final external = File(p.join(temp.path, 'external.conf'))
        ..writeAsStringSync('volume=20');
      conf.writeAsStringSync(
        'include="${external.path}"\n[anime]\nsub-font-size=20\n',
      );
      final drafts = [
        (
          document: MpvDocumentSnapshot.parse(
            external.path,
            utf8.encode('volume=35'),
            MpvDocumentKind.options,
          ),
          invalid: false,
        ),
      ];
      final saved = await plan(source: MpvTrialSource.saved, drafts: drafts);
      expect(saved.blocked, isFalse);
      expect(
        saved.files,
        contains((path: external.path, use: MpvTrialFileUse.external)),
      );
      final staged = await plan(source: MpvTrialSource.draft, drafts: drafts);
      expect(
        staged.files,
        contains((path: external.path, use: MpvTrialFileUse.blocked)),
      );
      await expectLater(
        staged.materialize(temp.path),
        throwsA(isA<MpvManagerException>()),
      );
      conf.writeAsStringSync('log-file=blocked.log\n');
      expect((await plan(source: MpvTrialSource.saved)).blocked, isTrue);
      expect(
        File(p.join(scheme.directory, 'blocked.log')).existsSync(),
        isFalse,
      );
    },
  );

  test(
    'controlled option admission refuses process options and compound values',
    () async {
      final validator = MpvParameterValidation();
      expect(
        (await validator.run('no-exe', 'input-ipc-server', 'test')).verdict,
        MpvParameterVerdict.unsupported,
      );
      expect(
        (await validator.run(
          'no-exe',
          'sub-font-size',
          '11 --include=elsewhere',
        )).verdict,
        MpvParameterVerdict.unsupported,
      );
      expect(
        (await validator.run('no-exe', 'sub-font-size', 'help')).verdict,
        MpvParameterVerdict.unsupported,
      );
    },
  );

  test('private pipe, credentials and full authorization URLs are redacted', () {
    const pipe = r'\\.\pipe\streampath-user-random';
    final safe = sanitizeMpvTrialLog(
      'https://demo:password@example.org/video?token=abc $pipe Authorization: Bearer supersecret',
    );
    for (final sensitive in [
      'password',
      '/video',
      'abc',
      'random',
      'supersecret',
    ]) {
      expect(safe, isNot(contains(sensitive)));
    }
    expect(safe, contains('[IPC]'));
  });

  final executable = Platform.environment['STREAMPATH_MPV_TRIAL_EXE'];
  final clip = Platform.environment['STREAMPATH_MPV_TRIAL_VIDEO'];
  test(
    'real trial reports a media load error separately from a startup error',
    () async {
      final sandbox = Directory(p.join(temp.path, 'workspace'))..createSync();
      final trial = await prepareMpvTrial(
        scheme: scheme,
        executable: executable!,
        video: video.path,
        source: MpvTrialSource.saved,
        drafts: const [],
      );
      final states = <MpvTrialPhase>[];
      final session = MpvTrialSession(
        trial,
        temporaryBase: sandbox,
        onState: (state) => states.add(state.phase),
        onLog: (_) {},
      );
      await session.start();
      expect(states, [
        MpvTrialPhase.preparing,
        MpvTrialPhase.opening,
        MpvTrialPhase.loadError,
      ]);
      expect(sandbox.listSync(), isEmpty);
    },
    skip: executable == null ? 'No isolated MPV executable' : false,
  );
  test(
    'real CLI distinguishes accepted and rejected option values',
    () async {
      final valid = await MpvParameterValidation().run(
        executable!,
        'sub-font-size',
        '35',
      );
      expect(valid.verdict, MpvParameterVerdict.accepted, reason: valid.detail);
      final invalid = await MpvParameterValidation().run(
        executable,
        'sub-font-size',
        'broken',
      );
      expect(
        invalid.verdict,
        MpvParameterVerdict.rejected,
        reason: invalid.detail,
      );
    },
    skip: executable == null ? 'No isolated MPV executable' : false,
  );

  test(
    'real staged preview starts and stops one player and releases temporary files',
    () async {
      final sandbox = Directory(p.join(temp.path, 'workspace'))..createSync();
      conf.writeAsStringSync(
        'ao=null\nvo=null\npause=yes\n[anime]\nsub-font-size=20\n',
      );
      final fixture = await File(clip!).copy(video.path);
      final staged = await prepareMpvTrial(
        scheme: scheme,
        executable: executable!,
        video: fixture.path,
        source: MpvTrialSource.draft,
        drafts: const [],
      );
      final playing = Completer<void>();
      final phases = <MpvTrialPhase>[];
      final logs = <String>[];
      final session = MpvTrialSession(
        staged,
        temporaryBase: sandbox,
        onState: (state) {
          phases.add(state.phase);
          if (state.phase != MpvTrialPhase.preparing &&
              state.phase != MpvTrialPhase.opening &&
              !playing.isCompleted) {
            playing.complete();
          }
        },
        onLog: (entry) => logs.add(entry.message),
      );
      final run = session.start();
      try {
        await playing.future.timeout(const Duration(seconds: 12));
        expect(
          phases,
          contains(MpvTrialPhase.playing),
          reason: logs.join('\n'),
        );
      } finally {
        await session.stop();
        await run;
      }
      expect(phases.last, MpvTrialPhase.stopped);
      expect(sandbox.listSync(), isEmpty);
      expect(conf.readAsStringSync(), contains('sub-font-size=20'));
    },
    skip: executable == null || clip == null
        ? 'No isolated MPV/video fixtures'
        : false,
  );
}

void byRelative(MpvScheme scheme, String relative, String text) {
  final file = File(p.join(scheme.directory, relative));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(text);
}
