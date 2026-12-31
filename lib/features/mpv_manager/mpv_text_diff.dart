import 'dart:isolate';
import 'dart:typed_data';

Future<String> mpvTextDiff(String before, String after) =>
    Isolate.run(() => _diff(before, after));

Future<Set<int>> mpvChangedLines(String before, String after) =>
    Isolate.run(() {
      final newline = RegExp(r'\r\n|\r|\n');
      final oldLines = before.split(newline);
      final newLines = after.split(newline);
      final matches = <(int, int)>[];
      _matchLines(
        oldLines,
        0,
        oldLines.length,
        newLines,
        0,
        newLines.length,
        matches,
      );
      final unchanged = {for (final (_, line) in matches) line};
      return {
        for (var line = 0; line < newLines.length; line++)
          if (!unchanged.contains(line)) line + 1,
      };
    });

String _diff(String before, String after) {
  final oldLines = before.split('\n');
  final newLines = after.split('\n');
  final matches = <(int, int)>[];
  _matchLines(
    oldLines,
    0,
    oldLines.length,
    newLines,
    0,
    newLines.length,
    matches,
  );
  matches.add((oldLines.length, newLines.length));

  var oldIndex = 0, newIndex = 0;
  final rows = <({String mark, int oldLine, int newLine, String text})>[];
  for (final (oldMatch, newMatch) in matches) {
    while (oldIndex < oldMatch) {
      rows.add((
        mark: '-',
        oldLine: oldIndex + 1,
        newLine: newIndex + 1,
        text: oldLines[oldIndex++],
      ));
    }
    while (newIndex < newMatch) {
      rows.add((
        mark: '+',
        oldLine: oldIndex + 1,
        newLine: newIndex + 1,
        text: newLines[newIndex++],
      ));
    }
    if (oldMatch == oldLines.length) break;
    rows.add((
      mark: ' ',
      oldLine: ++oldIndex,
      newLine: ++newIndex,
      text: oldLines[oldMatch],
    ));
  }

  const contextLines = 2;
  final hunks = <(int, int)>[];
  for (var i = 0; i < rows.length; i++) {
    if (rows[i].mark == ' ') continue;
    final start = (i - contextLines).clamp(0, rows.length);
    final end = (i + contextLines + 1).clamp(0, rows.length);
    if (hunks.isNotEmpty && start <= hunks.last.$2) {
      hunks.last = (hunks.last.$1, end);
    } else {
      hunks.add((start, end));
    }
  }
  return [
    for (final (start, end) in hunks) ...[
      '@@ -${rows[start].oldLine} +${rows[start].newLine} @@',
      for (var i = start; i < end; i++) '${rows[i].mark} ${rows[i].text}',
    ],
  ].join('\n');
}

// 用两条长度表定位最长公共子序列，避免为每对行保留矩阵。
void _matchLines(
  List<String> oldLines,
  int oldStart,
  int oldEnd,
  List<String> newLines,
  int newStart,
  int newEnd,
  List<(int, int)> matches,
) {
  while (oldStart < oldEnd &&
      newStart < newEnd &&
      oldLines[oldStart] == newLines[newStart]) {
    matches.add((oldStart++, newStart++));
  }
  var suffix = 0;
  while (oldStart < oldEnd &&
      newStart < newEnd &&
      oldLines[oldEnd - 1] == newLines[newEnd - 1]) {
    oldEnd--;
    newEnd--;
    suffix++;
  }
  if (oldEnd - oldStart == 1 && newStart < newEnd) {
    final match = newLines.indexOf(oldLines[oldStart], newStart);
    if (match >= 0 && match < newEnd) matches.add((oldStart, match));
  } else if (oldStart < oldEnd && newStart < newEnd) {
    final middle = (oldStart + oldEnd) ~/ 2;
    final split =
        newStart +
        _splitAt(
          oldLines,
          oldStart,
          middle,
          oldEnd,
          newLines,
          newStart,
          newEnd,
        );
    _matchLines(oldLines, oldStart, middle, newLines, newStart, split, matches);
    _matchLines(oldLines, middle, oldEnd, newLines, split, newEnd, matches);
  }
  for (var i = 0; i < suffix; i++) {
    matches.add((oldEnd + i, newEnd + i));
  }
}

int _splitAt(
  List<String> oldLines,
  int oldStart,
  int middle,
  int oldEnd,
  List<String> newLines,
  int newStart,
  int newEnd,
) {
  final length = newEnd - newStart;
  final prefix = Uint32List(length + 1);
  final suffix = Uint32List(length + 1);
  for (var i = oldStart; i < middle; i++) {
    var diagonal = 0;
    for (var j = 1; j <= length; j++) {
      final previous = prefix[j];
      if (oldLines[i] == newLines[newStart + j - 1]) {
        prefix[j] = diagonal + 1;
      } else if (prefix[j - 1] > previous) {
        prefix[j] = prefix[j - 1];
      }
      diagonal = previous;
    }
  }
  for (var i = oldEnd - 1; i >= middle; i--) {
    var diagonal = 0;
    for (var j = length - 1; j >= 0; j--) {
      final previous = suffix[j];
      if (oldLines[i] == newLines[newStart + j]) {
        suffix[j] = diagonal + 1;
      } else if (suffix[j + 1] > previous) {
        suffix[j] = suffix[j + 1];
      }
      diagonal = previous;
    }
  }
  var best = 0, split = 0;
  for (var j = 0; j <= length; j++) {
    final score = prefix[j] + suffix[j];
    if (score > best) {
      best = score;
      split = j;
    }
  }
  return split;
}
