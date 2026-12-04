import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  test('巨型目录的海报墙使用有界游标与可见关系投影', () async {
    final temp = await Directory.systemTemp.createTemp('film_graph_scale_');
    final path = p.join(temp.path, 'catalog.db');
    final store = await FilmCatalogStore.open(path);
    addTearDown(() async {
      await store.close();
      await temp.delete(recursive: true);
    });
    final db = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    final clock = Stopwatch()..start();
    try {
      await db.transaction((txn) async {
        await txn.execute('''
          INSERT INTO catalog_roots(id,source_id,source_kind,root_path,root_path_key,
            media_type,display_name,created_at)
          VALUES(1,'local:synthetic','local','fixture','fixture','movie','Fixture',0)
        ''');
        await txn.execute('''
          WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM numbers WHERE n<100000)
          INSERT INTO works(id,media_type,tmdb_id,identity_key,title,original_title,
            overview,metadata_json,metadata_language,metadata_fetched_at)
          SELECT n,'movie',n,'tmdb:movie:'||n,'Title '||n,'Original '||n,'','{}','en',0 FROM numbers
        ''');
        await txn.execute('''
          INSERT INTO resources(root_id,relative_path,path_key,parent_path,name,media_kind,
            last_seen_generation,work_id,binding_origin,created_at)
          SELECT 1,id||'.mkv',id||'.mkv','','Title '||id,'video',1,id,'manual',0 FROM works
        ''');
        await txn.execute('''
          WITH shifts(n) AS (VALUES(1),(2),(3),(4),(5)), pairs(a,b) AS (
            SELECT identity_key,'tmdb:movie:'||(id+n) FROM works CROSS JOIN shifts
            WHERE id+n<=100000
          )
          INSERT INTO film_relation_edges(first_identity,second_identity,type)
          SELECT min(a,b),max(a,b),CASE WHEN a<b THEN 'sequel' ELSE 'prequel' END FROM pairs
        ''');
        await txn.execute(
          "INSERT INTO film_series VALUES('custom:large','Large series')",
        );
        await txn.execute('''
          INSERT INTO film_series_members
          SELECT 'custom:large',identity_key,0 FROM works WHERE id<=1200
        ''');
      });

      final plan = await db.rawQuery('''
        EXPLAIN QUERY PLAN SELECT w.* FROM works w
        WHERE w.id>50000 AND EXISTS (
          SELECT 1 FROM resources r JOIN catalog_roots c ON c.id=r.root_id
          WHERE r.work_id=w.id AND r.availability='present' AND c.source_id='local:synthetic'
        ) ORDER BY w.id LIMIT 49
      ''');
      expect(
        plan.any(
          (line) => line['detail'].toString().contains('INTEGER PRIMARY KEY'),
        ),
        isTrue,
      );
    } finally {
      await db.close();
    }

    final setup = clock.elapsedMilliseconds;
    clock.reset();
    final mixed = await store.filmGraphMixedWall(
      cursor: (movie: 0, tv: 0),
      sourceIds: {'local:synthetic'},
    );
    final mixedMicros = clock.elapsedMicroseconds;
    expect(mixed.works, hasLength(48));
    expect(mixed.next, (movie: 48, tv: null));
    clock.reset();
    final counts = await store.filmGraphWallSize(
      sourceIds: {'local:synthetic'},
    );
    expect(counts, (movie: 100000, tv: 0));
    final countMicros = clock.elapsedMicroseconds;
    clock.reset();
    final tail = await store.filmGraphWallSlice(
      counts: counts,
      start: 99990,
      length: 48,
      sourceIds: {'local:synthetic'},
    );
    final tailMicros = clock.elapsedMicroseconds;
    expect(tail.map((work) => work.id), List.generate(10, (i) => 99991 + i));
    final results = <int>[];
    for (final start in [0, 49999, 99951]) {
      clock.reset();
      final page = await store.filmGraphWall(
        after: start,
        sourceIds: {'local:synthetic'},
      );
      final ids = page.works.map((work) => work.identity).toSet();
      final edges = await store.filmGraphEdges(
        ids,
        sourceIds: {'local:synthetic'},
      );
      expect(page.works, hasLength(48));
      expect(page.works.first.id, start + 1);
      expect(
        edges.length,
        (48 - 1) + (48 - 2) + (48 - 3) + (48 - 4) + (48 - 5),
      );
      expect(
        edges.every((edge) => ids.contains(edge.from) && ids.contains(edge.to)),
        isTrue,
      );
      results.add(clock.elapsedMicroseconds);
    }
    final first = await store.filmGraphNeighborhood(
      'tmdb:movie:1',
      seriesId: 'custom:large',
      sourceIds: {'local:synthetic'},
    );
    expect(first.nodes.length, lessThanOrEqualTo(47));
    expect(first.nextMember, isNotNull);
    final next = await store.filmGraphNeighborhood(
      'tmdb:movie:1',
      seriesId: 'custom:large',
      sourceIds: {'local:synthetic'},
      afterMember: first.nextMember,
      loadRelations: false,
    );
    expect(first.group!.members.intersection(next.group!.members), {
      'tmdb:movie:1',
    });
    expect(
      (await store.filmGraphWall(
        sourceIds: {'local:synthetic'},
        query: 'Original 100000',
      )).works.single.id,
      100000,
    );
    // ignore: avoid_print
    print(
      'Film graph fixture creation: ${setup}ms. Mixed initial read: ${mixedMicros}us. Wall count and last region: ${countMicros}us / ${tailMicros}us. Three 48-node wall reads plus edges: ${results}us.',
    );
  });
}
