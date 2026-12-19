import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/pages/film_relation_canvas_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_relation_canvas/canvas_layout.dart';

import 'helpers/pump_until.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('作品脉络无入口身份时首行贴合画布顶部', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fixture = (await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('film_canvas_top_');
      final store = await FilmCatalogStore.open(
        p.join(temp.path, 'catalog.db'),
      );
      final rootId = await store.addRoot(
        sourceId: 'local:top',
        kind: MediaSourceKind.local,
        path: 'Movies',
        type: FilmMediaType.movie,
        name: 'Movies',
      );
      final root = (await store.root(rootId))!;
      final generation = await store.beginScan(rootId);
      await store.stage(root, generation, [
        for (var i = 0; i < 60; i++)
          FilmScanEntry(
            path: 'Movies/f$i.mkv',
            parentPath: 'Movies',
            name: 'f$i.mkv',
            mediaKind: 'video',
          ),
      ]);
      await store.commitScan(rootId, generation, cancelled: () => false);
      final resources = await store.resources(rootId: rootId);
      for (var i = 0; i < resources.length; i++) {
        final work = FilmWork(
          type: FilmMediaType.movie,
          tmdbId: 900 + i,
          title: i == 0 ? 'A' : 'W$i',
          originalTitle: i == 0 ? 'A' : 'W$i',
          overview: '',
          language: 'zh-CN',
          year: 2000 + i,
          posterPath: 'posters/$i.jpg',
        );
        await store.bind([resources[i]], work);
      }
      final works = await store.works(
        type: null,
        sourceIds: {'local:top'},
        limit: -1,
      );
      final first = works.firstWhere((work) => work.title == 'A');
      for (var c = 0; c < 4; c++) {
        final collectionId = await store.createCollection('合集$c');
        for (var i = c * 15; i < (c + 1) * 15; i++) {
          await store.addCollectionMember(collectionId, works[i].id);
        }
      }
      final farRight = works
          .take(15)
          .reduce((a, b) => (a.year ?? 0) >= (b.year ?? 0) ? a : b);
      final tmdb = TmdbMetadataService(credentials: _NoCredentials());
      final catalog = FilmCatalogController(
        store: store,
        tmdb: tmdb,
        images: FilmCatalogImageCache(
          Directory(p.join(temp.path, 'images')),
          tmdb,
        ),
        sourceFor: (_) => throw StateError('unused'),
      );
      final latest = works.reduce(
        (a, b) => (a.year ?? 0) >= (b.year ?? 0) ? a : b,
      );
      return (temp, catalog, first, latest, farRight);
    }))!;
    final (temp, catalog, first, latest, farRight) = fixture;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await catalog.close();
        await temp.delete(recursive: true);
      });
    });

    Widget page(AppLanguage language, double scale) => MultiProvider(
      providers: [Provider<AppState?>.value(value: null)],
      child: MaterialApp(
        theme: AppTheme.dark(),
        locale: language.locale,
        supportedLocales: AppLanguage.values.map((item) => item.locale),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: FilmRelationCanvasPage(
          catalog: catalog,
          sidebarInset: 64,
          onOpenItem: (_) async {},
        ),
      ),
    );
    await tester.pumpWidget(page(AppLanguage.simplifiedChinese, 1));
    await pumpUntil(
      tester,
      () => find.text('A').evaluate().isNotEmpty,
      reason: '无入口身份时也应挂载画布',
    );
    final initialTop = tester.getTopLeft(find.byKey(ValueKey(first.id))).dy;
    expect(initialTop, closeTo(80, 3));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final topLeft = tester.getTopLeft(find.byKey(ValueKey(first.id)));
    expect(topLeft.dy, closeTo(80, 3));

    await tester.tap(find.text('全部影片'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final allTitle = find.text('全部影片').last;
    final allMeta = find.text('60 部作品');
    final allCard = find.byKey(ValueKey(latest.id));
    expect(allCard, findsOneWidget);
    final allTop = tester.getTopLeft(allCard).dy;
    expect(allTop, closeTo(144, 3));
    expect(tester.getRect(allTitle).bottom, lessThanOrEqualTo(allTop));
    expect(tester.getRect(allMeta).bottom, lessThanOrEqualTo(allTop));

    await tester.tap(find.text('脉络'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      tester.getTopLeft(find.byKey(ValueKey(first.id))).dy,
      closeTo(80, 3),
    );

    // 脉络视图手动挪动后，切到全部影片应仍是全部影片的默认位置；
    // 再切回脉络应恢复刚才的自定义位置。
    final firstCard = find.byKey(ValueKey(first.id));
    final retained = tester.widget<Positioned>(firstCard);
    await tester.drag(firstCard, const Offset(-100, -50));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final customTop = tester.getTopLeft(find.byKey(ValueKey(first.id))).dy;
    expect(customTop, lessThan(70));
    expect(tester.widget<Positioned>(firstCard), same(retained));

    await tester.tap(find.text('全部影片'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      tester.getTopLeft(find.byKey(ValueKey(latest.id))).dy,
      closeTo(144, 3),
    );

    await tester.tap(find.text('脉络'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      tester.getTopLeft(find.byKey(ValueKey(first.id))).dy,
      closeTo(customTop, 0.5),
    );

    await tester.enterText(find.byType(TextField), farRight.title);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    // 搜索可以直接定位，同样验证长系列右侧卡片可在画布上命中。
    final farCard = find.byKey(ValueKey(farRight.id));
    expect(farCard.hitTestable(), findsOneWidget);

    final search = find.byType(EditableText);
    final originalInput = tester.widget<EditableText>(search);
    final world = find.byKey(ValueKey(farRight.id));
    final worldTop = tester.getTopLeft(world).dy;
    for (final language in AppLanguage.values) {
      for (final scale in [1.0, 1.25]) {
        tester.view.physicalSize = const Size(760, 720);
        await tester.pumpWidget(page(language, scale));
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: '${language.name}/$scale',
        );
        final input = tester.widget<EditableText>(search);
        expect(input.controller, same(originalInput.controller));
        expect(input.focusNode, same(originalInput.focusNode));
        expect(input.controller.text, farRight.title);
        expect(
          tester
              .widget<TextField>(find.byType(TextField))
              .decoration!
              .hintMaxLines,
          1,
        );
        expect(tester.getTopLeft(world).dy, closeTo(worldTop, .5));
        expect(search.hitTestable(), findsOneWidget);
        expect(
          find.byKey(const ValueKey(CanvasView.lineage)).hitTestable(),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey(CanvasView.all)).hitTestable(),
          findsOneWidget,
        );
      }
    }
  });
}

class _NoCredentials extends TmdbCredentialStore {
  @override
  Future<String?> read() async => null;
}
