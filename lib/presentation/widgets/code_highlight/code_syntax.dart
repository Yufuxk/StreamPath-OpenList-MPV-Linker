import 'package:path/path.dart' as p;

enum CodeLanguage {
  plainText,
  configuration,
  scriptOptions,
  inputBindings,
  lua,
  javascript,
  glsl;

  static CodeLanguage fromPath(String path) {
    var name = p.windows.basename(path).toLowerCase();
    if (name.endsWith('.disable')) {
      name = name.substring(0, name.length - '.disable'.length);
    }
    if (name == 'input.conf') return inputBindings;
    return switch (p.extension(name)) {
      '.conf' => configuration,
      '.lua' => lua,
      '.js' => javascript,
      '.glsl' => glsl,
      _ => plainText,
    };
  }
}

enum CodeToken {
  comment,
  string,
  number,
  keyword,
  name,
  directive,
  countedString,
}

typedef CodeRange = ({int start, int end, CodeToken? token});

const _quoted =
    r'''"(?:\\[^\r\n]|[^"\\\r\n])*"?|'(?:\\[^\r\n]|[^'\\\r\n])*'?''';
const _number =
    r'\b0[xX][\da-fA-F]+\b|(?:\b\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?';
const _configNumber =
    r'(?<=[= \t])[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?(?=$|[ \t#%;])';
const _configKeyword = r'(?<=[= \t])(?:yes|no|auto|true|false)(?=$|[ \t#;,])';
const _functionName = r'\b[A-Za-z_]\w*(?=[ \t]*\()';
const _lineComment = r'//[^\r\n]*';
const _blockComment = r'/\*[\s\S]*?(?:\*/|(?![\s\S]))';

final _grammars = <CodeLanguage, RegExp>{
  CodeLanguage.configuration: _grammar({
    CodeToken.comment: r'#[^\r\n]*',
    CodeToken.directive: r'^[ \t]*\[[^\]\r\n]+\]',
    CodeToken.name: r'^[ \t]*(?:--)?[\w-]+(?=[ \t]*(?:=|#|$))',
    CodeToken.countedString: r'(?<=[= \t])%\d+%',
    CodeToken.string: _quoted,
    CodeToken.number: _configNumber,
    CodeToken.keyword: _configKeyword,
  }, multiLine: true),
  CodeLanguage.scriptOptions: _grammar({
    CodeToken.comment: r'^[ \t]*#[^\r\n]*',
    CodeToken.name: r'^[^=\r\n]+(?==)',
    CodeToken.string: _quoted,
    CodeToken.number: _configNumber,
    CodeToken.keyword: _configKeyword,
  }, multiLine: true),
  CodeLanguage.inputBindings: _grammar({
    CodeToken.directive: r'#(?:menu:|!)[^\r\n]*|\{[^}\r\n]*\}',
    CodeToken.comment: r'#(?![ \t]+[^#\r\n]*#(?:menu:|!))[^\r\n]*',
    CodeToken.name: r'^[ \t]*[^#\s]+',
    CodeToken.string: _quoted + r'|\\[^\r\n]',
    CodeToken.number: _configNumber,
    CodeToken.keyword: _configKeyword,
  }, multiLine: true),
  CodeLanguage.lua: _grammar({
    CodeToken.comment:
        r'--(?:\[(?<commentEq>=*)\[[\s\S]*?(?:\]\k<commentEq>\]|$)|[^\r\n]*)',
    CodeToken.string:
        r'\[(?<stringEq>=*)\[[\s\S]*?(?:\]\k<stringEq>\]|$)|' + _quoted,
    CodeToken.number: _number,
    CodeToken.keyword:
        r'\b(?:and|break|do|else|elseif|end|false|for|function|goto|if|in|local|nil|not|or|repeat|return|then|true|until|while)\b',
    CodeToken.name: _functionName,
  }),
  CodeLanguage.javascript: _grammar({
    CodeToken.comment: '$_lineComment|$_blockComment',
    CodeToken.string: _quoted + r'|`(?:\\[\s\S]|[^`\\])*`?',
    CodeToken.number: _number,
    CodeToken.keyword:
        r'\b(?:break|case|catch|class|const|continue|debugger|default|delete|do|else|export|false|finally|for|function|if|import|in|instanceof|let|new|null|return|switch|this|throw|true|try|typeof|undefined|var|void|while|with|yield)\b',
    CodeToken.name: _functionName,
  }),
  CodeLanguage.glsl: _grammar({
    CodeToken.directive: r'^[ \t]*(?://!|#)[^\r\n]*',
    CodeToken.comment: '$_lineComment|$_blockComment',
    CodeToken.number: _number,
    CodeToken.keyword:
        r'\b(?:bool|break|buffer|case|const|continue|default|discard|do|double|else|false|float|for|highp|if|in|inout|int|layout|lowp|mediump|out|precision|return|struct|switch|true|uint|uniform|varying|void|while|[biud]?vec[234]|d?mat[234](?:x[234])?|[iu]?sampler\w*)\b',
    CodeToken.name: _functionName,
  }, multiLine: true),
};

RegExp _grammar(Map<CodeToken, String> rules, {bool multiLine = false}) =>
    RegExp(
      rules.entries
          .map((rule) => '(?<${rule.key.name}>${rule.value})')
          .join('|'),
      multiLine: multiLine,
    );

List<CodeRange> tokenizeCode(String text, CodeLanguage language) {
  final grammar = _grammars[language];
  final ranges = <CodeRange>[];
  var offset = 0;
  if (grammar != null) {
    var matches = grammar.allMatches(text).iterator;
    while (matches.moveNext()) {
      final match = matches.current;
      final groups = match.groupNames;
      final token = CodeToken.values.firstWhere(
        (token) =>
            groups.contains(token.name) && match.namedGroup(token.name) != null,
      );
      if (offset < match.start) {
        ranges.add((start: offset, end: match.start, token: null));
      }
      offset = match.end;
      if (token == CodeToken.countedString) {
        final byteCount = int.tryParse(
          text.substring(match.start + 1, offset - 1),
        );
        offset = _countedValueEnd(text, offset, byteCount ?? text.length * 4);
        matches = grammar.allMatches(text, offset).iterator;
      }
      ranges.add((start: match.start, end: offset, token: token));
    }
  }
  if (offset < text.length) {
    ranges.add((start: offset, end: text.length, token: null));
  }
  return ranges;
}

// MPV 固定长度引号的长度按 UTF-8 字节计，显示区间按 UTF-16 下标计。
int _countedValueEnd(String text, int offset, int bytes) {
  while (bytes > 0 && offset < text.length) {
    final unit = text.codeUnitAt(offset);
    if (unit == 10 || unit == 13) break;
    if (unit >= 0xd800 &&
        unit <= 0xdbff &&
        offset + 1 < text.length &&
        (text.codeUnitAt(offset + 1) & 0xfc00) == 0xdc00) {
      bytes -= 4;
      offset += 2;
    } else {
      bytes -= unit < 0x80 ? 1 : (unit < 0x800 ? 2 : 3);
      offset++;
    }
  }
  return offset;
}
