import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/mpv_scheme.dart';
import 'package:streampath/data/models/player_config.dart';
import 'package:streampath/features/mpv_manager/mpv_document.dart';
import 'package:streampath/features/mpv_manager/mpv_file_store.dart';
import 'package:streampath/features/mpv_manager/mpv_installation.dart';
import 'package:streampath/features/mpv_manager/mpv_manager_page.dart';
import 'package:streampath/features/mpv_manager/mpv_option_guides.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/localization/mpv_manager_translations.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/code_highlight/code_highlight.dart';
import 'package:streampath/presentation/widgets/film_segmented_control.dart';
import 'package:streampath/presentation/widgets/section_switcher.dart';
import 'package:streampath/presentation/widgets/sp_dialog.dart';
import 'package:streampath/presentation/widgets/sp_menu.dart';

import 'helpers/pump_until.dart';

String? _readIfAvailable(File file) {
  try {
    return file.readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

void main() {
  setUpAll(() async {
    for (final entry in {
      'Segoe UI': 'segoeui.ttf',
      'Roboto': 'segoeui.ttf',
      'Microsoft YaHei': 'msyh.ttc',
      'Segoe MDL2 Assets': 'segmdl2.ttf',
      'Segoe Fluent Icons': 'SegoeIcons.ttf',
    }.entries) {
      final file = File('C:/Windows/Fonts/${entry.value}');
      if (file.existsSync()) {
        await (FontLoader(entry.key)..addFont(
              Future.value(ByteData.sublistView(file.readAsBytesSync())),
            ))
            .load();
      }
    }
    final codeFont = await rootBundle.load(
      'assets/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf',
    );
    await (FontLoader(
      'JetBrains Mono',
    )..addFont(Future.value(codeFont))).load();
  });
  late Directory temp;
  late MpvFileStore store;
  late MpvInstallationContext installation;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('mpv_manager_page_');
    store = MpvFileStore(p.join(temp.path, 'history'));
    final conf = File(p.join(temp.path, 'mpv.conf'))
      ..writeAsStringSync('# keep\r\nvolume = 20 # keep\r\n[anime]\nvo=gpu');
    final input = File(p.join(temp.path, 'input.conf'))
      ..writeAsStringSync('a seek 2\n');
    final script = File(p.join(temp.path, 'test.lua'))
      ..writeAsStringSync('return 1');
    final opts = File(p.join(temp.path, 'test.conf'))
      ..writeAsStringSync('enabled=yes');
    final shader = File(p.join(temp.path, 'test.glsl'))
      ..writeAsStringSync('//!HOOK MAIN\nvec4 hook(){return vec4(0);}');
    installation = MpvInstallationContext(
      'mpv.exe',
      [temp.path],
      [
        MpvManagedFile(conf.path, MpvDocumentKind.options, 'mpv.conf'),
        MpvManagedFile(input.path, MpvDocumentKind.input, 'input.conf'),
        MpvManagedFile(opts.path, MpvDocumentKind.scriptOptions, 'script-opts'),
      ],
      [MpvLocalScript(script.path, script.path, true, false, opts.path)],
      [shader.path],
      false,
      [],
    );
  });
  tearDown(() => temp.deleteSync(recursive: true));

  Future<void> open(
    WidgetTester tester,
    AppLanguage language, {
    bool narrow = false,
    bool glass = false,
    Size? size,
    double? textScale,
    bool disableAnimations = false,
    bool fromRoute = false,
    MpvCapabilityProbe Function()? probeFactory,
    PlayerConfig? previewPlayer,
    ValueChanged<MpvSchemeSettings>? onSchemesChanged,
  }) async {
    tester.view.physicalSize =
        size ?? (narrow ? const Size(600, 900) : const Size(1280, 900));
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final manager = RepaintBoundary(
      key: const Key('preview'),
      child: MpvManagerPage(
        player: const PlayerConfig(name: 'mpv', executable: 'mpv'),
        store: store,
        initialInstallation: installation,
        probeFactory: probeFactory,
        previewPlayer: previewPlayer,
        onSchemesChanged: onSchemesChanged,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: language.locale,
        supportedLocales: AppLanguage.values.map((e) => e.locale),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        theme: narrow
            ? AppTheme.light(glass: glass)
            : AppTheme.dark(glass: glass),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
            textScaler: TextScaler.linear(textScale ?? (narrow ? 1.6 : 1)),
          ),
          child: child!,
        ),
        home: fromRoute
            ? Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => Navigator.of(
                      context,
                    ).push<void>(MaterialPageRoute(builder: (_) => manager)),
                    child: const Text('Open manager'),
                  ),
                ),
              )
            : manager,
      ),
    );
    if (fromRoute) {
      await tester.tap(find.text('Open manager'));
      await tester.pump();
    }
    await pumpUntil(
      tester,
      () => find
          .text(AppLocalizations(language).text('当前 MPV'))
          .evaluate()
          .isNotEmpty,
      reason: 'Manager should load local fixtures.',
    );
    await tester.pumpAndSettle();
  }

  Future<void> selectTab(
    WidgetTester tester,
    String tab,
    Finder content,
  ) async {
    await tester.tap(find.text(tab));
    await pumpUntil(
      tester,
      () => content.evaluate().isNotEmpty,
      reason: 'The $tab tab should load.',
    );
    await tester.pumpAndSettle();
  }

  Future<void> controlKey(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  testWidgets('diagnostics expose a standalone check for one parameter', (
    tester,
  ) async {
    await open(tester, AppLanguage.simplifiedChinese);
    await selectTab(tester, '配置方案', find.text('静态诊断'));
    await tester.tap(find.text('静态诊断'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('验证单项参数'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(SPDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, 'include');
    await tester.enterText(fields.last, 'other.conf');
    await tester.pump();
    await tester.tap(find.text('验证参数'));
    await tester.pumpAndSettle();
    expect(find.text('该参数或值当前无法独立验证'), findsOneWidget);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();
    expect(find.byType(SPDialog), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'scheme registration is staged and copying shares the real directory',
    (tester) async {
      final conf = File(p.join(temp.path, 'mpv.conf'));
      final original = conf.readAsBytesSync();
      MpvSchemeSettings? changed;
      await open(
        tester,
        AppLanguage.simplifiedChinese,
        onSchemesChanged: (value) => changed = value,
      );
      await selectTab(tester, '配置方案', find.text('登记方案'));
      await tester.tap(find.text('登记方案'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('mpv-scheme-name')), '日常');
      await tester.enterText(
        find.byKey(const Key('mpv-scheme-profile')),
        'anime',
      );
      await tester.tap(find.text('应用到设置'));
      await pumpUntil(
        tester,
        () => changed?.schemes.length == 1,
        reason: 'Registration reached the settings draft.',
      );
      final scheme = changed!.schemes.single;
      expect(
        scheme.directory,
        await tester.runAsync(() => temp.resolveSymbolicLinks()),
      );
      await tester.tap(find.text('复制方案'));
      await tester.pumpAndSettle();
      expect(find.text('副本与原方案共用目录，文件编辑会影响两者。'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(changed!.schemes, hasLength(1));
      await tester.tap(find.text('复制方案'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用到设置'));
      await pumpUntil(
        tester,
        () => changed?.schemes.length == 2,
        reason: 'Copy reached the settings draft.',
      );
      expect(changed!.schemes.last.directory, scheme.directory);
      expect(changed!.schemes.last.id, isNot(scheme.id));
      expect(conf.readAsBytesSync(), orderedEquals(original));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'diagnostics target the physical source line and reject a changed file',
    (tester) async {
      final file = File(p.join(temp.path, 'mpv.conf'));
      const shader = 'glsl-shader=~~/缺失.glsl';
      const content = '# 中文😀\r\n[anime]\r\nvolume=20\n[anime]\r\n$shader\n';
      file.writeAsStringSync(content);
      await open(tester, AppLanguage.simplifiedChinese);
      await selectTab(tester, '配置方案', find.text('静态诊断'));
      await tester.tap(find.text('静态诊断'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扫描所选配置'));
      final locate = find.text('定位源码');
      await pumpUntil(
        tester,
        () => locate.evaluate().isNotEmpty,
        reason: 'Scan located the missing shader.',
      );
      await tester.tap(locate);
      await pumpUntil(
        tester,
        () => find.byType(SPDialog).evaluate().isNotEmpty,
        reason: 'The matching source opened.',
      );
      await tester.pumpAndSettle();
      final editor = tester.widget<TextField>(
        find.descendant(
          of: find.byType(SPDialog),
          matching: find.byType(TextField),
        ),
      );
      expect(editor.controller!.selection.textInside(content), shader);
      expect(editor.focusNode!.hasFocus, isTrue);
      expect(editor.style?.fontFamily, 'JetBrains Mono');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      file.writeAsStringSync('# appended externally\n$content');
      await tester.tap(locate);
      await pumpUntil(
        tester,
        () => find.text('定位目标已修改，请重新查找。').evaluate().isNotEmpty,
        reason: 'The old source position was rejected.',
      );
      expect(find.byType(SPDialog), findsNothing);
      expect(file.readAsStringSync(), '# appended externally\n$content');
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final language in AppLanguage.values) {
    testWidgets('scheme screens at 1.6 text scale in ${language.name}', (
      tester,
    ) async {
      final l10n = AppLocalizations(language);
      final player = PlayerConfig(
        name: 'mpv',
        executable: 'mpv',
        args: const [
          '--config-dir=D:/原配置',
          '--http-header-fields=Authorization: Bearer TEST_SECRET',
          '--profile=old',
          '{url}',
        ],
        mpvSchemes: MpvSchemeSettings(
          schemes: [
            MpvScheme(
              'anime',
              'Anime4K',
              p.join(temp.path, '长路径 目录 {保留}'),
              profile: 'anime',
            ),
          ],
          manualId: 'anime',
        ),
      );
      await open(
        tester,
        language,
        narrow: true,
        previewPlayer: player,
        onSchemesChanged: (_) {},
      );
      await tester.ensureVisible(find.text(l10n.text('配置方案')));
      await selectTab(tester, l10n.text('配置方案'), find.text(l10n.text('启动预览')));
      await tester.tap(find.text(l10n.text('启动预览')));
      await tester.pumpAndSettle();
      expect(find.text(l10n.text('启动参数差异')), findsOneWidget);
      expect(
        find.textContaining('TEST_SECRET', findRichText: true),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  Future<void> parameterList(
    WidgetTester tester,
    String from,
    String to,
  ) async {
    await tester.tap(find.byTooltip(from));
    await tester.pumpAndSettle();
    await tester.tap(find.text(to).last);
    await tester.pumpAndSettle();
  }

  Future<void> configurationTool(WidgetTester tester, String label) async {
    await tester.tap(find.byTooltip('Configuration tools'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await pumpUntil(
      tester,
      () => find.byType(SPDialog).evaluate().isNotEmpty,
      reason: 'The configuration tool should open after reading the files.',
    );
    await tester.pumpAndSettle();
  }

  File includeFile(String name, String content) {
    final file = File(p.join(temp.path, name))..writeAsStringSync(content);
    installation = MpvInstallationContext(
      installation.executable,
      installation.roots,
      [
        ...installation.files,
        MpvManagedFile(file.path, MpvDocumentKind.options, 'include'),
      ],
      installation.scripts,
      installation.shaders,
      installation.configDisabled,
      installation.diagnostics,
    );
    return file;
  }

  test('every manager string has all four languages', () {
    for (final entry in mpvManagerTranslations.entries) {
      expect(entry.value, hasLength(3), reason: entry.key);
      for (final language in AppLanguage.values.skip(1)) {
        expect(
          AppLocalizations(language).text(entry.key),
          entry.value[language.index - 1],
        );
      }
    }
    final source =
        [
              'mpv_manager_page.dart',
              'mpv_parameter_catalog.dart',
              'mpv_profiles.dart',
              'mpv_shortcut_editor.dart',
              'mpv_shortcut_menu.dart',
              'mpv_option_guides.dart',
            ]
            .map(
              (file) =>
                  File('lib/features/mpv_manager/$file').readAsStringSync(),
            )
            .join('\n');
    final missing = <String>{};
    final searchAliases = mpvOptionGuides.values
        .map((guide) => guide.aliases)
        .toSet();
    for (final match in RegExp(
      r"'([^'\r\n]*[\u4e00-\u9fff][^'\r\n]*)'",
    ).allMatches(source)) {
      final label = match[1]!;
      if (label.contains(r'${') ||
          label.contains(r'\u') ||
          searchAliases.contains(label)) {
        continue;
      }
      if (AppLocalizations(
        AppLanguage.english,
      ).text(label).contains(RegExp(r'[\u4e00-\u9fff]'))) {
        missing.add(label);
      }
    }
    expect(missing, isEmpty);
  });

  testWidgets(
    'catalog searches all names and fetches details only on selection',
    (tester) async {
      final executable = _CatalogProbe();
      final file = File(p.join(temp.path, 'mpv.conf'));
      final original = file.readAsBytesSync();
      await open(tester, AppLanguage.english, probeFactory: () => executable);
      await selectTab(tester, 'MPV options', find.text('volume'));
      await parameterList(tester, 'Configured', 'Available options');
      final search = find.widgetWithText(TextField, 'Search available options');
      await tester.enterText(search, '硬解');
      await tester.pumpAndSettle();
      expect(find.text('Hardware decoding'), findsOneWidget);
      expect(executable.lookups, isEmpty);
      expect(file.readAsBytesSync(), original);
      await tester.enterText(search, '--option_128');
      await tester.pumpAndSettle();
      await tester.tap(find.text('option_128'));
      await pumpUntil(
        tester,
        () => find
            .text('The local MPV did not return option details.')
            .evaluate()
            .isNotEmpty,
        reason: 'The final catalog entry is supported without option-info.',
      );
      expect(executable.lookups, [
        <String>{'option_128'},
      ]);
      final value = find.descendant(
        of: find.byType(SPDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(value, '5');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to this scope'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, '5'), findsOneWidget);
      expect(file.readAsBytesSync(), original);
      expect(await tester.runAsync(store.history), isEmpty);
      await parameterList(tester, 'Configured', 'Modified');
      expect(find.widgetWithText(TextField, '5'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await pumpUntil(
        tester,
        () => find
            .textContaining('No matching modified options')
            .evaluate()
            .isNotEmpty,
        reason: 'Undo clears the modification.',
      );
      expect(file.readAsBytesSync(), original);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('browse and navigate a declaration across files without edits', (
    tester,
  ) async {
    const extraText =
        '# keep\n[anime]\nsub-scale=1.2\n[anime]\nsub-scale=1.8 # second\n';
    final extra = includeFile('extra.conf', extraText);
    final file = File(p.join(temp.path, 'mpv.conf'));
    final original = file.readAsBytesSync();
    await open(tester, AppLanguage.english);
    await selectTab(tester, 'MPV options', find.text('volume'));
    await configurationTool(tester, 'Search configuration files');
    final search = find.descendant(
      of: find.byType(SPDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(search, '字幕大小 anime');
    await tester.pumpAndSettle();
    expect(find.text('sub-scale=1.2'), findsOneWidget);
    await tester.tap(find.text('sub-scale=1.8'));
    await pumpUntil(
      tester,
      () => find.widgetWithText(TextField, '1.8').evaluate().isNotEmpty,
      reason: 'The second duplicate in the include should be visible.',
    );
    expect(find.text('[anime] · 4'), findsOneWidget);
    await configurationTool(tester, 'Search configuration files');
    expect(tester.widget<TextField>(search).controller!.text, '字幕大小 anime');
    await tester.tap(
      find.text(AppLocalizations(AppLanguage.english).text('关闭')),
    );
    await tester.pumpAndSettle();
    expect(file.readAsBytesSync(), original);
    expect(extra.readAsStringSync(), extraText);
    expect(await tester.runAsync(store.history), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'profile preview names references and stages one exact block across files',
    (tester) async {
      const extraText =
          '# keep\n  [anime] # block\r\nprofile-cond=width > 1000\nsub-scale=2\n[default]\nvolume=30';
      final extra = includeFile('extra.conf', extraText);
      final file = File(p.join(temp.path, 'mpv.conf'))
        ..writeAsStringSync('profile=anime\n[anime]\nvo=gpu\n');
      final original = file.readAsBytesSync();
      await open(tester, AppLanguage.english);
      await selectTab(tester, 'MPV options', find.text('profile'));
      await configurationTool(tester, 'Manage profiles');
      expect(find.textContaining('profile-cond=width > 1000'), findsOneWidget);
      final profile = find.ancestor(
        of: find.textContaining('profile-cond=width > 1000'),
        matching: find.byType(ListTile),
      );
      await tester.tap(
        find.descendant(
          of: profile,
          matching: find.byTooltip('Profile actions'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rename profile'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(SPDialog),
          matching: find.byType(TextField),
        ),
        'cinema',
      );
      final confirm = AppLocalizations(AppLanguage.english).text('确定');
      await tester.tap(find.text(confirm));
      await pumpUntil(
        tester,
        () => find.text('Preview profile change').evaluate().isNotEmpty,
        reason: 'The change requires preview and confirmation.',
      );
      expect(find.textContaining('profile=anime'), findsWidgets);
      expect(extra.readAsStringSync(), extraText);
      await tester.tap(find.widgetWithText(FilledButton, 'Rename profile'));
      await pumpUntil(
        tester,
        () => find.text('[cinema] · 2').evaluate().isNotEmpty,
        reason:
            'The draft must select the renamed physical block in the other file.',
      );
      expect(file.readAsBytesSync(), original);
      expect(extra.readAsStringSync(), extraText);
      await tester.tap(find.text('Save file'));
      final saved = AppLocalizations(
        AppLanguage.english,
      ).text('已保存，重新启动播放器后生效。');
      await pumpUntil(
        tester,
        () => find.text(saved).evaluate().isNotEmpty,
        reason: 'The rename should save.',
      );
      expect(
        extra.readAsStringSync(),
        extraText.replaceFirst('[anime]', '[cinema]'),
      );
      expect(file.readAsBytesSync(), original);
      expect(await tester.runAsync(store.history), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  for (final language in AppLanguage.values) {
    testWidgets('option catalog and probe failure in ${language.name}', (
      tester,
    ) async {
      final file = File(p.join(temp.path, 'mpv.conf'))
        ..writeAsStringSync('newer-custom=abc\n');
      final l10n = AppLocalizations(language);
      await open(
        tester,
        language,
        narrow: true,
        glass: true,
        probeFactory: () => _CatalogProbe(fail: true),
      );
      await selectTab(tester, l10n.text('MPV 参数'), find.text('newer-custom'));
      await parameterList(tester, l10n.text('已配置'), l10n.text('可用参数'));
      expect(find.text(l10n.text('无法读取 MPV 参数信息，可继续使用文本编辑。')), findsOneWidget);
      await parameterList(tester, l10n.text('可用参数'), l10n.text('已配置'));
      await tester.enterText(find.widgetWithText(TextField, 'abc'), 'def');
      await tester.pumpAndSettle();
      expect(find.text(l10n.text('有未保存修改')), findsOneWidget);
      expect(file.readAsStringSync(), 'newer-custom=abc\n');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  for (final language in AppLanguage.values) {
    for (final narrow in [false, true]) {
      testWidgets('manager layout ${language.name} narrow=$narrow', (
        tester,
      ) async {
        await open(tester, language, narrow: narrow);
        final l10n = AppLocalizations(language);
        for (final label in ['MPV 参数', '快捷键', '本地插件', '着色器', '更改记录', '概览']) {
          await tester.ensureVisible(find.text(l10n.text(label)).first);
          await tester.tap(find.text(l10n.text(label)).first);
          await tester.pump();
          await pumpUntil(
            tester,
            () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
            reason: 'Tab should be available.',
          );
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '$label ${language.name}',
          );
        }
        if (language == AppLanguage.english && !narrow) {
          await tester.runAsync(() async {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(const Key('preview')),
            );
            final image = await boundary.toImage();
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            final output = File('build/mpv-manager-ui/overview-en.png');
            output.parent.createSync(recursive: true);
            output.writeAsBytesSync(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      });
    }
  }

  for (final language in AppLanguage.values) {
    for (final narrow in [false, true]) {
      testWidgets(
        'all manager tabs keep labels outside fields ${language.name} narrow=$narrow',
        (tester) async {
          await open(
            tester,
            language,
            glass: true,
            narrow: narrow,
            size: narrow ? const Size(600, 760) : const Size(1920, 1080),
          );
          final l10n = AppLocalizations(language);
          for (final label in ['MPV 参数', '快捷键', '本地插件', '着色器', '更改记录', '概览']) {
            await tester.ensureVisible(find.text(l10n.text(label)).first);
            await tester.tap(find.text(l10n.text(label)).first);
            await tester.pump();
            await pumpUntil(
              tester,
              () => label == 'MPV 参数'
                  ? find
                        .byKey(const ValueKey('mpv-parameter-workspace'))
                        .evaluate()
                        .isNotEmpty
                  : label == '本地插件'
                  ? find
                        .widgetWithText(OutlinedButton, l10n.text('配置'))
                        .evaluate()
                        .isNotEmpty
                  : !['快捷键', '着色器'].contains(label) ||
                        find
                            .text(
                              p.join(
                                temp.path,
                                label == '快捷键' ? 'input.conf' : 'mpv.conf',
                              ),
                            )
                            .evaluate()
                            .isNotEmpty,
              reason: 'Editor should finish reading its file.',
            );
            await tester.pumpAndSettle();
            final expectedActions = switch (label) {
              '概览' => ['浏览其他配置目录', '源码'],
              'MPV 参数' => ['重新加载', '新增项目', '新增 profile'],
              '快捷键' => ['源码', '重新加载', '新增项目'],
              '本地插件' => ['源码', '配置', '关联配置'],
              '着色器' => ['源码', '重新加载'],
              _ => <String>[],
            };
            for (final action in ['重新扫描', ...expectedActions]) {
              expect(
                find.widgetWithText(OutlinedButton, l10n.text(action)),
                findsWidgets,
                reason: '$label ${language.name}: $action',
              );
            }
            final navigation = find.byWidgetPredicate(
              (widget) => widget is FilmSegmentedControl,
            );
            final navigationRect = tester.getRect(navigation);
            for (final tabLabel in [
              '概览',
              'MPV 参数',
              '快捷键',
              '本地插件',
              '着色器',
              '更改记录',
            ]) {
              final title = find.descendant(
                of: navigation,
                matching: find.text(l10n.text(tabLabel)),
              );
              final button = find
                  .ancestor(of: title, matching: find.byType(TextButton))
                  .first;
              final titleRect = tester.getRect(title);
              final buttonRect = tester.getRect(button);
              expect(titleRect.center.dx, closeTo(buttonRect.center.dx, .5));
              expect(titleRect.center.dy, closeTo(buttonRect.center.dy, .5));
              expect(
                titleRect.center.dy,
                closeTo(navigationRect.center.dy, .5),
              );
              expect(tester.widget<Text>(title).style?.fontSize, 14);
              expect(tester.widget<Text>(title).style?.fontFamily, isNotNull);
            }
            final selectedButton = find
                .ancestor(
                  of: find.descendant(
                    of: navigation,
                    matching: find.text(l10n.text(label)),
                  ),
                  matching: find.byType(TextButton),
                )
                .first;
            final selection = find.descendant(
              of: navigation,
              matching: find.byType(FractionallySizedBox),
            );
            expect(
              tester.getCenter(selection).dx,
              closeTo(tester.getCenter(selectedButton).dx, .5),
            );
            expect(
              tester.getCenter(selection).dy,
              closeTo(navigationRect.center.dy, .5),
            );
            for (final field in tester.widgetList<InputDecorator>(
              find.byType(InputDecorator),
            )) {
              expect(
                field.decoration.labelText,
                isNull,
                reason: 'Floating labels must not overlap surrounding content.',
              );
            }
            for (final card in tester.renderObjectList<RenderBox>(
              find.byType(Card),
            )) {
              expect(card.size.width, lessThanOrEqualTo(1200));
            }
            if (label == 'MPV 参数' || label == '快捷键') {
              final keyField = find.widgetWithText(
                TextField,
                label == 'MPV 参数' ? '20' : 'seek 2',
              );
              final caption = find.text(
                l10n.text(label == 'MPV 参数' ? '参数值' : '命令'),
              );
              await tester.scrollUntilVisible(
                keyField,
                160,
                scrollable: find
                    .byWidgetPredicate(
                      (widget) =>
                          widget is Scrollable &&
                          widget.axisDirection == AxisDirection.down,
                    )
                    .first,
              );
              await tester.pumpAndSettle();
              if (narrow && label == '快捷键') {
                expect(
                  tester.getRect(caption).bottom,
                  lessThanOrEqualTo(tester.getRect(keyField).top - 7),
                );
              }
            }
            if (label == '着色器') {
              expect(find.text(l10n.text('参数分类')), findsNothing);
              expect(find.text(l10n.text('搜索参数、按键或命令')), findsNothing);
              final addShader = find.widgetWithText(
                OutlinedButton,
                l10n.text('加入当前作用域'),
              );
              await tester.scrollUntilVisible(
                addShader,
                160,
                scrollable: find
                    .byWidgetPredicate(
                      (widget) =>
                          widget is Scrollable &&
                          widget.axisDirection == AxisDirection.down,
                    )
                    .first,
              );
              expect(addShader, findsOneWidget);
            }
            expect(
              tester.takeException(),
              isNull,
              reason: '$label ${language.name}',
            );
          }
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        },
      );
    }
    testWidgets('manager dialogs keep fields readable ${language.name}', (
      tester,
    ) async {
      final doc = await tester.runAsync(
        () =>
            store.load(p.join(temp.path, 'mpv.conf'), MpvDocumentKind.options),
      );
      await tester.runAsync(
        () => store.commit(doc!, doc.setValue(doc.entries.first, '21')),
      );
      await open(
        tester,
        language,
        glass: true,
        size: const Size(720, 700),
        textScale: 1.6,
      );
      final l10n = AppLocalizations(language);
      Future<void> click(String text) async {
        final finder = find.text(l10n.text(text)).first;
        await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await click('MPV 参数');
      await pumpUntil(
        tester,
        () => find.text(l10n.text('新增项目')).evaluate().isNotEmpty,
        reason: 'Options should load.',
      );
      await click('新增项目');
      for (final field in tester.widgetList<InputDecorator>(
        find.byType(InputDecorator),
      )) {
        expect(field.decoration.labelText, isNull);
      }
      expect(tester.takeException(), isNull);
      await click('取消');
      await tester.tap(find.byTooltip(l10n.text('参数操作')).first);
      await tester.pumpAndSettle();
      expect(find.text(l10n.text('删除')), findsOneWidget);
      await click('修改名称');
      for (final field in tester.widgetList<InputDecorator>(
        find.byType(InputDecorator),
      )) {
        expect(field.decoration.labelText, isNull);
      }
      expect(tester.takeException(), isNull);
      await click('取消');
      await click('源码');
      await pumpUntil(
        tester,
        () => find
            .byKey(const ValueKey('mpv-parameter-source'))
            .evaluate()
            .isNotEmpty,
        reason: 'The source pane should open.',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await click('更改记录');
      for (final action in ['查看差异', '恢复文件']) {
        expect(
          find.widgetWithText(OutlinedButton, l10n.text(action)),
          findsOneWidget,
        );
      }
      await click('查看差异');
      await pumpUntil(
        tester,
        () => find.byType(Dialog).evaluate().isNotEmpty,
        reason: 'The history diff should finish computing.',
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<CodeText>(find.byType(CodeText)).language,
        CodeLanguage.configuration,
      );
      expect(tester.takeException(), isNull);
      await click('关闭');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  testWidgets(
    'Enter stages a value and explicit save writes exactly one record',
    (tester) async {
      await open(tester, AppLanguage.english);
      await tester.tap(find.text('MPV options'));
      await pumpUntil(
        tester,
        () => find.widgetWithText(TextField, '20').evaluate().isNotEmpty,
        reason: 'Option editor should load.',
      );
      final valueField = find.widgetWithText(TextField, '20');
      await tester.enterText(valueField, '35');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      final file = File(p.join(temp.path, 'mpv.conf'));
      expect(file.readAsStringSync(), contains('volume = 20'));
      expect(await tester.runAsync(store.history), isEmpty);
      expect(find.text('Unsaved changes'), findsOneWidget);
      await tester.tap(find.text('Save file'));
      await pumpUntil(
        tester,
        () =>
            _readIfAvailable(
              File(p.join(temp.path, 'mpv.conf')),
            )?.contains('volume = 35') ==
            true,
        reason: 'Completed value should save.',
      );
      expect(
        File(p.join(temp.path, 'mpv.conf')).readAsStringSync(),
        '# keep\r\nvolume = 35 # keep\r\n[anime]\nvo=gpu',
      );
      final saved = AppLocalizations(
        AppLanguage.english,
      ).text('已保存，重新启动播放器后生效。');
      await pumpUntil(
        tester,
        () => find.text(saved).evaluate().isNotEmpty,
        reason:
            'The save operation should finish reloading history before cleanup.',
      );
      expect(await tester.runAsync(store.history), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('source edits return to the form and share draft shortcuts', (
    tester,
  ) async {
    const original =
        '\uFEFF# 字幕 🎬\r\n[anime]\nsub-scale=1\r\n[anime]\nsub-scale=2 # keep';
    final file = File(p.join(temp.path, 'mpv.conf'))
      ..writeAsStringSync(original);
    await open(tester, AppLanguage.english);
    await selectTab(
      tester,
      'MPV options',
      find.byKey(const ValueKey('mpv-parameter-workspace')),
    );
    final l10n = AppLocalizations(AppLanguage.english);
    await tester.tap(find.text(l10n.text('全局设置')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('[anime] · 4').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Split view'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '2'), '35');
    await tester.pumpAndSettle();
    final sourceField = find.byKey(const ValueKey('mpv-parameter-source'));
    final editor = tester.widget<TextField>(sourceField);
    final controller = editor.controller! as CodeEditingController;
    expect(controller.language, CodeLanguage.configuration);
    expect(editor.style?.fontFamily, 'JetBrains Mono');
    final formText = original
        .substring(1)
        .replaceFirst('sub-scale=2', 'sub-scale=35');
    expect(controller.text, formText);
    await tester.tap(find.byTooltip('Locate in source'));
    await tester.pumpAndSettle();
    expect(
      controller.selection.textInside(controller.text),
      'sub-scale=35 # keep',
    );
    final sourceText =
        '# 新行\n${formText.replaceFirst('sub-scale=35', 'sub-scale=42')}';
    await tester.enterText(sourceField, sourceText);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Locate in form'));
    await tester.pumpAndSettle();
    expect(file.readAsBytesSync(), utf8.encode(original));
    expect(find.widgetWithText(TextField, '42'), findsOneWidget);
    expect(find.text('[anime] · 5'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextField, '42'));
    await controlKey(tester, LogicalKeyboardKey.keyZ);
    expect(find.widgetWithText(TextField, '35'), findsOneWidget);
    await controlKey(tester, LogicalKeyboardKey.keyY);
    expect(find.widgetWithText(TextField, '42'), findsOneWidget);
    await selectTab(
      tester,
      'Shortcuts',
      find.widgetWithText(TextField, 'seek 2'),
    );
    await selectTab(
      tester,
      'MPV options',
      find.widgetWithText(TextField, '42'),
    );
    await controlKey(tester, LogicalKeyboardKey.keyS);
    await pumpUntil(
      tester,
      () => _readIfAvailable(file) == sourceText,
      reason: 'Ctrl+S should save the file without refocusing an editor.',
    );
    expect(file.readAsBytesSync(), utf8.encode('\uFEFF$sourceText'));
    expect(await tester.runAsync(store.history), hasLength(1));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'parameter workspace uses available width and stacks at high DPI',
    (tester) async {
      await open(
        tester,
        AppLanguage.english,
        size: const Size(1440, 900),
        textScale: 1.6,
        glass: true,
      );
      final work = find.byKey(const ValueKey('mpv-parameter-workspace'));
      await selectTab(tester, 'MPV options', work);
      final toolbar = find.byKey(const ValueKey('mpv-parameter-toolbar'));
      final list = find.byKey(const ValueKey('mpv-parameter-form-list'));
      final source = find.byKey(const ValueKey('mpv-parameter-source'));
      expect(tester.getRect(toolbar).left, 24);
      expect(tester.getSize(toolbar).width, 1392);
      tester.view.physicalSize = const Size(1920, 1050);
      await tester.pumpAndSettle();
      expect(tester.getSize(toolbar).width, 1872);

      await tester.tap(find.text('Split view'));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(source).left,
        greaterThan(tester.getRect(list).left),
      );
      tester.view.devicePixelRatio = 1.5;
      tester.view.physicalSize = const Size(1056, 1260);
      await tester.pumpAndSettle();
      expect(tester.getRect(source).top, greaterThan(tester.getRect(list).top));
      tester.view.physicalSize = const Size(1056, 990);
      await tester.pumpAndSettle();
      expect(source, findsNothing);
      await tester.tap(find.text('Source'));
      await tester.pumpAndSettle();
      expect(source, findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('malformed profile text stays editable and pauses form writes', (
    tester,
  ) async {
    final file = File(p.join(temp.path, 'mpv.conf'));
    final original = file.readAsStringSync();
    await open(tester, AppLanguage.english);
    await selectTab(
      tester,
      'MPV options',
      find.widgetWithText(TextField, '20'),
    );
    await tester.tap(find.text('Split view'));
    await tester.pumpAndSettle();
    final editor = find.byKey(const ValueKey('mpv-parameter-source'));
    await tester.enterText(editor, '[invalid\n$original');
    await tester.pumpAndSettle();
    expect(
      find.text('Line 1 could not be parsed. Fix it in source.'),
      findsOneWidget,
    );
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, '20')).enabled,
      isFalse,
    );
    expect(tester.widget<TextField>(editor).readOnly, isFalse);
    expect(file.readAsStringSync(), original);
    await tester.enterText(editor, original);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, '20')).enabled,
      isTrue,
    );
    expect(find.text('Unsaved changes'), findsNothing);
    expect(await tester.runAsync(store.history), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'file switches restore scope, search, scroll and source selection',
    (tester) async {
      final conf = File(p.join(temp.path, 'mpv.conf'));
      final original =
          '[anime]\n${List.generate(90, (i) => 'option_$i=value_$i').join('\n')}';
      conf.writeAsStringSync(original);
      final extra = File(p.join(temp.path, 'extra.conf'))
        ..writeAsStringSync('volume=10\n');
      installation = MpvInstallationContext(
        installation.executable,
        installation.roots,
        [
          ...installation.files,
          MpvManagedFile(extra.path, MpvDocumentKind.options, 'include'),
        ],
        installation.scripts,
        installation.shaders,
        installation.configDisabled,
        installation.diagnostics,
      );
      await open(tester, AppLanguage.english);
      await selectTab(
        tester,
        'MPV options',
        find.byKey(const ValueKey('mpv-parameter-workspace')),
      );
      final l10n = AppLocalizations(AppLanguage.english);
      await tester.tap(find.text(l10n.text('全局设置')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('[anime] · 1').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'option_');
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('mpv-parameter-form-list'));
      tester.widget<ListView>(list).controller!.jumpTo(1800);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Source'));
      await tester.pumpAndSettle();
      final source = find.byKey(const ValueKey('mpv-parameter-source'));
      const selection = TextSelection(baseOffset: 12, extentOffset: 19);
      tester.widget<TextField>(source).controller!.selection = selection;
      await tester.tap(find.byKey(ValueKey(('parameter-file', conf.path))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('extra.conf').last);
      await pumpUntil(
        tester,
        () =>
            tester.widget<TextField>(source).controller!.text == 'volume=10\n',
        reason: 'The included file should load in the same mode.',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(('parameter-file', extra.path))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('mpv.conf').last);
      await pumpUntil(
        tester,
        () => tester.widget<TextField>(source).controller!.text == original,
        reason: 'The original file should reopen.',
      );
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(source).controller!.selection, selection);
      await tester.tap(find.text('Form'));
      await tester.pumpAndSettle();
      expect(find.text('[anime] · 1'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        'option_',
      );
      expect(
        tester.widget<ListView>(list).controller!.offset,
        closeTo(1800, .1),
      );
      expect(conf.readAsStringSync(), original);
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('rejected inline input survives tab changes', (tester) async {
    final file = File(p.join(temp.path, 'input.conf'));
    await open(tester, AppLanguage.english);
    await selectTab(
      tester,
      'Shortcuts',
      find.widgetWithText(TextField, 'seek 2'),
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'seek 2'),
      'seek #bad',
    );
    await tester.pumpAndSettle();
    final error = AppLocalizations(
      AppLanguage.english,
    ).text('输入格式无效，请检查参数名、命令和换行。');
    expect(find.text(error), findsOneWidget);
    await selectTab(
      tester,
      'MPV options',
      find.widgetWithText(TextField, '20'),
    );
    await selectTab(
      tester,
      'Shortcuts',
      find.widgetWithText(TextField, 'seek #bad'),
    );
    expect(find.text(error), findsOneWidget);
    expect(file.readAsStringSync(), 'a seek 2\n');
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'seek 2'), findsOneWidget);
    expect(find.text('Unsaved changes'), findsNothing);
    expect(await tester.runAsync(store.history), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('undo in the search field does not undo a file edit', (
    tester,
  ) async {
    await open(tester, AppLanguage.english);
    final volume = find.widgetWithText(TextField, '20');
    await selectTab(tester, 'MPV options', volume);
    await tester.enterText(volume, '35');
    await tester.pumpAndSettle();
    final search = find.byType(TextField).first;
    await tester.enterText(search, 'vol');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    await controlKey(tester, LogicalKeyboardKey.keyZ);
    expect(find.widgetWithText(TextField, '35'), findsOneWidget);
    expect(find.text('Unsaved changes'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('IME composition is retained until the input is committed', (
    tester,
  ) async {
    final file = File(p.join(temp.path, 'mpv.conf'));
    await open(tester, AppLanguage.english);
    final field = find.widgetWithText(TextField, '20');
    await selectTab(tester, 'MPV options', field);
    await tester.tap(field);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '28',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save file'))
          .onPressed,
      isNull,
    );
    expect(file.readAsStringSync(), contains('volume = 20'));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '28',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pumpAndSettle();
    await controlKey(tester, LogicalKeyboardKey.keyS);
    await pumpUntil(
      tester,
      () => _readIfAvailable(file)?.contains('volume = 28') == true,
      reason: 'The committed IME text should be saved once.',
    );
    expect(await tester.runAsync(store.history), hasLength(1));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('adding a profile selects its actual new block in the draft', (
    tester,
  ) async {
    final file = File(p.join(temp.path, 'mpv.conf'));
    await open(tester, AppLanguage.english);
    await selectTab(
      tester,
      'MPV options',
      find.widgetWithText(TextField, '20'),
    );
    await tester.tap(find.text('Add profile'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(SPDialog),
        matching: find.byType(TextField),
      ),
      'anime',
    );
    await tester.tap(
      find.text(AppLocalizations(AppLanguage.english).text('确定')),
    );
    await tester.pumpAndSettle();
    await pumpUntil(
      tester,
      () => find
          .textContaining('A profile with this name exists')
          .evaluate()
          .isNotEmpty,
      reason: 'Adding a duplicate should confirm its existing declaration.',
    );
    await tester.tap(
      find.text(AppLocalizations(AppLanguage.english).text('确定')),
    );
    await tester.pumpAndSettle();
    expect(find.text('[anime] · 5'), findsOneWidget);
    expect(find.widgetWithText(TextField, '20'), findsNothing);
    expect(
      file.readAsStringSync(),
      '# keep\r\nvolume = 20 # keep\r\n[anime]\nvo=gpu',
    );
    expect(await tester.runAsync(store.history), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('a write with an archive error is not submitted again', (
    tester,
  ) async {
    final archiveFailure = _ArchiveFailureStore(store.historyDirectory);
    store = archiveFailure;
    final file = File(p.join(temp.path, 'mpv.conf'));
    await open(tester, AppLanguage.english);
    final field = find.widgetWithText(TextField, '20');
    await selectTab(tester, 'MPV options', field);
    await tester.enterText(field, '35');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save file'));
    final notice = AppLocalizations(
      AppLanguage.english,
    ).text('文件已写入，但历史归档失败；请检查同目录的恢复文件。');
    await pumpUntil(
      tester,
      () => find.text(notice).evaluate().isNotEmpty,
      reason:
          'Published bytes and failed archival should be reported separately.',
    );
    expect(file.readAsStringSync(), contains('volume = 35'));
    expect(find.text('Unsaved changes'), findsNothing);
    await controlKey(tester, LogicalKeyboardKey.keyS);
    expect(archiveFailure.writes, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'a newly created external file keeps its contents and the draft',
    (tester) async {
      final file = File(p.join(temp.path, 'mpv.conf'))..deleteSync();
      await open(tester, AppLanguage.english);
      await selectTab(
        tester,
        'MPV options',
        find.byKey(const ValueKey('mpv-parameter-workspace')),
      );
      await tester.tap(find.text('Source'));
      final sourceField = find.byKey(const ValueKey('mpv-parameter-source'));
      await pumpUntil(
        tester,
        () => sourceField.evaluate().isNotEmpty,
        reason: 'The missing file should open as an empty source draft.',
      );
      await tester.enterText(sourceField, 'volume=35\n');
      await tester.tap(find.text('Form'));
      await tester.pumpAndSettle();
      expect(file.existsSync(), isFalse);
      file.writeAsStringSync('volume=77\n');
      await tester.tap(find.text('Save file'));
      await pumpUntil(
        tester,
        () => find.text('View disk differences').evaluate().isNotEmpty,
        reason: 'The new destination conflict should be shown.',
      );
      expect(file.readAsStringSync(), 'volume=77\n');
      expect(find.widgetWithText(TextField, '35'), findsOneWidget);
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.tap(find.text('View disk differences'));
      await pumpUntil(
        tester,
        () => find.text('Disk contents and draft').evaluate().isNotEmpty,
        reason: 'The disk difference should open.',
      );
      final diff = tester.widget<CodeText>(find.byType(CodeText));
      expect(diff.language, CodeLanguage.configuration);
      expect(diff.text, contains('- volume=77\n+ volume=35'));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('save and leave keeps the remaining draft after a conflict', (
    tester,
  ) async {
    final conf = File(p.join(temp.path, 'mpv.conf'));
    final input = File(p.join(temp.path, 'input.conf'));
    final back = AppLocalizations(AppLanguage.english).text('返回');
    await open(tester, AppLanguage.english, fromRoute: true);
    await selectTab(
      tester,
      'MPV options',
      find.widgetWithText(TextField, '20'),
    );
    await tester.enterText(find.widgetWithText(TextField, '20'), '35');
    await tester.pumpAndSettle();
    await selectTab(
      tester,
      'Shortcuts',
      find.widgetWithText(TextField, 'seek 2'),
    );
    await tester.enterText(find.widgetWithText(TextField, 'seek 2'), 'seek 13');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(back));
    await tester.pumpAndSettle();
    expect(find.text('Unsaved files'), findsOneWidget);
    expect(
      find.text('${conf.path}\n${input.path}', findRichText: true),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'seek 13'), findsOneWidget);
    expect(input.readAsStringSync(), 'a seek 2\n');
    expect(conf.readAsStringSync(), contains('volume = 20'));

    input.writeAsStringSync('a seek 77\n');
    await tester.tap(find.byTooltip(back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save and leave'));
    await pumpUntil(
      tester,
      () => find.text('File save results').evaluate().isNotEmpty,
      reason: 'The second file must remain in the manager after the conflict.',
    );
    final resultText = tester
        .widget<SelectableText>(
          find.descendant(
            of: find.byType(SPDialog),
            matching: find.byType(SelectableText),
          ),
        )
        .data;
    expect(resultText, contains('Written files\n${conf.path}'));
    expect(resultText, contains('Unsaved files\n${input.path}'));
    expect(conf.readAsStringSync(), contains('volume = 35'));
    expect(input.readAsStringSync(), 'a seek 77\n');
    expect(await tester.runAsync(store.history), hasLength(1));
    await tester.tap(
      find.text(AppLocalizations(AppLanguage.english).text('关闭')),
    );
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'seek 13'), findsOneWidget);
    await tester.tap(find.byTooltip(back));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<SelectableText>(
            find.descendant(
              of: find.byType(SPDialog),
              matching: find.byType(SelectableText),
            ),
          )
          .data,
      input.path,
    );
    await tester.tap(find.text('Discard and leave'));
    await tester.pumpAndSettle();
    expect(find.byType(MpvManagerPage), findsNothing);
    expect(find.text('Open manager'), findsOneWidget);
  });

  testWidgets(
    'manager uses shared transitions and retains a draft across tabs',
    (tester) async {
      final recording = _RecordingStore(p.join(temp.path, 'history'));
      store = recording;
      await open(tester, AppLanguage.english);
      final switcherFinder = find.byWidgetPredicate(
        (widget) => widget is StreamPathSectionSwitcher,
      );
      final switcher = tester.widget<StreamPathSectionSwitcher<dynamic>>(
        switcherFinder,
      );
      await tester.tap(find.text('MPV options'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(recording.paths, isEmpty);
      final slide = find.byWidgetPredicate(
        (widget) =>
            widget is Transform &&
            widget.key is ValueKey &&
            (widget.key as ValueKey).value ==
                ('section-slide', switcher.order[1]),
      );
      final incoming = tester.widget<Transform>(slide);
      expect(incoming.transform.storage[12], inExclusiveRange(0, 30));
      expect(find.text('Add entry'), findsNothing);
      await tester.tap(find.text('Shortcuts'));
      await tester.pump();
      await tester.tap(find.text('Changes'));
      await tester.pumpAndSettle();
      expect(find.text('No changes yet.'), findsOneWidget);
      expect(recording.paths, isEmpty);
      await tester.tap(find.text('MPV options'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester.widget<Transform>(slide).transform.storage[12],
        inExclusiveRange(-30, 0),
      );
      await tester.pumpAndSettle();
      await pumpUntil(
        tester,
        () => find.widgetWithText(TextField, '20').evaluate().isNotEmpty,
        reason: 'The settled options tab should open its file.',
      );
      expect(recording.paths, [p.join(temp.path, 'mpv.conf')]);
      await tester.enterText(find.widgetWithText(TextField, '20'), '36');
      await tester.tap(find.text('Shortcuts'));
      await pumpUntil(
        tester,
        () =>
            find.widgetWithText(TextField, 'seek 2').evaluate().isNotEmpty &&
            tester
                    .widget<OutlinedButton>(
                      find.widgetWithText(OutlinedButton, 'Reload'),
                    )
                    .onPressed !=
                null,
        reason: 'The incoming file should load without writing the draft.',
      );
      expect(
        File(p.join(temp.path, 'mpv.conf')).readAsStringSync(),
        '# keep\r\nvolume = 20 # keep\r\n[anime]\nvo=gpu',
      );
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.tap(find.text('MPV options'));
      await pumpUntil(
        tester,
        () => find.widgetWithText(TextField, '36').evaluate().isNotEmpty,
        reason: 'The edited value should be restored from the draft.',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('manager respects reduced motion when activating a tab', (
    tester,
  ) async {
    await open(tester, AppLanguage.english, disableAnimations: true);
    await tester.tap(find.text('Shortcuts'));
    await tester.pumpAndSettle();
    await pumpUntil(
      tester,
      () => find.widgetWithText(TextField, 'seek 2').evaluate().isNotEmpty,
      reason: 'Reduced motion should still activate the target file.',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'shortcut recording preserves function and numeric keypad key names',
    (tester) async {
      await open(tester, AppLanguage.english);
      await tester.ensureVisible(find.text('Shortcuts'));
      await tester.tap(find.text('Shortcuts'));
      await pumpUntil(
        tester,
        () => find.text('Change key').evaluate().isNotEmpty,
        reason: 'Input editor should load.',
      );
      await tester.tap(find.text('Change key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Record shortcut'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.f1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Shift+F1'), findsOneWidget);
      await tester.tap(find.text('Record shortcut'));
      await tester.sendKeyEvent(LogicalKeyboardKey.numpad6);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'KP6'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        File(p.join(temp.path, 'input.conf')).readAsStringSync(),
        'a seek 2\n',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  for (final language in AppLanguage.values) {
    testWidgets(
      'compact input rows edit and filter menu paths ${language.name}',
      (tester) async {
        const original =
            'a seek 2 #menu: 着色器 > Anime4K > 关闭\r\n# script-message-to uosc playlist #menu: 打开 > 播放列表\r\nb cycle mute\r\n';
        final file = File(p.join(temp.path, 'input.conf'))
          ..writeAsStringSync(original);
        await open(tester, language);
        final l10n = AppLocalizations(language);
        await tester.tap(find.text(l10n.text('快捷键')));
        await tester.pump();
        await pumpUntil(
          tester,
          () => find
              .widgetWithText(TextField, '着色器 > Anime4K > 关闭')
              .evaluate()
              .isNotEmpty,
          reason: 'Menu metadata should load.',
        );
        await tester.pumpAndSettle();
        final command = find.widgetWithText(TextField, 'seek 2');
        final menu = find.widgetWithText(TextField, '着色器 > Anime4K > 关闭');
        expect(
          tester.getCenter(command).dy,
          closeTo(tester.getCenter(menu).dy, .1),
        );
        final card = find
            .ancestor(of: command, matching: find.byType(Card))
            .first;
        expect(tester.getSize(card).height, lessThan(100));
        if (language == AppLanguage.english) {
          await tester.runAsync(() async {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(const Key('preview')),
            );
            final image = await boundary.toImage();
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            final preview = File(
              'build/mpv-manager-extension/compact-input-en.png',
            );
            await preview.parent.create(recursive: true);
            await preview.writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
        await tester.enterText(menu, '视频 > 缩放');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(file.readAsStringSync(), original);
        await tester.tap(find.text(l10n.text('保存文件')));
        await pumpUntil(
          tester,
          () => _readIfAvailable(file)?.contains('视频 > 缩放') == true,
          reason: 'Only the menu span should save.',
        );
        expect(
          file.readAsStringSync(),
          original.replaceFirst('着色器 > Anime4K > 关闭', '视频 > 缩放'),
        );
        await pumpUntil(
          tester,
          () =>
              tester
                  .widget<OutlinedButton>(
                    find.widgetWithText(OutlinedButton, l10n.text('重新加载')),
                  )
                  .onPressed !=
              null,
          reason: 'Menu save should finish before filtering.',
        );
        await tester.tap(find.text(l10n.text('全部命令')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(l10n.text('视频')).last);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(TextField, 'seek 2'), findsOneWidget);
        expect(find.widgetWithText(TextField, 'cycle mute'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  }

  for (final tab in ['MPV options', 'Shortcuts', 'Local scripts']) {
    testWidgets('newly visible $tab text is readable on the first scroll frame', (
      tester,
    ) async {
      final fileName = switch (tab) {
        'MPV options' => 'mpv.conf',
        'Shortcuts' => 'input.conf',
        _ => 'test.conf',
      };
      final content = List.generate(
        100,
        (index) => tab == 'Shortcuts'
            ? 'F${index + 1} show-text value_$index'
            : 'option_$index=value_$index',
      ).join('\n');
      File(p.join(temp.path, fileName)).writeAsStringSync(content);
      await open(tester, AppLanguage.english);
      await tester.tap(find.text(tab));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.text('Add entry').evaluate().isNotEmpty,
        reason: 'The long configuration should load.',
      );
      final scrollList = tab == 'Local scripts'
          ? find
                .descendant(
                  of: find.byKey(const Key('mpv-script-config-scroll')),
                  matching: find.byType(ListView),
                )
                .first
          : find.byType(ListView).first;
      final page = tester.widget<ListView>(scrollList).controller!;
      final viewport = tester.getRect(scrollList);
      var inspected = 0;
      for (final offset in [1600.0, 3200.0, 4800.0, 2400.0, 800.0]) {
        page.jumpTo(offset);
        await tester.pump();
        for (final state in tester.stateList<EditableTextState>(
          find.byType(EditableText),
        )) {
          final render = state.renderEditable;
          final text = render.text!.toPlainText();
          if (!text.contains(RegExp(r'(option_|value_|^F\d)'))) continue;
          final rect = render.localToGlobal(Offset.zero) & render.size;
          if (!rect.overlaps(viewport)) continue;
          inspected++;
          expect(
            render.offset.pixels,
            closeTo(0, .01),
            reason:
                '$tab $text must be visible immediately at page offset $offset.',
          );
        }
        expect(tester.takeException(), isNull);
      }
      expect(inspected, greaterThan(15));
      expect(File(p.join(temp.path, fileName)).readAsStringSync(), content);
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('adding a shader keeps the original profile and comments', (
    tester,
  ) async {
    await open(tester, AppLanguage.english);
    await tester.ensureVisible(find.text('Shaders'));
    await tester.tap(find.text('Shaders'));
    await pumpUntil(
      tester,
      () => find.text('Add to selected scope').evaluate().isNotEmpty,
      reason: 'Shader editor should load.',
    );
    await tester.ensureVisible(find.text('Add to selected scope'));
    await tester.tap(find.text('Add to selected scope'));
    await tester.pumpAndSettle();
    expect(
      File(p.join(temp.path, 'mpv.conf')).readAsStringSync(),
      isNot(contains('glsl-shader')),
    );
    await tester.ensureVisible(find.text('Save file'));
    await tester.tap(find.text('Save file'));
    final saved = AppLocalizations(AppLanguage.english).text('已保存，重新启动播放器后生效。');
    await pumpUntil(
      tester,
      () => find.text(saved).evaluate().isNotEmpty,
      reason: 'Shader save and history reload should complete.',
    );
    expect(
      File(p.join(temp.path, 'mpv.conf')).readAsStringSync(),
      '# keep\r\nvolume = 20 # keep\r\nglsl-shader=${p.join(temp.path, 'test.glsl')}\r\n[anime]\nvo=gpu',
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'shortcut tree and source share one draft and undo menu ordering and batch removal',
    (tester) async {
      const one = 'a {tools} show-text "中#文" #! Tools > First #@state=auto';
      const two = 'b future-command #menu: Tools > Second # tail';
      const original = '\uFEFF$one\r\n$two\n#  #menu: Tools > ---\n';
      final file = File(p.join(temp.path, 'input.conf'))
        ..writeAsStringSync(original);
      await open(tester, AppLanguage.english, size: const Size(1440, 1000));
      await selectTab(tester, 'Shortcuts', find.text('Menu tree'));
      await tester.tap(find.text('Menu tree'));
      await tester.pumpAndSettle();
      expect(find.text('Tools'), findsWidgets);
      expect(find.text('Menu separator'), findsOneWidget);
      final tree = find.byKey(const ValueKey('mpv-menu-tree'));
      tester.widget<ReorderableListView>(tree).onReorderItem!(2, 1);
      await pumpUntil(
        tester,
        () => find.text('Apply menu order').evaluate().isNotEmpty,
        reason: 'Reordering needs a source diff preview.',
      );
      expect(
        tester.widget<CodeText>(find.byType(CodeText)).language,
        CodeLanguage.inputBindings,
      );
      await tester.tap(find.text('Apply menu order'));
      await tester.pumpAndSettle();
      expect(file.readAsBytesSync(), utf8.encode(original));
      await tester.ensureVisible(find.text('Source'));
      await tester.tap(find.text('Source'));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('mpv-input-source'));
      final controller =
          tester.widget<TextField>(field).controller! as CodeEditingController;
      expect(controller.language, CodeLanguage.inputBindings);
      expect(controller.text, '$two\r\n$one\n#  #menu: Tools > ---\n');
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(controller.text, original.substring(1));
      await tester.enterText(
        field,
        controller.text.replaceFirst('Second', 'Renamed'),
      );
      await tester.pumpAndSettle();
      controller.selection = TextSelection.collapsed(
        offset: controller.text.indexOf('future-command'),
      );
      await tester.tap(find.text('Locate menu item'));
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
      await tester.ensureVisible(find.byType(TextField).first);
      await tester.enterText(find.byType(TextField).first, '');
      await tester.pumpAndSettle();
      final firstLeaf = find.descendant(
        of: find.byKey(const ValueKey(('menu', 1))),
        matching: find.byType(Checkbox),
      );
      await tester.ensureVisible(firstLeaf);
      await tester.tap(firstLeaf);
      await tester.pumpAndSettle();
      final leaf = find.byKey(const ValueKey(('menu', 2)));
      final select = find.descendant(of: leaf, matching: find.byType(Checkbox));
      await tester.ensureVisible(select);
      await tester.tap(select);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Delete selected lines'));
      await tester.tap(find.text('Delete selected lines'));
      final confirm = find.widgetWithText(
        FilledButton,
        'Delete selected lines',
      );
      await pumpUntil(
        tester,
        () => confirm.evaluate().isNotEmpty,
        reason: 'Batch removal needs confirmation.',
      );
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsNothing);
      expect(find.text('First'), findsNothing);
      await tester.ensureVisible(find.text('Undo'));
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
      expect(find.text('First'), findsOneWidget);
      expect(file.readAsBytesSync(), utf8.encode(original));
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'new shortcut records without saving and previews a command before checking conflicts',
    (tester) async {
      const original =
          'Shift+F1 seek 1 #menu: Navigation > A #@state=auto\r\n'
          'Shift+F1 {other} seek 2\n#Shift+F1 seek 3\n';
      final file = File(p.join(temp.path, 'input.conf'))
        ..writeAsStringSync(original);
      const localizations = AppLocalizations(AppLanguage.english);
      final ok = localizations.text('确定');
      final record = localizations.text('录入快捷键');
      await open(tester, AppLanguage.english, probeFactory: _CatalogProbe.new);
      await selectTab(
        tester,
        'Shortcuts',
        find.widgetWithText(TextField, 'seek 1'),
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'seek 1'),
        'seek 11',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add entry'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(record));
      await tester.pumpAndSettle();
      await controlKey(tester, LogicalKeyboardKey.keyS);
      await tester.tap(find.text(ok).last);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Ctrl+s'), findsOneWidget);
      expect(file.readAsStringSync(), original);
      await tester.tap(find.text(record));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      await tester.tap(find.text(ok).last);
      await tester.pumpAndSettle();
      final filter = find.byKey(const ValueKey('mpv-shortcut-filter'));
      await tester.ensureVisible(filter);
      await tester.enterText(filter, 'seek');
      await tester.pumpAndSettle();
      final presets = find.byKey(const ValueKey('mpv-shortcut-presets'));
      await tester.ensureVisible(presets);
      await tester.tap(presets);
      await tester.pumpAndSettle();
      await tester.tap(
        find.text('Seek forward relative to the current position').last,
      );
      await tester.pumpAndSettle();
      final command = find.byKey(const ValueKey('mpv-shortcut-command'));
      expect(
        tester.widget<TextField>(command).controller!.text,
        'seek 10 relative',
      );
      await tester.tap(find.text(ok));
      await tester.pumpAndSettle();
      expect(
        find.text('This key is already bound in this section'),
        findsOneWidget,
      );
      expect(find.text('Shift+F1 seek 11'), findsOneWidget);
      expect(find.text('Shift+F1 seek 2'), findsNothing);
      expect(find.text('Shift+F1 seek 3'), findsNothing);
      await tester.tap(find.text('Keep both bindings'));
      await tester.pumpAndSettle();
      final added = find.widgetWithText(TextField, 'seek 10 relative');
      expect(added, findsOneWidget);
      await tester.ensureVisible(added);
      final row = find.ancestor(of: added, matching: find.byType(Card)).first;
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('Shortcut actions')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit command'));
      await tester.pumpAndSettle();
      expect(
        find.text('Seek forward relative to the current position'),
        findsOneWidget,
      );
      expect(find.widgetWithText(TextField, '10'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(file.readAsStringSync(), original);
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('shader reordering is reversible within the file draft', (
    tester,
  ) async {
    final file = File(p.join(temp.path, 'mpv.conf'))
      ..writeAsStringSync(
        '# keep\r\nglsl-shaders=first.glsl;second.glsl # chain\r\n',
      );
    await open(tester, AppLanguage.english);
    final list = find.byType(ReorderableListView);
    await selectTab(tester, 'Shaders', list);
    Finder shader(String name) =>
        find.descendant(of: list, matching: find.text(name));
    final first = shader('first.glsl');
    final second = shader('second.glsl');
    await tester.ensureVisible(second);
    await tester.pumpAndSettle();
    bool inOriginalOrder() =>
        tester.getCenter(first).dy < tester.getCenter(second).dy;
    expect(inOriginalOrder(), isTrue);
    tester.widget<ReorderableListView>(list).onReorderItem!(0, 1);
    await tester.pumpAndSettle();
    expect(inOriginalOrder(), isFalse);
    expect(
      file.readAsStringSync(),
      '# keep\r\nglsl-shaders=first.glsl;second.glsl # chain\r\n',
    );
    expect(await tester.runAsync(store.history), isEmpty);
    await tester.ensureVisible(find.text('Undo'));
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(inOriginalOrder(), isTrue);
    expect(find.text('Unsaved changes'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('the second of thirty scripts opens its own configuration', (
    tester,
  ) async {
    final files = [...installation.files];
    final scripts = <MpvLocalScript>[];
    for (var index = 0; index < 30; index++) {
      final source = File(p.join(temp.path, 'script_$index.lua'))
        ..writeAsStringSync('return $index');
      final settings = File(p.join(temp.path, 'script_$index.conf'))
        ..writeAsStringSync('value=setting_$index\n');
      scripts.add(
        MpvLocalScript(source.path, source.path, true, false, settings.path),
      );
      files.add(
        MpvManagedFile(
          settings.path,
          MpvDocumentKind.scriptOptions,
          'script-opts',
        ),
      );
    }
    installation = MpvInstallationContext(
      installation.executable,
      installation.roots,
      files,
      scripts,
      installation.shaders,
      false,
      [],
    );
    await open(tester, AppLanguage.english);
    final second = find.byKey(ValueKey(scripts[1].path));
    await selectTab(tester, 'Local scripts', second);
    await tester.ensureVisible(second);
    await tester.tap(second);
    final field = find.widgetWithText(TextField, 'setting_1');
    await pumpUntil(
      tester,
      () => field.evaluate().isNotEmpty,
      reason: 'The second script has its own configuration.',
    );
    await tester.ensureVisible(field);
    await tester.enterText(field, 'draft_second');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    final first = find.byKey(ValueKey(scripts.first.path));
    tester.widget<ListView>(find.byType(ListView).first).controller!.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.ensureVisible(first);
    await tester.tap(first);
    await pumpUntil(
      tester,
      () => find.widgetWithText(TextField, 'setting_0').evaluate().isNotEmpty,
      reason: 'Selection loads the first file.',
    );
    expect(find.widgetWithText(TextField, 'draft_second'), findsNothing);
    await tester.ensureVisible(second);
    await tester.tap(second);
    await pumpUntil(
      tester,
      () =>
          find.widgetWithText(TextField, 'draft_second').evaluate().isNotEmpty,
      reason: 'The unsaved second-script draft survives switching.',
    );
    expect(
      File(scripts[1].configPath!).readAsStringSync(),
      'value=setting_1\n',
    );
    expect(
      File(scripts.first.configPath!).readAsStringSync(),
      'value=setting_0\n',
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'resource source dialogs use the file grammar in editing and diff',
    (tester) async {
      await open(tester, AppLanguage.english, size: const Size(1440, 1050));
      for (final (tab, file, language, source) in [
        ('Local scripts', 'test.lua', CodeLanguage.lua, 'return 2'),
        (
          'Shaders',
          'test.glsl',
          CodeLanguage.glsl,
          '//!HOOK OUTPUT\nvec4 hook(){return vec4(1);}',
        ),
      ]) {
        final resource = find.widgetWithText(Card, file);
        await selectTab(tester, tab, resource);
        final sourceButton = find.descendant(
          of: resource,
          matching: find.text('Source'),
        );
        await tester.ensureVisible(sourceButton);
        await tester.tap(sourceButton);
        final editor = find.descendant(
          of: find.byType(SPDialog),
          matching: find.byType(TextField),
        );
        await pumpUntil(
          tester,
          () => editor.evaluate().isNotEmpty,
          reason: 'The resource source should open.',
        );
        await tester.pumpAndSettle();
        final field = tester.widget<TextField>(editor);
        expect(field.style?.fontFamily, 'JetBrains Mono');
        expect((field.controller! as CodeEditingController).language, language);
        await tester.tap(find.text('View diff').last);
        final empty = find.text('No content changes');
        await pumpUntil(
          tester,
          () => empty.evaluate().isNotEmpty,
          reason: 'The unchanged file should display the empty diff message.',
        );
        expect(
          find.ancestor(of: empty, matching: find.byType(SelectableText)),
          findsOneWidget,
        );
        await tester.tap(find.text('Continue editing'));
        await tester.pumpAndSettle();
        await tester.enterText(editor, source);
        await tester.pumpAndSettle();
        await tester.tap(find.text('View diff').last);
        final preview = find.byType(CodeText);
        await pumpUntil(
          tester,
          () => preview.evaluate().isNotEmpty,
          reason: 'The edited source diff should open.',
        );
        expect(tester.widget<CodeText>(preview).language, language);
        expect(
          tester.widget<CodeText>(preview).text,
          contains('+ ${source.split('\n').first}'),
        );
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
      }
      expect(await tester.runAsync(store.history), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('large shader source opens and saves the full document', (
    tester,
  ) async {
    final shader = File(installation.shaders.single);
    const coeff =
        'vec4 c = vec4(0.00219611, 0.24970523, -0.54636919, 1.85795558); // filter coefficient\r\n';
    final source = '//!HOOK MAIN\r\n${coeff * 3000}';
    shader.writeAsStringSync(source);
    await open(tester, AppLanguage.english, size: const Size(1440, 1050));
    final card = find.widgetWithText(Card, 'test.glsl');
    await selectTab(tester, 'Shaders', card);
    final sourceButton = find.descendant(
      of: card,
      matching: find.text('Source'),
    );
    await tester.ensureVisible(sourceButton);
    await tester.tap(sourceButton);
    final view = find.byType(DeferredCodeView);
    await pumpUntil(
      tester,
      () => view.evaluate().isNotEmpty,
      reason: 'The large shader should open through the normal source action.',
    );
    final blocks = find.descendant(
      of: view,
      matching: find.byType(SelectableText),
    );
    final firstBlock = tester.widget<SelectableText>(blocks.first).textSpan!;
    expect(firstBlock.toPlainText(), startsWith('//!HOOK MAIN'));
    expect(firstBlock.children!.every((span) => span.style == null), isTrue);
    await pumpUntil(
      tester,
      () => tester
          .widget<SelectableText>(blocks.first)
          .textSpan!
          .children!
          .cast<TextSpan>()
          .any(
            (span) => span.text == '//!HOOK MAIN' && span.style?.color != null,
          ),
      reason: 'Opening the large shader should keep the syntax colors.',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.text('Copy full text'));
    await tester.pumpAndSettle();
    expect(copied, source);
    await tester.tap(find.text('Edit source'));
    await tester.pumpAndSettle();
    final editor = find.descendant(
      of: find.byType(SPDialog),
      matching: find.byType(EditableText),
    );
    await pumpUntil(
      tester,
      () => editor.evaluate().isNotEmpty,
      reason: 'The full-document editor should open from the preview.',
    );
    await tester.pumpAndSettle();
    final field = tester.widget<EditableText>(editor);
    final span = field.controller.buildTextSpan(
      context: tester.element(editor),
      style: field.style,
      withComposing: false,
    );
    expect(span.text, source);
    expect(span.children, isNull);
    expect(field.style.fontFamily, 'JetBrains Mono');

    final edited = '$source// 片尾 🎬\r\n';
    await tester.enterText(editor, edited);
    await tester.pumpAndSettle();
    expect(shader.readAsStringSync(), source);
    await tester.tap(find.text('Save file').last);
    await pumpUntil(
      tester,
      () => find.byType(SPDialog).evaluate().isEmpty,
      reason: 'Explicit save should complete and close the editor.',
    );
    expect(shader.readAsBytesSync(), utf8.encode(edited));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets('script details can locate an explicit load without a rename', (
    tester,
  ) async {
    final file = installation.files.first;
    final script = installation.scripts.single;
    File(
      file.path,
    ).writeAsStringSync('[anime]\r\nscript=${script.path}\nvolume=10\n');
    installation = MpvInstallationContext(
      installation.executable,
      installation.roots,
      installation.files,
      [
        MpvLocalScript(
          script.path,
          script.source,
          true,
          true,
          script.configPath,
          loads: [
            (file: file.path, line: 2, key: 'script', value: script.path),
          ],
        ),
      ],
      installation.shaders,
      false,
      [],
    );
    await open(tester, AppLanguage.english);
    final load = find.text('mpv.conf · Line 2');
    await selectTab(tester, 'Local scripts', load);
    expect(find.text('Disable script'), findsNothing);
    await tester.tap(load);
    await pumpUntil(
      tester,
      () => find.widgetWithText(TextField, script.path).evaluate().isNotEmpty,
      reason: 'The explicitly loaded declaration is selected in its Profile.',
    );
    expect(File(script.path).existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'inserting and removing a shader preserves the selected chain bytes',
    (tester) async {
      final file = File(installation.files.first.path);
      final selected = 'A.glsl${Platform.isWindows ? ';' : ':'}C.glsl';
      final original =
          'glsl-shader=global.glsl # keep\r\n[anime]\n'
          'glsl-shaders=$selected # target\r\n[anime]\n'
          'glsl-shaders=other.glsl # duplicate profile';
      file.writeAsStringSync(original);
      final shader = File(p.join(temp.path, 'B;#测试.glsl'))
        ..writeAsStringSync('//!HOOK MAIN');
      installation = MpvInstallationContext(
        installation.executable,
        installation.roots,
        installation.files,
        installation.scripts,
        [shader.path],
        false,
        [],
      );
      await open(tester, AppLanguage.english);
      await selectTab(tester, 'Shaders', find.text('Global settings'));
      final scope = find.text('Global settings').first;
      await tester.ensureVisible(scope);
      await tester.tap(scope);
      await tester.pumpAndSettle();
      final firstAnime = find.text('[anime] · 2').last;
      await tester.tap(firstAnime);
      await tester.pumpAndSettle();
      final add = find.text('Insert local shader');
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      final dialog = find.byType(SPDialog);
      final assetField = find.descendant(
        of: dialog,
        matching: find.byType(SPDropdownButtonFormField<String>),
      );
      await tester.tap(assetField);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip(shader.path).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('End of chain'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Before item 2 · C.glsl').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Insert'));
      await tester.pumpAndSettle();
      final token = escapeMpvPathToken(shader.path);
      final shaderRow = find.widgetWithText(ListTile, token);
      expect(shaderRow, findsOneWidget);
      final chain = find.byType(ReorderableListView);
      final found = find.descendant(of: chain, matching: find.byType(ListTile));
      expect(
        tester
            .widgetList<ListTile>(found)
            .map((tile) => (tile.title as Text).data),
        ['A.glsl', token, 'C.glsl'],
      );
      expect(file.readAsStringSync(), original);
      final remove = find.descendant(
        of: shaderRow,
        matching: find.text('Remove reference'),
      );
      await tester.ensureVisible(remove);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.text('Unsaved changes'), findsNothing);
      expect(file.readAsStringSync(), original);
      expect(shader.existsSync(), isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}

class _RecordingStore extends MpvFileStore {
  _RecordingStore(super.historyDirectory);
  final paths = <String>[];
  @override
  Future<MpvDocumentSnapshot> load(String path, MpvDocumentKind kind) {
    paths.add(path);
    return super.load(path, kind);
  }
}

class _CatalogProbe extends MpvCapabilityProbe {
  _CatalogProbe({this.fail = false});
  final bool fail;
  final lookups = <Set<String>>[];

  @override
  Future<MpvCapabilities> read(
    String executable,
    Set<String> requested, {
    bool includeCatalog = true,
  }) async {
    if (fail) throw const MpvManagerException('probe');
    if (!includeCatalog) {
      lookups.add(requested);
      return const MpvCapabilities('mpv custom-build', [], {}, [], []);
    }
    return MpvCapabilities(
      'mpv custom-build',
      ['hwdec', 'volume', for (var i = 1; i <= 128; i++) 'option_$i'],
      const {
        'hwdec': MpvOptionInfo('hwdec', 'Choices', 'no', null, null, [
          'no',
          'auto',
        ]),
      },
      const ['seek', 'cycle', 'screenshot', 'playlist-next'],
      const [],
    );
  }
}

class _ArchiveFailureStore extends MpvFileStore {
  _ArchiveFailureStore(super.historyDirectory);
  int writes = 0;

  @override
  Future<MpvDocumentSnapshot> commit(
    MpvDocumentSnapshot document,
    List<MpvTextEdit> edits,
  ) async {
    writes++;
    await super.commit(document, edits);
    throw const MpvManagerException('archiveFailed');
  }
}
