import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_relation.dart';
import 'package:streampath/data/models/film_relation_discovery.dart';
import 'package:streampath/data/models/local_root_config.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/data/models/media_library_item.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/domain/services/bangumi_relation_provider.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/film_relation_discovery.dart';
import 'package:streampath/domain/services/film_relation_provider.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_library_manage_page.dart';
import 'package:streampath/presentation/pages/film_detail_page.dart';
import 'package:streampath/presentation/pages/film_series_page.dart';
import 'package:streampath/presentation/pages/film_relation_graph_page.dart';
import 'package:streampath/presentation/pages/film_featured_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/cinematic_states.dart';
import 'package:streampath/presentation/widgets/settings_group_card.dart';
import 'package:streampath/presentation/widgets/directory_scroll_view.dart';
import 'package:streampath/presentation/widgets/adaptive_film_backdrop.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/film_graph_cover.dart';
import 'package:streampath/presentation/widgets/film_detail_backdrop.dart';
import 'package:streampath/presentation/widgets/film_featured_showcase.dart';
import 'package:streampath/presentation/widgets/film_graph_layout.dart';
import 'package:streampath/presentation/widgets/film_relation_dialog.dart';
import 'package:streampath/presentation/widgets/film_shelf.dart';
import 'package:streampath/presentation/widgets/skeleton_scope.dart';
import 'package:streampath/presentation/widgets/sp_reorderable.dart';

import 'helpers/pump_until.dart';
import 'helpers/shell_test_app_state.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('大库平移到远处时自动加载同一墙面的海报', (tester) async {
    tester.view.devicePixelRatio = 1.25;
    tester.view.physicalSize = const Size(1000, 750);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    await tester.runAsync(() async {
      final dir = p.dirname(fixture.app.configStore.configFilePath);
      final db = await databaseFactoryFfi.openDatabase(
        p.join(dir, 'test_catalog.db'),
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await db.transaction((txn) async {
          await txn.execute("""WITH RECURSIVE sequence(n) AS (
            VALUES(1) UNION ALL SELECT n+1 FROM sequence WHERE n<180
          )
          INSERT INTO works(id,media_type,tmdb_id,identity_key,title,
            original_title,overview,metadata_json,metadata_language,metadata_fetched_at)
          SELECT 10000+n, CASE WHEN n%5=0 THEN 'tv' ELSE 'movie' END, 10000+n,
            'tmdb:'||(CASE WHEN n%5=0 THEN 'tv:' ELSE 'movie:' END)||(10000+n),
            'Wall title '||n, '', '', '{}', 'en', 0 FROM sequence""");
          await txn.execute(
            """INSERT INTO resources(root_id,relative_path,path_key,
            parent_path,name,media_kind,last_seen_generation,work_id,binding_origin,created_at)
          SELECT (SELECT min(id) FROM catalog_roots),identity_key,identity_key,
            '',title,'video',1,id,'manual',0 FROM works WHERE id>10000""",
          );
        });
      } finally {
        await db.close();
      }
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationGraphPage(
            catalog: catalog,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    final artwork = find.byType(FilmGraphCover);
    await pumpUntil(
      tester,
      () => artwork.evaluate().isNotEmpty,
      reason: '首屏读取到作品',
    );
    expect(find.byTooltip('下一段海报墙'), findsNothing);
    for (final label in ['缩小', '放大', '适应全图']) {
      expect(find.byTooltip(label), findsNothing, reason: '固定尺度不提供缩放');
    }
    final lateWorks = find.byWidgetPredicate(
      (widget) =>
          widget is FilmGraphTitleTexture &&
          RegExp(r'^Wall title (16[5-9]|17\d|180)$').hasMatch(widget.title),
    );
    expect(lateWorks, findsNothing);

    final cardElement = artwork.evaluate().firstWhere((element) {
      final box = element.renderObject! as RenderBox;
      final center = box.localToGlobal(box.size.center(Offset.zero));
      return const Rect.fromLTWH(110, 120, 525, 360).contains(center);
    });
    final card = find.byElementPredicate((element) => element == cardElement);
    final anchor = tester.getRect(card).center;
    double displayedWidth() => tester.getRect(card).width;
    void wheel(double delta) {
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          kind: ui.PointerDeviceKind.mouse,
          position: anchor,
          scrollDelta: Offset(0, delta),
        ),
      );
    }

    final displayedBeforeWheel = displayedWidth();
    final beforeWheelCenter = tester.getCenter(card);
    wheel(-120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(displayedWidth(), closeTo(displayedBeforeWheel, .05));
    expect(
      (tester.getCenter(card) - beforeWheelCenter).distance,
      greaterThan(1),
      reason: '滚轮只平移，不缩放',
    );

    final beforePan = tester.getCenter(card);
    final burst = await tester.startGesture(
      beforePan,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await burst.moveBy(const Offset(-3, 0));
    await burst.moveBy(const Offset(-4, 0));
    await burst.moveBy(const Offset(-5, 0));
    await tester.pump();
    expect(tester.getCenter(card).dx, closeTo(beforePan.dx - 12, .05));
    await burst.moveBy(const Offset(-20, 0));
    await burst.up();
    await tester.pump();
    expect(tester.getCenter(card).dx, closeTo(beforePan.dx - 32, .05));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.binding.transientCallbackCount, 0);

    final trackpadAnchor = tester.getCenter(card);
    final trackpadWidth = displayedWidth();
    final trackpad = await tester.startGesture(
      trackpadAnchor,
      kind: ui.PointerDeviceKind.trackpad,
    );
    const firstPan = Offset(6, -3);
    const finalPan = Offset(10, 5);
    await trackpad.panZoomUpdate(trackpadAnchor, pan: firstPan, scale: 1.04);
    await trackpad.panZoomUpdate(trackpadAnchor, pan: finalPan, scale: 1.10);
    await trackpad.panZoomEnd();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(displayedWidth(), closeTo(trackpadWidth, .05));
    expect(
      (tester.getCenter(card) - trackpadAnchor).distance,
      greaterThan(1),
      reason: '触控板只平移，不缩放',
    );

    final beforeCancel = tester.getCenter(card);
    final canceled = await tester.startGesture(
      beforeCancel,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await canceled.moveBy(const Offset(-60, -20));
    await canceled.cancel();
    await tester.pump();
    expect(tester.getCenter(card), beforeCancel);

    final pan = await tester.startGesture(
      const Offset(620, 430),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await pan.moveBy(const Offset(-6900, -6500));
    await tester.pump();
    await pan.up();
    await tester.pump(const Duration(milliseconds: 400));

    await pumpUntil(
      tester,
      () => lateWorks.evaluate().isNotEmpty,
      reason: '远端画布自动载入末尾作品',
    );
    expect(artwork.evaluate().length, lessThan(80));
    await tester.pumpAndSettle();
    final title = tester.widget<FilmGraphTitleTexture>(lateWorks.first).title;
    final retained = find.byWidgetPredicate(
      (widget) => widget is FilmGraphTitleTexture && widget.title == title,
    );
    final element = tester.element(retained);
    catalog.store.notifyListeners();
    for (var frame = 0; frame < 30; frame++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 8)),
      );
      await tester.pump(const Duration(milliseconds: 12));
      expect(retained, findsOneWidget, reason: '刷新当前区域时保留已显示的海报');
      expect(tester.element(retained), same(element));
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('松开拖动后画布按惯性滑行，按下立即停止', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    await tester.runAsync(() async {
      final dir = p.dirname(fixture.app.configStore.configFilePath);
      final db = await databaseFactoryFfi.openDatabase(
        p.join(dir, 'test_catalog.db'),
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        await db.transaction((txn) async {
          await txn.execute("""WITH RECURSIVE sequence(n) AS (
            VALUES(1) UNION ALL SELECT n+1 FROM sequence WHERE n<180
          )
          INSERT INTO works(id,media_type,tmdb_id,identity_key,title,
            original_title,overview,metadata_json,metadata_language,metadata_fetched_at)
          SELECT 10000+n, CASE WHEN n%5=0 THEN 'tv' ELSE 'movie' END, 10000+n,
            'tmdb:'||(CASE WHEN n%5=0 THEN 'tv:' ELSE 'movie:' END)||(10000+n),
            'Wall title '||n, '', '', '{}', 'en', 0 FROM sequence""");
          await txn.execute(
            """INSERT INTO resources(root_id,relative_path,path_key,
            parent_path,name,media_kind,last_seen_generation,work_id,binding_origin,created_at)
          SELECT (SELECT min(id) FROM catalog_roots),identity_key,identity_key,
            '',title,'video',1,id,'manual',0 FROM works WHERE id>10000""",
          );
        });
      } finally {
        await db.close();
      }
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationGraphPage(
            catalog: catalog,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    final artwork = find.byType(FilmGraphCover);
    await pumpUntil(
      tester,
      () => artwork.evaluate().isNotEmpty,
      reason: '首屏读取到作品',
    );
    final cardElement = artwork.evaluate().firstWhere((element) {
      final box = element.renderObject! as RenderBox;
      final center = box.localToGlobal(box.size.center(Offset.zero));
      return const Rect.fromLTWH(320, 220, 640, 400).contains(center);
    });
    final cardPositioned = find
        .ancestor(
          of: find.byElementPredicate((element) => element == cardElement),
          matching: find.byWidgetPredicate(
            (widget) => widget is Positioned && widget.key is ValueKey<String>,
          ),
        )
        .first;
    final cardKey =
        (tester.widget<Positioned>(cardPositioned).key! as ValueKey<String>)
            .value;
    final card = find.byKey(ValueKey(cardKey));
    final start = tester.getCenter(card);
    var time = const Duration(seconds: 1);
    final pointer = TestPointer(1, ui.PointerDeviceKind.mouse);
    tester.binding.handlePointerEvent(pointer.down(start, timeStamp: time));
    for (var step = 0; step < 5; step++) {
      time += const Duration(milliseconds: 16);
      tester.binding.handlePointerEvent(
        pointer.move(start + Offset(-36.0 * (step + 1), 0), timeStamp: time),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    final released = tester.getCenter(card);
    expect(released.dx, lessThan(start.dx - 100), reason: '拖动阶段应实际移动画布');
    time += const Duration(milliseconds: 16);
    tester.binding.handlePointerEvent(pointer.up(timeStamp: time));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final coasted = tester.getCenter(card);
    expect(coasted.dx, lessThan(released.dx - 2), reason: '松手后应继续向拖动方向滑行');

    final hold = TestPointer(2, ui.PointerDeviceKind.mouse);
    tester.binding.handlePointerEvent(
      hold.down(coasted, timeStamp: time + const Duration(milliseconds: 200)),
    );
    await tester.pump();
    final stopped = tester.getCenter(card);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      (tester.getCenter(card) - stopped).distance,
      lessThan(1),
      reason: '再次按下应立即停止惯性',
    );
    tester.binding.handlePointerEvent(
      hold.up(timeStamp: time + const Duration(milliseconds: 420)),
    );
    await tester.pump();

    // 停手超过 80 ms 再松开不产生惯性。
    final staleStart = tester.getCenter(card);
    final stale = TestPointer(3, ui.PointerDeviceKind.mouse);
    var staleTime = time + const Duration(milliseconds: 900);
    tester.binding.handlePointerEvent(
      stale.down(staleStart, timeStamp: staleTime),
    );
    staleTime += const Duration(milliseconds: 16);
    tester.binding.handlePointerEvent(
      stale.move(staleStart + const Offset(-48, 0), timeStamp: staleTime),
    );
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 140));
    staleTime += const Duration(milliseconds: 140);
    tester.binding.handlePointerEvent(stale.up(timeStamp: staleTime));
    await tester.pump();
    final staleReleased = tester.getCenter(card);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      (tester.getCenter(card) - staleReleased).distance,
      lessThan(1),
      reason: '松手前已停住，不应继续滑行',
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('未悬停且未选中的封面保持压暗，悬停后恢复亮度', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationGraphPage(
            catalog: catalog,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => find.byType(FilmGraphCover).evaluate().isNotEmpty,
      reason: '首屏读取到作品',
    );
    await pumpUntil(
      tester,
      () => find.byKey(const Key('film-graph-landing')).evaluate().isEmpty,
      reason: '入场上浮完成',
    );
    await tester.pump(const Duration(milliseconds: 400));

    final card = find
        .byWidgetPredicate(
          (widget) => widget is Positioned && widget.key is ValueKey<String>,
        )
        .first;
    final cover = find.descendant(
      of: card,
      matching: find.byType(FilmGraphCover),
    );
    double dim() => tester.widget<FilmGraphCover>(cover).dim;
    expect(dim(), closeTo(.42, .01), reason: '默认状态保持压暗');
    Rect coverRect(Element element) {
      final box = element.renderObject! as RenderBox;
      return MatrixUtils.transformRect(
        box.getTransformTo(null),
        Offset.zero & box.size,
      );
    }

    final cardRects = [
      for (final element in find.byType(FilmGraphCover).evaluate())
        coverRect(element),
    ];

    final center = tester.getCenter(card);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: center);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await mouse.moveTo(center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(
      find.descendant(of: cover, matching: find.byType(Opacity)),
      findsNothing,
      reason: '悬停交叉淡入不创建移动透明层',
    );
    final afterRects = [
      for (final element in find.byType(FilmGraphCover).evaluate())
        coverRect(element),
    ];
    expect(afterRects.length, cardRects.length);
    for (var i = 0; i < cardRects.length; i++) {
      expect(afterRects[i], cardRects[i], reason: '悬停不影响其他封面位置');
    }
    await tester.pump(const Duration(milliseconds: 160));
    expect(dim(), closeTo(0, .02), reason: '悬停后恢复常规亮度');

    await mouse.moveTo(const Offset(24, 800));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    expect(dim(), closeTo(.42, .01), reason: '移出后重新压暗');

    await mouse.moveTo(center);
    await mouse.down(center);
    await tester.pump();
    await mouse.moveBy(const Offset(6, 0));
    await tester.pump(const Duration(milliseconds: 200));
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 2500));
    expect(
      tester
          .widgetList<FilmGraphCover>(find.byType(FilmGraphCover))
          .every((cover) => cover.dim > .3),
      isTrue,
      reason: '拖动画布后不保留按下的悬停高亮',
    );

    // 让徽标查询与数据库事务在真实时间里收尾，避免残留计时器。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 220)),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('图谱搜索展开输入框并定位当前墙面匹配作品', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationGraphPage(
            catalog: catalog,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => find.byType(FilmGraphCover).evaluate().isNotEmpty,
      reason: '首屏读取到作品',
    );
    await tester.tap(find.byTooltip('搜索库内作品'));
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), fixture.first.title);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await pumpUntil(
      tester,
      () => tester
          .widgetList<FilmGraphCover>(find.byType(FilmGraphCover))
          .any((cover) => cover.dim < .1),
      reason: '搜索后定位到匹配作品',
    );
    expect(find.byTooltip('定位所选作品'), findsOneWidget);
    expect(find.byTooltip('上一个结果'), findsOneWidget);
    expect(find.byTooltip('下一个结果'), findsOneWidget);
    expect(find.text('1/1'), findsOneWidget);
    final lit = find
        .byWidgetPredicate(
          (widget) => widget is FilmGraphCover && widget.dim < .1,
        )
        .first;
    expect(
      (tester.getCenter(lit) -
              tester.getRect(find.byType(FilmRelationGraphPage)).center)
          .distance,
      lessThan(160),
      reason: '搜索结果自动进入视觉中心',
    );
    final selectedPath = tester.widget<FilmGraphCover>(lit).path;
    final beforeCancel = tester.getCenter(lit);
    final pageRect = tester.getRect(find.byType(FilmRelationGraphPage));
    final cardRects = [
      for (final element in find.byType(FilmGraphCover).evaluate())
        () {
          final box = element.renderObject! as RenderBox;
          return box.localToGlobal(Offset.zero) & box.size;
        }(),
    ];
    Offset? blank;
    for (var y = 100.0; y < pageRect.height - 100; y += 12) {
      for (var x = 80.0; x < pageRect.width - 80; x += 12) {
        final point = Offset(x, y);
        if (!cardRects.any((rect) => rect.contains(point))) {
          blank = point;
          break;
        }
      }
      if (blank != null) break;
    }
    expect(blank, isNotNull, reason: '找到可点击的墙面空白处');
    await tester.tapAt(blank!);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('定位所选作品'), findsNothing, reason: '点击空白取消自动选中');
    final sameCard = find
        .byWidgetPredicate(
          (widget) => widget is FilmGraphCover && widget.path == selectedPath,
        )
        .first;
    expect(
      (tester.getCenter(sameCard) - beforeCancel).distance,
      lessThan(2),
      reason: '取消选中后保留搜索视角',
    );

    await tester.tap(find.byTooltip('搜索库内作品'));
    await tester.pump(const Duration(milliseconds: 260));
    await tester.enterText(find.byType(TextField), 'Feature');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await pumpUntil(
      tester,
      () => find.text('1/3').evaluate().isNotEmpty,
      reason: '多结果搜索显示 1/N',
    );
    await tester.tap(find.byTooltip('下一个结果'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('2/3'), findsOneWidget);

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 220)),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('系列入口、排序及管理操作提供四语文案', () {
    const labels = {
      '查看系列': ['查看系列', '查看系列', 'シリーズを表示', 'View series'],
      '发行顺序': ['发行顺序', '發行順序', '公開順', 'Release order'],
      '管理作品关联': ['管理作品关联', '管理作品關聯', '作品の関連付けを管理', 'Manage work relationships'],
      '添加关联': ['添加关联', '新增關聯', '関連付けを追加', 'Add relationship'],
      '查看关联来源': ['查看关联来源', '查看關聯來源', '関連付けの出典を表示', 'View relationship source'],
      '恢复自动成员': ['恢复自动成员', '還原自動成員', '自動メンバーを復元', 'Restore automatic member'],
    };
    for (final language in AppLanguage.values) {
      final text = AppLocalizations(language).text;
      for (final entry in labels.entries) {
        expect(text(entry.key), entry.value[language.index]);
      }
    }
  });

  testWidgets('主库设置提供 Bangumi 下载入口，安装前来源保持关闭', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    final discovery = FilmRelationDiscovery(
      store: catalog.store,
      providers: [
        BangumiFilmRelationProvider.managed(
          Directory(
            p.join(catalog.images.directory.path, 'bangumi-test-index'),
          ),
        ),
      ],
      isBusy: () async => false,
      activeSources: () => {'local:series'},
    );
    final settingsCatalog = FilmCatalogController(
      store: catalog.store,
      tmdb: catalog.tmdb,
      images: catalog.images,
      sourceFor: catalog.sourceFor,
      ownedRelationDiscovery: discovery,
      ownsResources: false,
    );
    addTearDown(settingsCatalog.close);
    await tester.runAsync(discovery.start);
    expect(discovery.canInstallBangumi, isTrue);
    expect(discovery.providerEnabled('bangumi'), isFalse);
    expect(discovery.bangumiVersion, isNull);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: FilmLibraryManagePage(
                catalog: settingsCatalog,
                embedded: true,
              ),
            ),
          ),
        ),
      ),
    );
    final download = find.text('下载 Bangumi 关系数据');
    await pumpUntil(
      tester,
      () => download.evaluate().isNotEmpty,
      reason: '主库创建的发现服务接入 Bangumi 的真实设置入口',
    );
    await tester.ensureVisible(download);
    await tester.pumpAndSettle();
    expect(download.hitTestable(), findsOneWidget);
    final panel = find.byKey(const Key('film-relation-task-progress-panel'));
    expect(tester.widget(panel), isA<SettingsProgressPanel>());
    expect(
      find.ancestor(
        of: panel,
        matching: find.widgetWithText(SettingsGroupCard, '作品关联'),
      ),
      findsOneWidget,
    );
    for (final label in ['作品关联任务进度', '下载 Bangumi 关系数据', '查看待确认', '作品关联数据源许可']) {
      expect(
        find.descendant(of: panel, matching: find.text(label)),
        findsOneWidget,
      );
    }
    expect(
      find.descendant(of: panel, matching: find.byType(SwitchListTile)),
      findsNothing,
    );
    final source = find.ancestor(
      of: find.text('Bangumi'),
      matching: find.byWidgetPredicate((widget) => widget is SwitchListTile),
    );
    final toggle = tester.widget<SwitchListTile>(source);
    expect(toggle.value, isFalse);
    expect(toggle.onChanged, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('已有合集、直接关联和设置待确认入口可打开', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    final store = catalog.store;
    final anchor = fixture.first;
    final target = fixture.television;
    final unrelated = fixture.third;
    FilmDiscoveryLookup lookup(FilmWork work) =>
        (type: work.type, id: work.tmdbId);
    await tester.runAsync(() async {
      final now = DateTime.now();
      await store.enqueueFilmDiscovery(identities: {anchor.identity}, now: now);
      final job = (await store.dueFilmDiscovery(now)).single;
      await store.commitFilmDiscovery(
        provider: 'wikidata',
        jobs: {job: lookup(anchor)},
        result: FilmDiscoveryResult(
          mappings: {
            for (final (work, qid) in [
              (anchor, 'Q1'),
              (target, 'Q2'),
              (unrelated, 'Q3'),
            ])
              lookup(work): [
                (
                  lookup: lookup(work),
                  externalId: qid,
                  verified: true,
                  year: null,
                ),
              ],
          },
          entities: [
            (
              id: 'Q1',
              revision: 1,
              seriesLabel: null,
              labels: const {},
              claims: [
                (
                  id: 'Q1-spin',
                  fact: FilmDiscoveryFact.spinOff,
                  target: 'Q2',
                  property: 'P2512',
                  rank: 'normal',
                  qualified: false,
                  reference: null,
                ),
                (
                  id: 'Q1-sequence',
                  fact: FilmDiscoveryFact.sequence,
                  target: 'Q3',
                  property: 'P156',
                  rank: 'normal',
                  qualified: false,
                  reference: null,
                ),
              ],
            ),
          ],
          hits: {lookup(anchor)},
        ),
        now: now,
        cancelled: () => false,
      );
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (context) => Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    FilmRelationShelf(
                      catalog: catalog,
                      work: anchor,
                      onOpen: (_, _) {},
                      onShowAll: (series) => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => FilmSeriesPage(
                            catalog: catalog,
                            work: anchor,
                            initialSeries: series,
                            directOnly: series == null,
                            onOpenItem: (_) async {},
                          ),
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => showFilmRelationDialog(
                        context,
                        catalog: catalog,
                        work: anchor,
                      ),
                      child: const Text('Open management'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => find.text('查看关联').hitTestable().evaluate().isNotEmpty,
      reason: '直接关联入口可操作',
    );
    expect(find.byType(FilmShelf), findsNWidgets(2));
    expect(find.text(target.title), findsOneWidget);
    await tester.ensureVisible(find.text('Open management'));
    await tester.tap(find.text('Open management'));
    await pumpUntil(
      tester,
      () => find.text('待确认关联').evaluate().isNotEmpty,
      reason: '管理弹窗载入候选',
    );
    expect(
      find.byKey(ValueKey(('candidate', unrelated.identity))),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await pumpUntil(
      tester,
      () => find.text('Open management').hitTestable().evaluate().isNotEmpty,
      reason: '管理弹窗已经关闭',
    );
    await tester.ensureVisible(find.text('查看关联'));
    await tester.tap(find.text('查看关联'));
    await pumpUntil(
      tester,
      () => find.byType(FilmSeriesPage).evaluate().isNotEmpty,
      reason: '进入直接关联橱窗',
    );
    expect(
      tester.widget<FilmSeriesPage>(find.byType(FilmSeriesPage)).directOnly,
      isTrue,
    );
    await pumpUntil(
      tester,
      () => find
          .descendant(
            of: find.byType(FilmSeriesPage),
            matching: find.text(target.title),
          )
          .evaluate()
          .isNotEmpty,
      reason: '直接关联橱窗显示自动发现的作品',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    final discovery = FilmRelationDiscovery(
      store: store,
      providers: [WikidataFilmRelationProvider(version: 'test')],
      isBusy: () async => false,
      activeSources: () => {'local:series'},
    );
    final settingsCatalog = FilmCatalogController(
      store: store,
      tmdb: catalog.tmdb,
      images: catalog.images,
      sourceFor: catalog.sourceFor,
      ownedRelationDiscovery: discovery,
      ownsResources: false,
    );
    addTearDown(settingsCatalog.close);
    await tester.runAsync(discovery.start);
    expect(discovery.enabled, isFalse);
    expect(discovery.progress.candidates, 1);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: FilmLibraryManagePage(
                catalog: settingsCatalog,
                embedded: true,
              ),
            ),
          ),
        ),
      ),
    );
    final review = find.byKey(const Key('film-relation-review'));
    await tester.ensureVisible(review);
    await tester.tap(review);
    final label = find.text('${anchor.title} (${anchor.year})');
    await pumpUntil(
      tester,
      () => label.hitTestable().evaluate().isNotEmpty,
      reason: '待确认列表显示两部作品',
    );
    expect(find.text('${unrelated.title} (${unrelated.year})'), findsOneWidget);
    final populatedHeight = tester
        .getSize(
          find
              .ancestor(of: label, matching: find.byType(DirectoryScrollView))
              .first,
        )
        .height;
    await tester.tap(label);
    await tester.pump();
    expect(find.text('管理作品关联'), findsOneWidget);
    final candidate = find.byKey(ValueKey(('candidate', unrelated.identity)));
    await pumpUntil(
      tester,
      () => candidate.hitTestable().evaluate().isNotEmpty,
      reason: '打开弹窗后定位到对应候选',
    );
    await tester.tap(
      find.descendant(of: candidate, matching: find.byType(IconButton)),
    );
    await pumpUntil(
      tester,
      () => find.text('忽略候选').hitTestable().evaluate().isNotEmpty,
      reason: '候选菜单可操作',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('忽略候选'));
    final save = find.widgetWithText(FilledButton, '保存关联');
    await pumpUntil(
      tester,
      () => tester.widget<FilledButton>(save).onPressed != null,
      reason: '忽略候选加入草稿',
    );
    await tester.pumpAndSettle();
    await tester.tap(save);
    await pumpUntil(
      tester,
      () =>
          find.text('暂无待确认结果').evaluate().isNotEmpty &&
          discovery.progress.candidates == 0,
      reason: '保存处理结果后同步更新列表与计数',
    );
    final emptyReview = find.widgetWithText(ImmersiveEmptyState, '暂无待确认结果');
    expect(emptyReview, findsOneWidget);
    final emptyContent = find.ancestor(
      of: emptyReview,
      matching: find.byType(DirectoryScrollView),
    );
    expect(
      tester.getSize(emptyContent.first).height,
      lessThan(populatedHeight),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('身份候选显示各自的分季封面、名称和年份', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    final work = fixture.television;
    final store = catalog.store;
    final lookup = (type: work.type, id: work.tmdbId);
    final discovery = FilmRelationDiscovery(
      store: store,
      providers: [WikidataFilmRelationProvider(version: 'test')],
      isBusy: () async => false,
      activeSources: () => {'local:series'},
    );
    final tmdb = _IdentitySeasonTmdb();
    final controller = FilmCatalogController(
      store: store,
      tmdb: tmdb,
      images: catalog.images,
      sourceFor: catalog.sourceFor,
      ownedRelationDiscovery: discovery,
      ownsResources: false,
    );
    addTearDown(tmdb.close);
    addTearDown(controller.close);
    await tester.runAsync(() async {
      final now = DateTime.now();
      await store.enqueueFilmDiscovery(identities: {work.identity}, now: now);
      final job = (await store.dueFilmDiscovery(now)).single;
      await store.commitFilmDiscovery(
        provider: 'wikidata',
        jobs: {job: lookup},
        result: FilmDiscoveryResult(
          mappings: {
            lookup: [
              for (final id in ['Q1', 'Q2', 'Q3'])
                (lookup: lookup, externalId: id, verified: false, year: 2007),
            ],
          },
          entities: [
            for (final (id, name) in [
              ('Q1', 'Ef: A Tale of Memories'),
              ('Q2', 'Ef: A Tale of Melodies'),
              ('Q3', 'Another version'),
            ])
              (
                id: id,
                revision: 1,
                seriesLabel: null,
                labels: {'en': name},
                claims: const [],
              ),
          ],
          hits: const {},
        ),
        now: now,
        cancelled: () => false,
      );
      for (final poster in [
        '/fixture-backdrop.png',
        '/second-fixture-backdrop.png',
      ]) {
        String imagePath(String target) => p.join(
          catalog.images.directory.path,
          '${FilmCatalogImageCache.cacheKey(poster, target)}.img',
        );
        await File(imagePath('original')).copy(imagePath('w342'));
      }
      await store.setFilmDiscoveryEnabled(true);
      await discovery.start();
    });
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showFilmRelationDialog(
                  context,
                  catalog: controller,
                  work: work,
                  reviewTarget: work.identity,
                ),
                child: const Text('Open identities'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open identities'));
    final refresh = find.text('补齐候选资料');
    await pumpUntil(
      tester,
      () => refresh.hitTestable().evaluate().isNotEmpty,
      reason: '候选弹窗提供手动补齐入口',
    );
    expect(find.text('2008 · Wikidata · Q2'), findsNothing);
    await tester.tap(refresh);
    await pumpUntil(
      tester,
      () => find.text('2008 · Wikidata · Q2').evaluate().isNotEmpty,
      reason: '唯一分季名称匹配将第二期的年份校正为 2008',
    );
    FilmArtwork artworkFor(String id) => tester.widget<FilmArtwork>(
      find.descendant(
        of: find.byKey(ValueKey(('identity-candidate', id))),
        matching: find.byType(FilmArtwork),
      ),
    );
    expect(find.text('Ef: A Tale of Memories'), findsOneWidget);
    expect(find.text('Ef: A Tale of Melodies'), findsOneWidget);
    expect(artworkFor('Q1').path, '/fixture-backdrop.png');
    expect(artworkFor('Q2').path, '/second-fixture-backdrop.png');
    expect(artworkFor('Q3').path, isNull);
    expect(tmdb.requestCount, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('电影末尾显示合集，进入系列保存顺序并返回同一详情', (tester) async {
    final fixture = await _fixture(tester, extraMovies: true);
    final catalog = await tester.runAsync(fixture.app.getFilmCatalog);
    final a = fixture.first;
    final capture = GlobalKey();
    final c = fixture.extra.last;
    MediaLibraryItem? played;
    await tester.runAsync(
      () => catalog!.store.setPreference('show_poster_content_count', true),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(padding: const EdgeInsets.only(top: 40)),
            child: RepaintBoundary(key: capture, child: child),
          ),
          home: FilmDetailPage(
            catalog: catalog!,
            workId: a.id,
            onOpenItem: (item) async {
              played = item;
            },
          ),
        ),
      ),
    );
    final shelf = find.descendant(
      of: find.byKey(const Key('film-detail-relations'), skipOffstage: false),
      matching: find.byType(FilmShelf, skipOffstage: false),
    );
    await pumpUntil(
      tester,
      () => shelf.evaluate().isNotEmpty,
      reason: '骨架结束后显示系列海报栏',
    );
    expect(tester.widget<FilmShelf>(shelf).count, 4);
    final artwork = find.descendant(
      of: shelf,
      matching: find.byType(FilmArtwork, skipOffstage: false),
      skipOffstage: false,
    );
    expect(artwork, findsNWidgets(4));
    final posterRegions = find.ancestor(
      of: artwork,
      matching: find.byType(SkeletonRegion, skipOffstage: false),
    );
    final paintedPosterSkeletons = find.descendant(
      of: posterRegions,
      matching: find.byElementPredicate((element) {
        if (element.widget is! CinematicSkeleton) return false;
        var embeddedArtwork = false;
        element.visitAncestorElements((ancestor) {
          embeddedArtwork = ancestor.widget is FilmArtwork;
          return !embeddedArtwork;
        });
        return !embeddedArtwork;
      }, skipOffstage: false),
      skipOffstage: false,
    );
    expect(paintedPosterSkeletons, findsNWidgets(4));
    final browse = find.text('查看系列', skipOffstage: false);
    final mask = find.ancestor(
      of: browse,
      matching: find.byWidgetPredicate(
        (widget) => widget is IgnorePointer && widget.ignoring,
        skipOffstage: false,
      ),
    );
    expect(mask, findsWidgets);
    await tester.ensureVisible(browse);
    await tester.pump();
    final skeletonButtonRect = tester.getRect(browse);
    await pumpUntil(
      tester,
      () => browse.hitTestable().evaluate().isNotEmpty,
      reason: '系列入口随骨架退场后才可操作',
    );
    expect(tester.getRect(browse), skeletonButtonRect);
    expect(paintedPosterSkeletons, findsNothing);
    expect(artwork, findsNWidgets(4));
    expect(
      find.descendant(of: shelf, matching: find.text(a.title)),
      findsNothing,
    );
    expect(find.textContaining('0项内容'), findsNothing);
    expect(find.textContaining('1项内容'), findsNWidgets(4));
    final oldDetail = tester.state(find.byType(FilmDetailPage));
    final viewport = Scrollable.of(tester.element(shelf));
    final offset = viewport.position.pixels;
    expect(offset, greaterThan(0));
    await tester.pumpAndSettle();
    final backdrop = find.byKey(const Key('film-detail-backdrop'));
    await pumpUntil(
      tester,
      () => find
          .descendant(of: backdrop, matching: find.byType(RawImage))
          .evaluate()
          .isNotEmpty,
      reason: '确认原详情背景已绘制',
    );
    await tester.pumpAndSettle();
    final adaptiveBackdrop = find.descendant(
      of: backdrop,
      matching: find.byType(AdaptiveFilmBackdrop),
    );
    final backdropState = tester.state(adaptiveBackdrop);
    Future<List<int>> backdropPixels() async =>
        (await tester.runAsync(() async {
          final boundary =
              capture.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final layer = boundary.debugLayer! as OffsetLayer;
          final image = await layer.toImage(
            const Rect.fromLTWH(1110, 600, 20, 10),
          );
          final pixels = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!.buffer.asUint8List().toList();
          image.dispose();
          return pixels;
        }))!;
    final before = await backdropPixels();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    await tester.tap(browse);
    await tester.pump();
    final page = find.byType(FilmRelationGraphPage);
    expect(page, findsNothing);
    await pumpUntil(
      tester,
      () => page.evaluate().isNotEmpty,
      reason: '轻壳结束后进入图谱',
    );
    expect(find.byType(FilmSeriesPage), findsNothing);
    expect(find.byType(FilmFeaturedPage), findsNothing);
    expect(find.byType(FilmFeaturedShowcase), findsNothing);
    expect(tester.getRect(page), const Rect.fromLTWH(0, 0, 1280, 850));

    Finder poster(FilmWork work) => find.byKey(ValueKey(work.identity));
    await pumpUntil(
      tester,
      () => poster(a).evaluate().isNotEmpty,
      reason: '图谱首帧中包含入口影片',
    );
    final start = tester.getCenter(poster(a));
    expect(start.dx, inInclusiveRange(320, 960));
    expect(start.dy, inInclusiveRange(180, 650));
    final landing = find.byKey(const Key('film-graph-landing'));
    expect(landing, findsOneWidget);
    await pumpUntil(
      tester,
      () => landing.evaluate().isEmpty,
      reason: '目标海报就位后完成缩入过渡',
    );
    expect(
      tester.getRect(poster(a)).width,
      greaterThan(filmGraphPosterSize.width * .9),
    );
    // 卡片内容直接随镜头绘制，不再保留会被像素吸附的合成层。
    await tester.pump(const Duration(milliseconds: 400));
    final card = find.byKey(ValueKey(a.identity));
    var cardLayers = 0;
    void visitCard(RenderObject node) {
      if (node is RenderRepaintBoundary ||
          node is RenderOpacity && node.alwaysNeedsCompositing) {
        cardLayers++;
      }
      node.visitChildren(visitCard);
    }

    visitCard(tester.element(card).renderObject!);
    expect(cardLayers, 0, reason: '海报卡片不保留独立合成层');
    expect(
      find.ancestor(
        of: find.descendant(
          of: card,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is FilmGraphTitleTexture && widget.title == a.title,
          ),
        ),
        matching: find.byType(AnimatedScale),
      ),
      findsNothing,
      reason: '悬停缩放只作用于封面，标题保持静止',
    );
    expect(find.byTooltip('下一段海报墙'), findsNothing);
    final graphBackdrop = find.descendant(
      of: page,
      matching: find.byType(FilmDetailBackdrop),
    );
    expect(
      tester.widget<FilmDetailBackdrop>(graphBackdrop).path,
      a.backdropPath,
    );
    expect(
      tester.widget<FilmDetailBackdrop>(graphBackdrop).initialFrame,
      isNotNull,
    );
    expect(find.byTooltip('搜索库内作品'), findsOneWidget);
    expect(
      tester.getTopLeft(find.byTooltip('搜索库内作品')).dy,
      greaterThanOrEqualTo(40),
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is FilmGraphTitleTexture &&
            widget.title == 'Test Collection' &&
            widget.maxLines == 1,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: page,
        matching: find.byKey(const Key('film-detail-back')),
      ),
      findsOneWidget,
    );
    final hiddenSearch = find.byType(TextField);
    expect(hiddenSearch, findsOneWidget);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: hiddenSearch,
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      0,
    );
    await tester.tap(find.byTooltip('搜索库内作品'));
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget);
    await tester.tapAt(const Offset(40, 300));
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byType(TextField),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      0,
    );
    expect(poster(c), findsOneWidget);
    expect(poster(fixture.television), findsOneWidget);
    final folderLabel = find.byWidgetPredicate(
      (widget) =>
          widget is FilmGraphTitleTexture &&
          widget.title == 'Test Collection' &&
          widget.maxLines == 1,
    );
    final folder = find.ancestor(
      of: folderLabel,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey<(String, String)> &&
            (widget.key! as ValueKey<(String, String)>).value.$1 ==
                'film-graph-folder',
      ),
    );
    expect(
      tester.getRect(folder).contains(tester.getCenter(poster(a))),
      isTrue,
    );
    expect(
      tester
          .getRect(folder)
          .contains(tester.getCenter(poster(fixture.television))),
      isFalse,
    );
    final canvasPan = await tester.startGesture(
      tester.getCenter(poster(a)),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await canvasPan.moveBy(const Offset(0, 2100));
    await tester.pump();
    final overshoot = tester.getCenter(poster(a));
    await canvasPan.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    final recovering = tester.getCenter(poster(a));
    expect(recovering.dy, lessThan(overshoot.dy));
    await tester.pump(const Duration(milliseconds: 320));
    expect(tester.getRect(page).overlaps(tester.getRect(poster(a))), isTrue);
    await tester.tap(find.byTooltip('定位所选作品'));
    await tester.pump();
    final tv = fixture.television;
    final artworkElement = tester.element(poster(tv));
    final caption = find.descendant(
      of: find.descendant(
        of: page,
        matching: find.byKey(ValueKey(tv.identity)),
      ),
      matching: find.byWidgetPredicate(
        (widget) => widget is FilmGraphTitleTexture && widget.title == tv.title,
      ),
    );
    final delta = tester.getTopLeft(caption) - tester.getTopLeft(poster(tv));
    final anchor = tester.getCenter(poster(tv));
    final otherAnchor = tester.getCenter(poster(a));
    final drag = await tester.startGesture(
      anchor,
      kind: ui.PointerDeviceKind.mouse,
    );
    var moved = false;
    for (final offset in [
      const Offset(0, -22),
      const Offset(-45, -62),
      const Offset(36, -78),
      const Offset(-72, 32),
    ]) {
      await drag.moveTo(anchor + offset);
      await tester.pump(const Duration(milliseconds: 16));
      final cardDelta = tester.getCenter(poster(tv)) - anchor;
      final otherDelta = tester.getCenter(poster(a)) - otherAnchor;
      // 封面上拖动移动的是整页：两张封面的位移必须一致。
      expect(
        (cardDelta - otherDelta).distance,
        lessThan(.1),
        reason: '封面固定，拖动应平移整页',
      );
      if (cardDelta.distance > 1) moved = true;
      expect(tester.element(poster(tv)), same(artworkElement));
      expect(
        (tester.getTopLeft(caption) - tester.getTopLeft(poster(tv)) - delta)
            .distance,
        lessThan(.5),
      );
    }
    expect(moved, isTrue, reason: '在封面上拖动应平移画布');
    await drag.up();
    await tester.pump();
    final release = tester.getCenter(poster(tv)) - anchor;
    final otherRelease = tester.getCenter(poster(a)) - otherAnchor;
    expect((release - otherRelease).distance, lessThan(.1));
    for (var frame = 0; frame < 20; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.element(poster(tv)), same(artworkElement));
    }
    Future<List<String>> savedOrder() async => (await tester.runAsync(
      () => catalog.store.filmRelations(a.identity),
    ))!.savedOrder;
    expect(await savedOrder(), isEmpty);

    await tester.tapAt(
      tester.getCenter(poster(fixture.second)),
      kind: ui.PointerDeviceKind.mouse,
    );
    await tester.pump();
    Future<void> openGraphAction(String label) async {
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.text(label).hitTestable().evaluate().isNotEmpty,
        reason: '悬浮菜单提供 $label',
      );
      await tester.tap(find.text(label));
    }

    await openGraphAction('播放');
    await pumpUntil(tester, () => played != null, reason: '图谱复用原播放入口');
    expect(played!.name, 'Second Feature.mkv');

    final target = tester.getCenter(poster(fixture.second));
    await tester.tapAt(
      target,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await pumpUntil(
      tester,
      () => find.text('查看详情').evaluate().isNotEmpty,
      reason: '原作品菜单增加查看详情',
    );
    expect(find.text('编辑元数据…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 360));
    await tester.tap(find.text('查看详情'));
    await pumpUntil(
      tester,
      () => find
          .byType(FilmDetailPage)
          .evaluate()
          .any(
            (element) =>
                (element.widget as FilmDetailPage).workId == fixture.second.id,
          ),
      reason: '通过黑场挂载目标详情',
    );
    await tester.pump(const Duration(milliseconds: 360));
    final targetContext = tester.element(find.byType(FilmDetailPage));
    unawaited(Navigator.of(targetContext).maybePop());
    await pumpUntil(
      tester,
      () => landing.evaluate().isNotEmpty,
      reason: '返回先显示过渡覆盖层',
    );
    expect(find.byType(FilmDetailPage), findsOneWidget);
    await pumpUntil(
      tester,
      () => page.evaluate().isNotEmpty && landing.evaluate().isNotEmpty,
      reason: '海报墙在覆盖层下恢复',
    );
    await tester.pump();
    await pumpUntil(
      tester,
      () => find.byTooltip('更多操作').hitTestable().evaluate().isNotEmpty,
      reason: '详情返回后图谱恢复操作',
    );
    expect(page, findsOneWidget);
    expect(
      (tester.getCenter(poster(fixture.second)) - target).distance,
      lessThan(.01),
    );

    await tester.tapAt(
      tester.getCenter(poster(a)),
      kind: ui.PointerDeviceKind.mouse,
    );
    await tester.pump();
    await openGraphAction('管理作品关联');
    await pumpUntil(
      tester,
      () => find.text('编辑观看顺序').evaluate().isNotEmpty,
      reason: '管理弹窗提供独立观看顺序',
    );
    await tester.tap(find.text('编辑观看顺序'));
    await tester.pump(const Duration(milliseconds: 360));
    final ordering = find.widgetWithText(AlertDialog, '编辑观看顺序');
    final handles = find.descendant(
      of: ordering,
      matching: find.byType(SPReorderHandle),
    );
    expect(handles, findsNWidgets(5));
    await pumpUntil(
      tester,
      () => handles.last.hitTestable().evaluate().isNotEmpty,
      reason: '观看顺序弹窗的拖动手柄已可操作',
    );
    final orderStart = tester.getCenter(handles.last);
    final orderEnd = tester.getCenter(handles.first) - const Offset(0, 22);
    final orderDrag = await tester.startGesture(
      orderStart,
      kind: ui.PointerDeviceKind.mouse,
    );
    for (var step = 1; step <= 10; step++) {
      await orderDrag.moveTo(Offset.lerp(orderStart, orderEnd, step / 10)!);
      await tester.pump(const Duration(milliseconds: 32));
    }
    await tester.pump(const Duration(milliseconds: 140));
    await orderDrag.up();
    await tester.pump();
    final saveOrder = find.descendant(
      of: ordering,
      matching: find.widgetWithText(FilledButton, '保存'),
    );
    await pumpUntil(
      tester,
      () => tester.widget<FilledButton>(saveOrder).onPressed != null,
      reason: '拖动落位后可保存顺序',
    );
    await tester.tap(saveOrder);
    await pumpUntil(
      tester,
      () => find.text('恢复发行顺序').evaluate().isNotEmpty,
      reason: '独立保存完整观看顺序',
    );
    expect((await savedOrder()).first, c.identity);

    final memberMenu = find.byKey(
      ValueKey(('member-menu', fixture.second.identity)),
    );
    await tester.ensureVisible(memberMenu);
    await tester.tap(memberMenu);
    await pumpUntil(
      tester,
      () => find.text('查看关联来源').hitTestable().evaluate().isNotEmpty,
      reason: '系列成员菜单可操作',
    );
    await tester.tap(find.text('查看关联来源'));
    final sourceDialog = find.widgetWithText(AlertDialog, '查看关联来源');
    await pumpUntil(
      tester,
      () => sourceDialog.evaluate().isNotEmpty,
      reason: '来源弹窗已显示',
    );
    expect(
      find.descendant(of: sourceDialog, matching: find.text('TMDB 电影合集')),
      findsOneWidget,
    );
    await tester.tap(find.text('关闭'));
    await tester.pump(const Duration(milliseconds: 360));
    await tester.tap(find.text('恢复发行顺序'));
    await pumpUntil(
      tester,
      () => find.text('恢复发行顺序').evaluate().isEmpty,
      reason: '恢复发行顺序',
    );
    expect(await savedOrder(), isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 360));
    final first = tester.getCenter(poster(a));
    await tester.tapAt(first, kind: ui.PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 35));
    await tester.tapAt(first, kind: ui.PointerDeviceKind.mouse);
    await pumpUntil(
      tester,
      () => page.evaluate().isEmpty,
      reason: '从入口海报揭回原详情',
    );
    await pumpUntil(
      tester,
      () => find.byKey(const Key('film-graph-flight')).evaluate().isEmpty,
      reason: '原详情黑场淡出结束',
    );
    expect(tester.state(find.byType(FilmDetailPage)), same(oldDetail));
    expect(tester.state(adaptiveBackdrop), same(backdropState));
    expect(viewport.position.pixels, closeTo(offset, .5));
    expect(await backdropPixels(), before);
    await tester.runAsync(
      () =>
          catalog.store.setFilmRelationPreference('show_film_relations', false),
    );
    await tester.pump();
    expect(shelf, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('标题末尾全角右括号与统计光学对齐，西文括号维持常规字距', (tester) async {
    const full = '电影系列（合集）';
    const half = 'Film Collection (Series)';
    const font = 'Sarasa UI SC';
    await tester.runAsync(() async {
      final loader = FontLoader(font)
        ..addFont(
          rootBundle.load('assets/fonts/sarasa-ui-sc/SarasaUiSC-Regular.ttf'),
        );
      await loader.load();
    });
    for (final name in [full, half]) {
      final fixture = await _fixture(tester, collectionTitle: name);
      final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
      final group = (await tester.runAsync(
        () => catalog.store.filmRelations(fixture.third.identity),
      ))!.selectedSeries;
      final capture = GlobalKey();
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: fixture.app,
          child: MaterialApp(
            theme: AppTheme.dark(fontFamily: font),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(padding: const EdgeInsets.only(top: 40)),
              child: RepaintBoundary(key: capture, child: child),
            ),
            home: FilmSeriesPage(
              key: ValueKey(name),
              catalog: catalog,
              work: fixture.third,
              initialSeries: group,
              onOpenItem: (_) async {},
            ),
          ),
        ),
      );
      final heading = find.text(name);
      final summary = find.text('3 部作品 · 2010–2012');
      await pumpUntil(
        tester,
        () => heading.evaluate().isNotEmpty,
        reason: '显示系列标题',
      );
      await tester.pumpAndSettle();
      final headingRect = tester.getRect(heading);
      final summaryRect = tester.getRect(summary);
      if (name == half) {
        expect(headingRect.right, closeTo(summaryRect.right, .2));
      } else {
        final halfEm = tester.widget<Text>(heading).style!.fontSize! / 2;
        expect(headingRect.right - summaryRect.right, closeTo(halfEm, .2));
        final difference = (await tester.runAsync(() async {
          final boundary =
              capture.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final layer = boundary.debugLayer! as OffsetLayer;
          Future<int> rightmostInk(Rect rect) async {
            final frame = await layer.toImage(
              Rect.fromLTRB(
                rect.left.floorToDouble(),
                rect.top.floorToDouble(),
                rect.right.ceilToDouble(),
                rect.bottom.ceilToDouble(),
              ),
            );
            final data = (await frame.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            var edge = 0;
            for (var y = 0; y < frame.height; y++) {
              for (var x = edge; x < frame.width; x++) {
                final index = 4 * (y * frame.width + x);
                if (data.getUint8(index) > 165 &&
                    data.getUint8(index + 1) > 155) {
                  edge = x;
                }
              }
            }
            frame.dispose();
            return rect.left.floor() + edge;
          }

          return (await rightmostInk(headingRect) -
                  await rightmostInk(summaryRect))
              .abs();
        }))!;
        expect(difference, lessThanOrEqualTo(5));
        debugPrint(
          'CJK series heading: visible right-edge difference $difference px.',
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('窄窗拖至边缘会滚动，指针取消不写入顺序', (tester) async {
    final fixture = await _fixture(tester, extraMovies: true);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    tester.view.physicalSize = const Size(750, 1000);
    tester.view.devicePixelRatio = 1.25;
    final snapshot = (await tester.runAsync(
      () => catalog.store.filmRelations(fixture.third.identity),
    ))!;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          home: FilmSeriesPage(
            catalog: catalog,
            work: fixture.third,
            initialSeries: snapshot.selectedSeries,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    final rail = find.byType(ReorderableList);
    await pumpUntil(
      tester,
      () => rail.evaluate().isNotEmpty,
      reason: '窄窗关联系列可重排',
    );
    final controller = tester.widget<ReorderableList>(rail).controller!;
    expect(controller.position.maxScrollExtent, greaterThan(0));
    final first = find.byKey(
      ValueKey<Object>(('featured-poster', fixture.first.identity)),
    );
    final start = tester.getCenter(first);
    final drag = await tester.startGesture(
      start,
      kind: ui.PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(25, 0));
    await tester.pump();
    await drag.moveTo(Offset(tester.getRect(rail).right - 4, start.dy));
    for (var frame = 0; frame < 22; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(controller.offset, greaterThan(12));
    await drag.cancel();
    await tester.pump(const Duration(milliseconds: 32));
    final stopped = controller.offset;
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.offset, closeTo(stopped, .5));
    final after = (await tester.runAsync(
      () => catalog.store.filmRelations(fixture.third.identity),
    ))!;
    expect(after.savedOrder, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('剧集没有关联时收起，管理保存第一条关系后显示', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    tester.view.physicalSize = const Size(960, 1200);
    tester.view.devicePixelRatio = 1.25;
    final tv = fixture.television;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: fixture.app,
        child: MaterialApp(
          home: FilmDetailPage(
            catalog: catalog,
            workId: tv.id,
            initialWork: tv,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    final detail = find.byType(FilmDetailPage);
    final section = find.byKey(
      const Key('film-detail-relations'),
      skipOffstage: false,
    );
    final shelf = find.descendant(
      of: section,
      matching: find.byType(FilmShelf, skipOffstage: false),
    );
    await pumpUntil(
      tester,
      () => section.evaluate().isNotEmpty,
      reason: '剧集详情成功加载',
    );
    await tester.pump(const Duration(seconds: 1));
    expect(shelf, findsNothing);

    showFilmRelationDialog(tester.element(detail), catalog: catalog, work: tv);
    await pumpUntil(
      tester,
      () => find.byType(TextField).evaluate().isNotEmpty,
      reason: '管理弹窗完成本地加载',
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.widgetWithText(ImmersiveEmptyState, '尚未加入系列'), findsOneWidget);
    expect(find.widgetWithText(ImmersiveEmptyState, '暂无作品关联'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('系列成员')).dy,
      greaterThan(tester.getTopLeft(find.text('添加关联')).dy),
    );
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    await tester.pumpAndSettle();
    final managementContent = find.ancestor(
      of: find.byType(TextField),
      matching: find.byType(DirectoryScrollView),
    );
    expect(tester.getSize(managementContent.first).height, lessThan(850 * .68));
    expect(
      tester.getTopLeft(find.text('系列成员')).dy,
      tester.getTopLeft(find.text('添加关联')).dy,
    );
    await tester.enterText(find.byType(TextField), 'no matching title');
    await pumpUntil(
      tester,
      () => find
          .widgetWithText(ImmersiveEmptyState, '没有匹配结果')
          .evaluate()
          .isNotEmpty,
      reason: '检索无结果时使用共享空状态',
    );
    await tester.enterText(find.byType(TextField), fixture.second.title);
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await pumpUntil(
      tester,
      () => find
          .widgetWithText(ListTile, fixture.second.title)
          .evaluate()
          .isNotEmpty,
      reason: '检索到库内电影',
    );
    final result = find.byKey(
      ValueKey(('result-card', fixture.second.identity)),
    );
    expect(
      find.descendant(of: result, matching: find.byType(FilmArtwork)),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(ListTile, fixture.second.title));
    await tester.pump();
    expect(
      find.descendant(of: result, matching: find.text('关系类型')),
      findsOneWidget,
    );
    final addToDraft = find.text('加入草稿');
    await tester.ensureVisible(addToDraft);
    await tester.tap(addToDraft);
    await tester.pump();
    expect(find.textContaining('待保存'), findsOneWidget);
    await tester.tap(find.text('保存关联'));
    await pumpUntil(
      tester,
      () => shelf.evaluate().isNotEmpty,
      reason: '保存后更新剧集末尾关联栏',
    );
    expect(tester.widget<FilmShelf>(shelf).title, '关联作品');
    expect(tester.widget<FilmShelf>(shelf).count, 1);
    expect(
      find.descendant(
        of: shelf,
        matching: find.byType(FilmArtwork, skipOffstage: false),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    final state = await tester.runAsync(
      () => catalog.store.filmRelations(tv.identity),
    );
    expect(state?.relations.single.type, FilmRelationType.sequel);
    expect(state?.series, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _IdentitySeasonTmdb extends TmdbMetadataService {
  int requestCount = 0;

  @override
  Future<bool> hasToken() async => true;

  @override
  Future<List<TmdbIdentitySeason>> identitySeasons(
    int id,
    String language,
  ) async {
    requestCount++;
    return const [
      (
        number: 1,
        title: 'Ef - A Tale of Memories.',
        year: 2007,
        poster: '/fixture-backdrop.png',
      ),
      (
        number: 2,
        title: 'Ef - A Tale of Melodies.',
        year: 2008,
        poster: '/second-fixture-backdrop.png',
      ),
    ];
  }
}

Future<
  ({
    ShellTestAppState app,
    FilmWork first,
    FilmWork second,
    FilmWork third,
    FilmWork television,
    List<FilmWork> extra,
  })
>
_fixture(
  WidgetTester tester, {
  bool extraMovies = false,
  String collectionTitle = 'Test Collection',
}) async {
  tester.view.physicalSize = const Size(1280, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  return (await tester.runAsync(() async {
    final dir = await Directory.systemTemp.createTemp('film_series_page_');
    final config = StreamPathConfigStore.forPath(
      p.join(dir.path, 'config.json'),
    );
    await config.save(
      StreamPathConfig(
        localRoots: [
          LocalRootConfig(
            rootId: 'series',
            displayName: 'Series test',
            path: dir.path,
          ),
        ],
      ),
    );
    final progress = await PlaybackProgressService.open(
      p.join(dir.path, 'progress.db'),
    );
    final app = ShellTestAppState(
      configStore: config,
      playbackHistoryStore: PlaybackHistoryStore.forPath(
        p.join(dir.path, 'history.json'),
      ),
      progressService: progress,
    );
    final catalog = await app.getFilmCatalog();
    await app.initializeFilmPlayback();
    final backdrops = {
      1: '/fixture-backdrop.png',
      2: '/second-fixture-backdrop.png',
    };
    await catalog.images.directory.create(recursive: true);
    for (final MapEntry(key: id, value: path) in backdrops.entries) {
      final image = img.Image(width: 1280, height: 850);
      img.fill(
        image,
        color: id == 1
            ? img.ColorRgb8(70, 105, 150)
            : img.ColorRgb8(175, 85, 45),
      );
      final bytes = img.encodePng(image);
      for (final target in ['original', 'w780']) {
        final file = File(
          p.join(
            catalog.images.directory.path,
            '${FilmCatalogImageCache.cacheKey(path, target)}.img',
          ),
        );
        await file.writeAsBytes(bytes);
      }
    }
    const fifthPoster = '/fixture-fifth-poster.png';
    if (extraMovies) {
      final image = img.Image(width: 240, height: 360);
      img.fill(image, color: img.ColorRgb8(185, 80, 55));
      await File(
        p.join(
          catalog.images.directory.path,
          '${FilmCatalogImageCache.cacheKey(fifthPoster, 'w342')}.img',
        ),
      ).writeAsBytes(img.encodePng(image));
    }
    Future<FilmWork> add(
      String title,
      int id,
      FilmMediaType type,
      int? year,
    ) async {
      final rootId = await catalog.store.addRoot(
        sourceId: 'local:series',
        kind: MediaSourceKind.local,
        path: title,
        type: type,
        name: title,
      );
      final root = (await catalog.store.root(rootId))!;
      final generation = await catalog.store.beginScan(root.id);
      await catalog.store.stage(root, generation, [
        FilmScanEntry(
          path: '$title/$title.mkv',
          parentPath: title,
          name: '$title.mkv',
          mediaKind: 'video',
        ),
      ]);
      await catalog.store.commitScan(
        root.id,
        generation,
        cancelled: () => false,
      );
      await catalog.store.bind(
        await catalog.store.resources(rootId: root.id),
        FilmWork(
          type: type,
          tmdbId: id,
          title: title,
          originalTitle: title,
          language: 'zh-CN',
          overview: '',
          year: year,
          backdropPath: type == FilmMediaType.movie ? backdrops[id] : null,
          posterPath: id == 5 ? fifthPoster : null,
          metadata: {
            'presentation_version': 3,
            if (type == FilmMediaType.movie)
              'belongs_to_collection': {'id': 51, 'name': collectionTitle},
          },
        ),
        origin: 'search',
      );
      return (await catalog.store.works(type: type, rootId: root.id)).single;
    }

    final first = await add('First Feature', 1, FilmMediaType.movie, 2010);
    final second = await add('Second Feature', 2, FilmMediaType.movie, 2011);
    final third = await add('Third Feature', 3, FilmMediaType.movie, 2012);
    final television = await add('Television', 1, FilmMediaType.tv, 2012);
    final extra = [
      if (extraMovies)
        await add('Fourth Feature', 4, FilmMediaType.movie, 2013),
      if (extraMovies)
        await add(
          '最後の作品 A title that needs truncation',
          5,
          FilmMediaType.movie,
          2014,
        ),
    ];
    addTearDown(() async {
      app.dispose();
      await app.closeTestStores();
      await progress.close();
      await dir.delete(recursive: true);
    });
    return (
      app: app,
      first: first,
      second: second,
      third: third,
      television: television,
      extra: extra,
    );
  }))!;
}
