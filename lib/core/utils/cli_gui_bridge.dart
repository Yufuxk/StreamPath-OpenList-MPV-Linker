import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final class CliGuiBridge {
  CliGuiBridge._(ffi.DynamicLibrary library)
    : _claim = library
          .lookupFunction<
            ffi.Uint8 Function(ffi.Pointer<Utf16>, ffi.UintPtr),
            int Function(ffi.Pointer<Utf16>, int)
          >('streampath_cli_claim'),
      _start = library.lookupFunction<ffi.Uint8 Function(), int Function()>(
        'streampath_cli_start',
      ),
      _revision = library.lookupFunction<ffi.Int64 Function(), int Function()>(
        'streampath_cli_revision',
        isLeaf: true,
      ),
      _configRevision = library
          .lookupFunction<ffi.Int64 Function(), int Function()>(
            'streampath_cli_config_revision',
            isLeaf: true,
          ),
      _relationRevision =
          library.providesSymbol('streampath_cli_relation_revision')
          ? library.lookupFunction<ffi.Int64 Function(), int Function()>(
              'streampath_cli_relation_revision',
              isLeaf: true,
            )
          : null,
      _beginConfig = library
          .lookupFunction<ffi.Uint8 Function(), int Function()>(
            'streampath_cli_begin_config',
            isLeaf: true,
          ),
      _endConfig = library.lookupFunction<ffi.Void Function(), void Function()>(
        'streampath_cli_end_config',
        isLeaf: true,
      );

  final int Function(ffi.Pointer<Utf16>, int) _claim;
  final int Function() _start;
  final int Function() _revision;
  final int Function() _configRevision;
  final int Function()? _relationRevision;
  final int Function() _beginConfig;
  final void Function() _endConfig;

  static CliGuiBridge? load() {
    final path = p.join(
      p.dirname(Platform.resolvedExecutable),
      'streampath_cli.dll',
    );
    if (!File(path).existsSync()) return null;
    try {
      final library = ffi.DynamicLibrary.open(path);
      final version = library
          .lookupFunction<ffi.Uint32 Function(), int Function()>(
            'streampath_cli_bridge_version',
          );
      if (version() == 2) return CliGuiBridge._(library);
      stderr.writeln('StreamPath CLI bridge has an incompatible version.');
    } on ArgumentError catch (error) {
      stderr.writeln('Could not load the StreamPath CLI bridge: $error');
    }
    return null;
  }

  bool claim(Directory root) {
    final path = root.absolute.path;
    final native = path.toNativeUtf16();
    try {
      return _claim(native, path.length) == 1;
    } finally {
      malloc.free(native);
    }
  }

  bool start() => _start() == 1;

  int get revision => _revision();
  int get configRevision => _configRevision();
  int get relationRevision => _relationRevision?.call() ?? 0;
  bool beginConfig() => _beginConfig() == 1;
  void endConfig() => _endConfig();
}
