import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/features/mpv_manager/mpv_document.dart';
import 'package:streampath/features/mpv_manager/mpv_file_draft.dart';
import 'package:streampath/features/mpv_manager/mpv_text_diff.dart';

void main() {
  test('source and form changes share bytes and one undo history', () {
    const original =
        '\uFEFF# 字幕 🎬\r\n[anime]\nsub-scale=1\r\n'
        '[anime]\r\nsub-scale=2 # keep';
    final disk = MpvDocumentSnapshot.parse(
      'mpv.conf',
      utf8.encode(original),
      MpvDocumentKind.options,
    );
    final draft = MpvFileDraft(disk);
    final line = disk.entries.last;
    draft.apply(disk, disk.setValue(line, '3'));
    final form = draft.document;
    expect(form.hasBom, isTrue);
    expect(form.entries.first.value, '1');
    expect(form.entries.last.value, '3');
    final source = form.text!
        .replaceFirst('# 字幕 🎬', '# 新行\n# 字幕 🎬')
        .replaceFirst('sub-scale=3', 'sub-scale=3.5');
    draft.apply(form, form.replaceText(source));
    final expected = original
        .replaceFirst('# 字幕 🎬', '# 新行\n# 字幕 🎬')
        .replaceFirst('sub-scale=2', 'sub-scale=3.5');
    expect(disk.apply(draft.editsForSave()), utf8.encode(expected));
    expect(draft.document.entries.map((line) => line.value), ['1', '3.5']);
    draft.undo();
    expect(draft.document.bytes, form.bytes);
    draft.undo();
    expect(draft.isDirty, isFalse);
    expect(draft.editsForSave(), isEmpty);
    draft.redo();
    draft.redo();
    expect(draft.document.bytes, utf8.encode(expected));
  });

  test('editing the same field uses its original span until blur', () {
    const original = 'a seek 1 #menu: Tools #@state=1\r\n';
    final disk = MpvDocumentSnapshot.parse(
      'input.conf',
      utf8.encode(original),
      MpvDocumentKind.input,
    );
    final draft = MpvFileDraft(disk);
    const menu = (1, true);
    for (final value in ['New ', 'New > ', 'New > Label']) {
      final base = draft.editBase(menu);
      draft.apply(
        base,
        base.setMenuPath(base.entries.single, value),
        group: menu,
      );
    }
    expect(draft.document.text, 'a seek 1 #menu: New > Label #@state=1\r\n');
    draft.undo();
    expect(draft.document.text, original);
    expect(draft.canUndo, isFalse);
    draft.redo();
    expect(draft.document.entries.single.menuPath, 'New > Label');
  });

  test('a source round trip preserves a literal leading BOM character', () {
    final disk = MpvDocumentSnapshot.parse(
      'script.lua',
      utf8.encode('\uFEFF\uFEFF# text\r\n'),
      MpvDocumentKind.source,
    );
    expect(disk.text, '\uFEFF# text\r\n');
    expect(disk.replaceText(disk.text!), isEmpty);
  });

  test(
    'file diffs keep unchanged repeated lines and separate distant edits',
    () async {
      final middle = List.filled(8, '# repeated').join('\n');
      final diff = await mpvTextDiff(
        'volume=20\n$middle\nvo=gpu\n',
        'volume=30\n$middle\nvo=gpu-next\n',
      );
      expect(RegExp(r'^@@', multiLine: true).allMatches(diff), hasLength(2));
      expect(diff, contains('- volume=20\n+ volume=30'));
      expect(diff, contains('- vo=gpu\n+ vo=gpu-next'));
      expect(diff, isNot(contains('- # repeated')));
      expect(diff, isNot(contains('+ # repeated')));
      expect(await mpvTextDiff(middle, middle), isEmpty);
    },
  );
}
