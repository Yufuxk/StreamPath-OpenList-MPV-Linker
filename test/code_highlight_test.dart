import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/widgets/code_highlight/code_highlight.dart';
import 'package:streampath/presentation/widgets/code_highlight/code_syntax.dart';

void main() {
  test('selects the grammar for Windows and Unix resource paths', () {
    expect(
      CodeLanguage.fromPath(r'C:\mpv\INPUT.CONF'),
      CodeLanguage.inputBindings,
    );
    expect(CodeLanguage.fromPath('/mpv/mpv.conf'), CodeLanguage.configuration);
    expect(
      CodeLanguage.fromPath(r'C:\mpv\scripts\test.LUA.disable'),
      CodeLanguage.lua,
    );
    expect(
      CodeLanguage.fromPath('/mpv/scripts/test.js'),
      CodeLanguage.javascript,
    );
    expect(CodeLanguage.fromPath('/mpv/shaders/test.glsl'), CodeLanguage.glsl);
    expect(CodeLanguage.fromPath('/mpv/script.custom'), CodeLanguage.plainText);
  });

  List<(String, CodeToken)> tokens(String source, CodeLanguage language) {
    final ranges = tokenizeCode(source, language);
    expect(
      ranges.map((range) => source.substring(range.start, range.end)).join(),
      source,
    );
    return [
      for (final range in ranges)
        if (range.token != null)
          (source.substring(range.start, range.end), range.token!),
    ];
  }

  test('recognizes config sections, flags, counted values and comments', () {
    const config =
        '[anime]\r\n--fullscreen\rvolume=-20.5 # 音量\n'
        'input-conf=%8%字😀# # note\nkeep-open=yes\nvo="gpu#test"';
    expect(
      tokens(config, CodeLanguage.configuration),
      containsAllInOrder([
        ('[anime]', CodeToken.directive),
        ('--fullscreen', CodeToken.name),
        ('volume', CodeToken.name),
        ('-20.5', CodeToken.number),
        ('# 音量', CodeToken.comment),
        ('%8%字😀#', CodeToken.countedString),
        ('# note', CodeToken.comment),
        ('yes', CodeToken.keyword),
        ('"gpu#test"', CodeToken.string),
      ]),
    );
    expect(
      tokens(
        '# settings\ncolor=#ffffff\nenabled=yes',
        CodeLanguage.scriptOptions,
      ),
      [
        ('# settings', CodeToken.comment),
        ('color', CodeToken.name),
        ('enabled', CodeToken.name),
        ('yes', CodeToken.keyword),
      ],
    );
  });

  test('recognizes input key bindings, sections and menu declarations', () {
    const bindings =
        'Ctrl+a {tools} show-text "字#幕" # tail\r\n#  #menu: Tools > ---\n';
    expect(tokens(bindings, CodeLanguage.inputBindings), [
      ('Ctrl+a', CodeToken.name),
      ('{tools}', CodeToken.directive),
      ('"字#幕"', CodeToken.string),
      ('# tail', CodeToken.comment),
      ('#menu: Tools > ---', CodeToken.directive),
    ]);
  });

  test('distinguishes multi-line script comments and strings from code', () {
    const lua = '--[=[\nlocal 99\n]=]\nlocal x = [==[--\nend]==]\nreturn x';
    expect(tokens(lua, CodeLanguage.lua), [
      ('--[=[\nlocal 99\n]=]', CodeToken.comment),
      ('local', CodeToken.keyword),
      ('[==[--\nend]==]', CodeToken.string),
      ('return', CodeToken.keyword),
    ]);
    expect(
      tokens(
        '/* note\nvar x */\nvar x = `//`; // comment',
        CodeLanguage.javascript,
      ),
      [
        ('/* note\nvar x */', CodeToken.comment),
        ('var', CodeToken.keyword),
        ('`//`', CodeToken.string),
        ('// comment', CodeToken.comment),
      ],
    );
    expect(
      tokens(
        '//!HOOK MAIN\nvec4 hook() { return vec4(1.0); }',
        CodeLanguage.glsl,
      ),
      [
        ('//!HOOK MAIN', CodeToken.directive),
        ('vec4', CodeToken.keyword),
        ('hook', CodeToken.name),
        ('return', CodeToken.keyword),
        ('vec4', CodeToken.keyword),
        ('1.0', CodeToken.number),
      ],
    );
    expect(tokens('local 35 # comment', CodeLanguage.plainText), isEmpty);
  });

  testWidgets('preserves editable source, changed lines and IME composition', (
    tester,
  ) async {
    const source = '# 中文😀\r\nvolume=25\rkeep-open=yes';
    final controller = CodeEditingController(
      language: CodeLanguage.configuration,
      text: source,
    )..markedLines = {2};
    addTearDown(controller.dispose);
    final field = find.byType(EditableText);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark().copyWith(
          textTheme: ThemeData.dark().textTheme.apply(
            fontFamily: 'Alternate UI',
          ),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextField(
              controller: controller,
              style: codeTextStyle(context),
              maxLines: null,
            ),
          ),
        ),
      ),
    );
    final context = tester.element(field);
    final style = tester.widget<EditableText>(field).style;
    expect(style.fontFamily, 'JetBrains Mono');
    expect(style.fontFamilyFallback, ['Sarasa UI SC']);
    final spans = controller.buildTextSpan(
      context: context,
      style: style,
      withComposing: true,
    );
    expect(spans.toPlainText(), source);
    final marked = spans.children!.cast<TextSpan>().where(
      (span) => span.style?.backgroundColor != null,
    );
    expect(marked.map((span) => span.text).join(), 'volume=25\r');
    expect(marked.first.style?.color, isNotNull);

    controller.value = const TextEditingValue(
      text: 'volume=25中',
      selection: TextSelection.collapsed(offset: 10),
      composing: TextRange(start: 9, end: 10),
    );
    final composing = controller.buildTextSpan(
      context: context,
      style: style,
      withComposing: true,
    );
    expect(composing.toPlainText(), controller.text);
    expect(
      (composing.children![1] as TextSpan).style?.decoration,
      TextDecoration.underline,
    );
    controller.clearComposing();
    final committed = controller.buildTextSpan(
      context: context,
      style: style,
      withComposing: true,
    );
    expect(committed.toPlainText(), controller.text);
    expect((committed.children!.first as TextSpan).style?.color, isNotNull);
  });

  testWidgets(
    'renders selectable diff text with syntax colors and change markers',
    (tester) async {
      const diff = '@@ -1 +1 @@\n  [anime]\r\n- volume=20\r\n+ volume=25';
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: CodeText(
              diff,
              language: CodeLanguage.configuration,
              isDiff: true,
            ),
          ),
        ),
      );
      final selectable = tester.widget<SelectableText>(
        find.byType(SelectableText),
      );
      final span = selectable.textSpan!;
      expect(selectable.style?.fontFamily, 'JetBrains Mono');
      expect(span.toPlainText(), diff);
      final rows = span.children!.cast<TextSpan>();
      final removed = rows[4];
      final added = rows[6];
      expect(
        added.style?.backgroundColor,
        isNot(removed.style?.backgroundColor),
      );
      expect((added.children![1] as TextSpan).style?.color, isNotNull);
    },
  );

  testWidgets('bundles the font and its license', (tester) async {
    final manifest = await rootBundle.loadString('FontManifest.json');
    expect(manifest, contains('JetBrains Mono'));
    final data = await rootBundle.load(
      'assets/fonts/jetbrains-mono/JetBrainsMono-Regular.ttf',
    );
    await (FontLoader('JetBrains Mono')..addFont(Future.value(data))).load();
    final license = await rootBundle.loadString(
      'assets/fonts/jetbrains-mono/OFL.txt',
    );
    expect(license, contains('SIL Open Font License, Version 1.1'));
  });
}
