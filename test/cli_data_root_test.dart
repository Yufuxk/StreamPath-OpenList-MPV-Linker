import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/core/utils/cli_data_lease.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory temp;
  late Directory library;
  late Directory control;
  late String catalog;

  setUp(() async {
    final base = Platform.environment['STREAMPATH_TEST_TEMP'];
    temp = base == null
        ? await Directory.systemTemp.createTemp('stream_path_cli_')
        : await Directory(base).createTemp('stream_path_cli_');
    library = await Directory(p.join(temp.path, 'library')).create();
    control = Directory(p.join(temp.path, '.streampath-cli'));
    catalog = p.join(library.path, 'film_catalog.db');
  });

  tearDown(() => temp.delete(recursive: true));

  Future<void> markManaged() async {
    await control.create();
    await File(p.join(control.path, 'instance.json')).writeAsString(
      jsonEncode({'protocolVersion': 1, 'rootId': 'test-cli-catalog'}),
    );
  }

  test('只有协调目录升级版本并记录 GUI 修改', () async {
    var store = await FilmCatalogStore.open(catalog);
    await store.close();
    final before = await databaseFactoryFfi.openDatabase(catalog);
    expect(await before.getVersion(), 19);
    await before.close();

    await markManaged();
    store = await FilmCatalogStore.open(catalog);
    try {
      await store.addRoot(
        sourceId: 'local:fixture',
        kind: MediaSourceKind.local,
        path: '动画 テスト',
        type: FilmMediaType.tv,
        name: 'Fixture',
      );
    } finally {
      await store.close();
    }
    final after = await databaseFactoryFfi.openDatabase(catalog);
    try {
      expect(await after.getVersion(), 20);
      final state = await after.query('cli_state');
      expect(state.single['revision'], greaterThan(0));
      expect(state.single['observe_external'], 1);
      expect(
        (await after.query('catalog_roots')).single['root_path'],
        '动画 テスト',
      );
    } finally {
      await after.close();
    }
    expect(
      await library.list().any((file) => file.path.contains('.before-v20-')),
      isTrue,
    );
  });

  test('已有进程占用协调文件时 GUI 启动拒绝写入', () async {
    await markManaged();
    final lock = await File(
      p.join(control.path, 'owner.lock'),
    ).open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive, 0, 1);
    try {
      await expectLater(
        CliDataLease.holdForProcess(temp),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(catalog).exists(), isFalse);
    } finally {
      await lock.close();
    }
  }, skip: !Platform.isWindows);
}
