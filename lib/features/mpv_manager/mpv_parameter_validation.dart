import 'dart:async';
import 'dart:convert';
import 'dart:io';

enum MpvParameterVerdict {
  accepted,
  rejected,
  unsupported,
  unavailable,
  cancelled,
}

typedef MpvParameterResult = ({MpvParameterVerdict verdict, String detail});

/// 独立 CLI 只解析白名单中的单项值，参数不会进入正式播放器或启动模板。
class MpvParameterValidation {
  static const options = [
    'volume',
    'mute',
    'speed',
    'fullscreen',
    'deband',
    'interpolation',
    'video-sync',
    'sub-font-size',
    'sub-scale',
    'sub-pos',
    'sub-delay',
    'sub-visibility',
    'audio-delay',
    'video-zoom',
    'brightness',
    'contrast',
    'saturation',
    'gamma',
    'hue',
    'osd-font-size',
  ];
  static final _singleValue = RegExp(r'^[a-zA-Z0-9+.:/-]{1,128}$');

  Process? _process;
  bool _cancelled = false;
  Future<MpvParameterResult>? _work;

  Future<MpvParameterResult> run(
    String executable,
    String name,
    String value,
  ) => _work = _validate(executable, name, value);

  Future<void> stop() async {
    _cancelled = true;
    _process?.kill();
    await _work;
  }

  Future<MpvParameterResult> _validate(
    String executable,
    String name,
    String value,
  ) async {
    if (!options.contains(name) ||
        !_singleValue.hasMatch(value) ||
        value == 'help') {
      return (verdict: MpvParameterVerdict.unsupported, detail: '');
    }
    try {
      final process = await Process.start(executable, [
        '--no-config',
        '--load-scripts=no',
        '--osc=no',
        '--ytdl=no',
        '--idle=no',
        '--vo=null',
        '--ao=null',
        '--input-terminal=no',
        '--terminal=yes',
        '--$name=$value',
      ]);
      _process = process;
      if (_cancelled) process.kill();
      final lines = <String>[];
      Future<void> read(Stream<List<int>> stream) => stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach((line) {
            if (lines.length >= 18) lines.removeAt(0);
            lines.add(line.length > 512 ? line.substring(0, 512) : line);
          });
      final output = Future.wait([read(process.stdout), read(process.stderr)]);
      final exit = await process.exitCode.timeout(
        const Duration(seconds: 6),
        onTimeout: () async {
          process.kill();
          await process.exitCode;
          throw TimeoutException('MPV parameter validation timed out');
        },
      );
      await output;
      if (_cancelled) {
        return (verdict: MpvParameterVerdict.cancelled, detail: '');
      }
      if (exit == 0) return (verdict: MpvParameterVerdict.accepted, detail: '');
      final outputText = lines.join('\n');
      final parsed = lines.any(
        (line) =>
            line.contains('Error parsing option $name ') ||
            line.contains('Setting commandline option --$name='),
      );
      if (!parsed) {
        return (
          verdict: MpvParameterVerdict.unavailable,
          detail: 'MPV exit $exit',
        );
      }
      return (
        verdict: outputText.contains('option not found')
            ? MpvParameterVerdict.unsupported
            : MpvParameterVerdict.rejected,
        detail: outputText,
      );
    } on ProcessException catch (error) {
      return (
        verdict: MpvParameterVerdict.unavailable,
        detail: 'MPV launch error ${error.errorCode}',
      );
    } on TimeoutException {
      return (
        verdict: MpvParameterVerdict.unavailable,
        detail: 'MPV response timed out',
      );
    } finally {
      _process = null;
    }
  }
}
