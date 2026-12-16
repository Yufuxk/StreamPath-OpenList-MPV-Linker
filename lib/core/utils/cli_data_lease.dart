import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'cli_gui_bridge.dart';

/// Windows 数据根锁由打开的文件句柄持有，进程退出时由系统释放。
abstract final class CliDataLease {
  static RandomAccessFile? _activeLease;
  static CliGuiBridge? _bridge;

  static CliGuiBridge? get bridge => _bridge;

  static Directory _controlDirectory(Directory root) =>
      Directory(p.join(root.path, '.streampath-cli'));

  static Future<bool> hasMarker(Directory root) async {
    final marker = File(p.join(_controlDirectory(root).path, 'instance.json'));
    if (!await marker.exists()) return false;
    final value = jsonDecode(await marker.readAsString());
    if (value is! Map ||
        value['protocolVersion'] != 1 ||
        value['rootId'] is! String) {
      throw const FormatException('Invalid StreamPath CLI root marker');
    }
    return true;
  }

  static Future<void> holdForProcess(
    Directory root, {
    String? adoptionId,
  }) async {
    if (!Platform.isWindows || _activeLease != null || _bridge != null) return;
    final control = _controlDirectory(root);
    if (!await control.exists()) {
      if (adoptionId == null) return;
      await control.create();
    }
    final bridge = CliGuiBridge.load();
    RandomAccessFile? lock;
    try {
      if (bridge != null) {
        if (!bridge.claim(root)) {
          throw const FileSystemException(
            'Another process owns the StreamPath data root or access was denied',
          );
        }
      } else {
        lock = await File(
          p.join(control.path, 'owner.lock'),
        ).open(mode: FileMode.append);
        await lock.lock(FileLock.exclusive, 0, 1);
      }
      if (await File(p.join(control.path, 'init.pending')).exists() ||
          await File(p.join(control.path, 'recovery.json')).exists() ||
          await File(
            p.join(control.path, 'credential-recovery.json'),
          ).exists()) {
        throw const FileSystemException('StreamPath CLI recovery is required');
      }
      if (!await hasMarker(root)) {
        if (adoptionId == null) {
          throw const FileSystemException(
            'StreamPath CLI initialization is incomplete',
          );
        }
        final temporary = File(
          p.join(control.path, 'adoption-$adoptionId.tmp'),
        );
        await temporary.writeAsString(
          jsonEncode({'protocolVersion': 1, 'rootId': adoptionId}),
          flush: true,
        );
        await temporary.rename(p.join(control.path, 'instance.json'));
      }
    } catch (_) {
      await lock?.close();
      rethrow;
    }
    _activeLease = lock;
    _bridge = bridge;
  }
}
