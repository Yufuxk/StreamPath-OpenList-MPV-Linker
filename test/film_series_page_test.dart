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
import 'package:streampath/presentation/pages/film_featured_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/cinematic_states.dart';
import 'package:streampath/presentation/widgets/settings_group_card.dart';
import 'package:streampath/presentation/widgets/directory_scroll_view.dart';
import 'package:streampath/presentation/widgets/adaptive_film_backdrop.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/film_detail_backdrop.dart';
import 'package:streampath/presentation/widgets/film_featured_showcase.dart';
import 'package:streampath/presentation/widgets/film_relation_dialog.dart';
import 'package:streampath/presentation/widgets/film_shelf.dart';
import 'package:streampath/presentation/widgets/skeleton_scope.dart';

import 'helpers/pump_until.dart';
import 'helpers/shell_test_app_state.dart';

void main() {
  setUpAll(sqfliteFfiInit);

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

  testWidgets('作品关联总进度在有待处理任务和暂停时持续显示', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    final discovery = FilmRelationDiscovery(
      store: catalog.store,
      providers: [WikidataFilmRelationProvider(version: 'test')],
      isBusy: () async => true,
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
    await tester.runAsync(() async {
      await discovery.start();
      await discovery.setEnabled(true);
      await discovery.discover();
    });
    expect(discovery.running, isFalse);
    expect(discovery.progress.count(FilmDiscoveryState.queued), greaterThan(0));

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
    final progress = find.descendant(
      of: find.byKey(const Key('film-relation-task-progress-panel')),
      matching: find.byType(LinearProgressIndicator),
    );
    await pumpUntil(
      tester,
      () => progress.evaluate().isNotEmpty,
      reason: 'Show overall progress while work is queued',
    );
    final value = tester.widget<LinearProgressIndicator>(progress).value;

    await tester.runAsync(() => discovery.setPaused(true));
    await tester.pump();
    expect(find.text('作品关联发现已暂停'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(progress).value, value);

    await tester.runAsync(discovery.cancel);
    await tester.pump();
    expect(progress, findsNothing);
    expect(discovery.progress.taskCount, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('主库设置提供 Bangumi 下载入口，安装前来源保持关闭', (tester) async {
    final fixture = await _fixture(tester);
    final catalog = (await tester.runAsync(fixture.app.getFilmCatalog))!;
    await tester.runAsync(() => catalog.store.setLanguage('ja-JP'));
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
    final loadedLanguage = find.byKey(
      const ValueKey('ja-JP'),
      skipOffstage: false,
    );
    await pumpUntil(
      tester,
      () =>
          download.evaluate().isNotEmpty &&
          loadedLanguage.evaluate().isNotEmpty,
      reason: '主库设置读取资料语言并显示 Bangumi 下载入口',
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
          builder: (_, child) => RepaintBoundary(key: capture, child: child),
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
    final originalImage = tester
        .widget<RawImage>(
          find.descendant(of: backdrop, matching: find.byType(RawImage)),
        )
        .image!;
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
    final page = find.byType(FilmSeriesPage);
    final manage = find.descendant(of: page, matching: find.text('管理作品关联'));
    expect(page, findsNothing);
    await pumpUntil(
      tester,
      () => page.evaluate().isNotEmpty,
      reason: '切页结束后关联橱窗挂载',
      frameDuration: const Duration(milliseconds: 16),
    );
    expect(manage, findsNothing);
    final rail = find.descendant(
      of: page,
      matching: find.byKey(const Key('featured-poster-rail')),
    );
    final railArtwork = find.descendant(
      of: rail,
      matching: find.byType(FilmArtwork),
    );
    expect(railArtwork, findsNothing);
    await pumpUntil(
      tester,
      () => railArtwork.evaluate().length == 5,
      reason: '系列页面读到合集',
      frameDuration: const Duration(milliseconds: 16),
    );
    for (final type in [SkeletonScope, SkeletonRegion]) {
      expect(
        find.descendant(of: page, matching: find.byType(type)),
        findsNothing,
      );
    }
    expect(manage, findsNothing);
    await pumpUntil(
      tester,
      () => find
          .descendant(of: rail, matching: find.byType(RawImage))
          .evaluate()
          .isNotEmpty,
      reason: '等候夹具的真实海报解码',
    );
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(ModalRoute.of(tester.element(page)), isA<MaterialPageRoute<void>>());
    expect(find.byType(FilmFeaturedPage), findsNothing);
    final showcase = find.byType(FilmFeaturedShowcase);
    expect(showcase, findsOneWidget);
    expect(tester.getRect(showcase), const Rect.fromLTWH(0, 0, 1280, 850));
    final showcaseBackdrop = find.byKey(
      const Key('featured-fullscreen-backdrop'),
    );
    final showcaseArtwork = find.descendant(
      of: showcaseBackdrop,
      matching: find.byKey(const Key('adaptive-backdrop-sharp')),
    );
    FilmDetailBackdrop selectedBackdrop() =>
        tester.widget<FilmDetailBackdrop>(showcaseBackdrop);
    expect(selectedBackdrop().style, FilmBackdropStyle.showcase);
    expect(selectedBackdrop().path, a.backdropPath);
    await pumpUntil(
      tester,
      () => showcaseArtwork.evaluate().length == 1,
      reason: '橱窗背景显示初始选中的当前作品',
    );
    await tester.pumpAndSettle();
    final firstShowcaseImage = tester.widget<RawImage>(showcaseArtwork).image!;
    expect(firstShowcaseImage.isCloneOf(originalImage), isTrue);
    final firstShowcasePixels = await backdropPixels();
    expect(firstShowcasePixels, isNot(before));
    expect(find.byKey(const Key('featured-information')), findsOneWidget);
    for (final label in ['发行顺序', '自定义顺序', '作品关系']) {
      expect(find.text(label), findsNothing);
    }
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(SliverGrid), findsNothing);

    Finder poster(FilmWork work) => find.descendant(
      of: rail,
      matching: find.byKey(
        ValueKey<Object>(('featured-poster', work.identity)),
      ),
    );
    expect(poster(a), findsOneWidget);
    expect(find.text('5 部作品 · 2010–2014'), findsOneWidget);
    expect(
      tester.getSize(poster(fixture.second)).width,
      FilmShelf.defaultItemWidth,
    );
    Finder card(FilmWork work) =>
        find.byKey(ValueKey<Object>(('featured-poster', work.identity)));
    final dragArtwork = find.descendant(
      of: card(c),
      matching: find.byType(FilmArtwork),
    );
    final caption = find.descendant(of: card(c), matching: find.text(c.title));
    final metadata = find.descendant(
      of: card(c),
      matching: find.text('2014 · 同系列'),
    );
    final title = tester.widget<Text>(find.text('Test Collection'));
    expect(title.style?.fontSize, greaterThanOrEqualTo(20));
    expect(title.style?.color, isNot(Colors.white));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    final imageFinder = find.descendant(
      of: dragArtwork,
      matching: find.byType(RawImage),
    );
    await pumpUntil(
      tester,
      () => imageFinder.evaluate().isNotEmpty,
      reason: '开始拖动前封面已解码',
    );
    final originalPosterImage = tester.widget<RawImage>(imageFinder).image!;
    final start = tester.getCenter(dragArtwork);
    final firstSlot = tester.getCenter(card(a));
    final firstSlotX = tester.getTopLeft(card(a)).dx;
    await mouse.addPointer(location: start);
    await tester.pump(const Duration(milliseconds: 240));
    final artworkState = tester.state(dragArtwork);
    final titleDelta =
        tester.getTopLeft(caption) - tester.getTopLeft(dragArtwork);
    final metadataDelta =
        tester.getTopLeft(metadata) - tester.getTopLeft(dragArtwork);
    final cardWidth = tester.getSize(card(c)).width;
    final restingCaptionY = tester.getTopLeft(caption).dy;
    var largestDrift = 0.0;
    var frames = 0;
    void checkCard() {
      expect(card(c), findsOneWidget);
      expect(tester.state(dragArtwork), same(artworkState));
      expect(
        tester
            .widget<RawImage>(imageFinder)
            .image!
            .isCloneOf(originalPosterImage),
        isTrue,
      );
      expect(tester.getSize(card(c)).width, cardWidth);
      final image = tester.getTopLeft(dragArtwork);
      frames++;
      for (final delta in [
        tester.getTopLeft(caption) - image - titleDelta,
        tester.getTopLeft(metadata) - image - metadataDelta,
      ]) {
        if (delta.distance > largestDrift) largestDrift = delta.distance;
      }
      expect(
        (tester.getTopLeft(caption) - image - titleDelta).distance,
        lessThan(.5),
      );
      expect(
        (tester.getTopLeft(metadata) - image - metadataDelta).distance,
        lessThan(.5),
      );
      expect(selectedBackdrop().path, a.backdropPath);
      expect(played, isNull);
    }

    await mouse.down(start);
    await mouse.moveBy(const Offset(-24, 0));
    await tester.pump();
    checkCard();
    final neighbor = card(fixture.second);
    final neighborStart = tester.getTopLeft(neighbor).dx;
    final neighborMoves = <double>[];
    for (final fraction in [.35, .75, .5, 1.0]) {
      await mouse.moveTo(
        Offset(start.dx + (firstSlot.dx - 200 - start.dx) * fraction, start.dy),
      );
      await tester.pump(const Duration(milliseconds: 65));
      await tester.pump(const Duration(milliseconds: 32));
      checkCard();
      neighborMoves.add(tester.getTopLeft(neighbor).dx - neighborStart);
    }
    expect(tester.getTopLeft(caption).dy, lessThan(restingCaptionY - 20));
    expect(
      neighborMoves.any(
        (distance) => distance > 1 && distance < cardWidth + 15,
      ),
      isTrue,
    );
    final releaseX = tester.getTopLeft(card(c)).dx;
    await mouse.up();
    await tester.pump();
    expect(tester.getTopLeft(card(c)).dx, closeTo(releaseX, 1));
    final dropX = <double>[releaseX];
    for (var frame = 0; frame < 13; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      checkCard();
      dropX.add(tester.getTopLeft(card(c)).dx);
    }
    final beforeCommit = await tester.runAsync(
      () => catalog.store.filmRelations(a.identity),
    );
    expect(beforeCommit!.savedOrder, isEmpty);
    final overshoot = dropX.reduce((a, b) => a > b ? a : b) - firstSlotX;
    debugPrint(
      'Poster spring: 16 ms samples $dropX, target $firstSlotX, overshoot $overshoot logical px.',
    );
    expect(overshoot, inInclusiveRange(.7, 8.5));
    expect((dropX.last - firstSlotX).abs(), lessThan(overshoot));
    expect(dropX[3] - dropX[2], greaterThan(dropX[1] - dropX[0]));
    debugPrint(
      'Poster reorder: $frames frames, maximum caption drift $largestDrift logical px.',
    );
    await tester.pumpAndSettle();
    Future<List<String>> savedOrder() async => (await tester.runAsync(
      () => catalog.store.filmRelations(a.identity),
    ))!.savedOrder;

    final expectedOrder = [
      c.identity,
      a.identity,
      fixture.second.identity,
      fixture.third.identity,
      fixture.extra.first.identity,
    ];
    expect(await savedOrder(), expectedOrder);
    expect(
      tester.getTopLeft(card(c)).dx,
      lessThan(tester.getTopLeft(card(a)).dx),
    );
    expect(tester.state(dragArtwork), same(artworkState));

    await pumpUntil(
      tester,
      () => tester.widget<FilmFeaturedShowcase>(showcase).onReorder != null,
      reason: '下一次拖动可用',
    );
    final quick = await tester.startGesture(
      tester.getCenter(dragArtwork),
      kind: ui.PointerDeviceKind.mouse,
    );
    await quick.moveBy(const Offset(24, 0));
    await tester.pump();
    await quick.moveBy(const Offset(16, 0));
    await tester.pump(const Duration(milliseconds: 32));
    final beforeQuickRelease = tester.getTopLeft(card(c)).dx;
    await quick.up();
    await tester.pump();
    final quickReleaseJump =
        (tester.getTopLeft(card(c)).dx - beforeQuickRelease).abs();
    expect(quickReleaseJump, lessThanOrEqualTo(1));
    debugPrint(
      'Poster quick release: first-frame jump $quickReleaseJump logical px.',
    );
    await tester.pumpAndSettle();
    expect(await savedOrder(), expectedOrder);

    final cancelled = await tester.startGesture(
      tester.getCenter(dragArtwork),
      kind: ui.PointerDeviceKind.mouse,
    );
    await cancelled.moveBy(const Offset(440, 0));
    await tester.pump(const Duration(milliseconds: 30));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await cancelled.up();
    await tester.pumpAndSettle();
    expect(await savedOrder(), expectedOrder);
    expect(
      tester.getTopLeft(card(c)).dx,
      lessThan(tester.getTopLeft(card(a)).dx),
    );

    final lastSlot = tester.getCenter(card(fixture.extra.first));
    final reverseStart = tester.getCenter(dragArtwork);
    final reverse = await tester.startGesture(
      reverseStart,
      kind: ui.PointerDeviceKind.mouse,
    );
    await reverse.moveBy(const Offset(24, 0));
    await tester.pump();
    for (final x in [lastSlot.dx - 300, lastSlot.dx - 110, lastSlot.dx + 220]) {
      await reverse.moveTo(Offset(x, reverseStart.dy));
      await tester.pump(const Duration(milliseconds: 105));
    }
    await reverse.up();
    await tester.pumpAndSettle();
    await pumpUntil(
      tester,
      () => tester.widget<FilmFeaturedShowcase>(showcase).onReorder != null,
      reason: '向右重排完成',
    );
    expect(await savedOrder(), [...expectedOrder.skip(1), c.identity]);
    expect(
      tester.getTopLeft(card(c)).dx,
      greaterThan(tester.getTopLeft(card(fixture.extra.first)).dx),
    );

    await tester.tap(poster(fixture.third));
    await tester.pumpAndSettle();
    expect(selectedBackdrop().path, isNull);
    expect(showcaseArtwork, findsNothing);
    expect(poster(a), findsOneWidget);
    expect(find.textContaining('· 同系列 ·'), findsNothing);
    expect(find.text('TMDB 电影合集'), findsNothing);
    await mouse.removePointer();
    final menuMouse = await tester.createGesture(
      kind: ui.PointerDeviceKind.mouse,
    );
    await menuMouse.addPointer(
      location: tester.getCenter(poster(fixture.second)),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('TMDB 电影合集'), findsNWidgets(4));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('TMDB 电影合集'), findsOneWidget);
    await tester.tap(poster(fixture.second));
    await tester.pump();
    expect(selectedBackdrop().path, fixture.second.backdropPath);
    await pumpUntil(
      tester,
      () => showcaseArtwork.evaluate().isNotEmpty,
      reason: '橱窗背景切换到第二部作品',
    );
    await tester.pumpAndSettle();
    expect(await backdropPixels(), isNot(firstShowcasePixels));
    await tester.tap(find.byKey(const ValueKey('featured-play')));
    await pumpUntil(tester, () => played != null, reason: '从关联橱窗播放选中的影片');
    expect(played!.name, 'Second Feature.mkv');
    await tester.tap(
      poster(a),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await pumpUntil(
      tester,
      () => find.text('管理作品关联').hitTestable().evaluate().isNotEmpty,
      reason: '通过封面右键进入关联管理',
    );
    await tester.tap(find.text('管理作品关联'));
    await pumpUntil(
      tester,
      () => find.text('恢复发行顺序').evaluate().isNotEmpty,
      reason: '在管理内提供恢复发行顺序',
    );
    expect(
      tester.getTopLeft(find.text('系列成员')).dy,
      closeTo(tester.getTopLeft(find.text('添加关联')).dy, .5),
    );
    final memberMenu = find.byKey(
      ValueKey(('member-menu', fixture.second.identity)),
    );
    await tester.ensureVisible(memberMenu);
    await tester.tap(memberMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看关联来源'));
    await tester.pumpAndSettle();
    expect(find.text('查看关联来源'), findsOneWidget);
    final sourceDialog = find.widgetWithText(AlertDialog, '查看关联来源');
    expect(
      find.descendant(of: sourceDialog, matching: find.text('TMDB 电影合集')),
      findsOneWidget,
    );
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(memberMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('从系列排除'));
    await tester.pumpAndSettle();
    final saveRelations = find.widgetWithText(FilledButton, '保存关联');
    expect(tester.widget<FilledButton>(saveRelations).onPressed, isNotNull);
    await tester.tap(memberMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(saveRelations).onPressed, isNull);
    await tester.tap(find.text('恢复发行顺序'));
    await pumpUntil(
      tester,
      () => find.text('恢复发行顺序').evaluate().isEmpty,
      reason: '清除自定义顺序',
    );
    expect(await savedOrder(), isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    final back = find.descendant(of: page, matching: find.byTooltip('返回'));
    await menuMouse.moveTo(tester.getCenter(back));
    await tester.pumpAndSettle();
    await tester.tap(back);
    await menuMouse.removePointer();
    await tester.pumpAndSettle();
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
            builder: (_, child) => RepaintBoundary(key: capture, child: child),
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
      await tester.runAsync(() => catalog.store.work(fixture.third.id));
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
    await tester.runAsync(() => catalog.store.work(fixture.third.id));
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
