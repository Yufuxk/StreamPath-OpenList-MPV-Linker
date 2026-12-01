import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/accent_color_preset.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_library_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/film_logo_selector.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_pending_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/theme/glass_tokens.dart';
import 'package:streampath/presentation/widgets/film_match_dialog.dart';
import 'package:streampath/presentation/widgets/glass_surface.dart';
import 'package:streampath/presentation/widgets/sp_controls.dart';
import 'package:streampath/presentation/widgets/sp_dialog.dart';
import 'package:streampath/presentation/widgets/sp_search_field.dart';

import 'helpers/pump_until.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    if (const String.fromEnvironment('PENDING_SCREENSHOTS').isNotEmpty) {
      await (FontLoader('Sarasa UI SC')..addFont(
            rootBundle.load('assets/fonts/sarasa-ui-sc/SarasaUiSC-Regular.ttf'),
          ))
          .load();
      final icons = File(
        p.join(Platform.environment['WINDIR']!, 'Fonts', 'segmdl2.ttf'),
      );
      await (FontLoader(
        'Segoe MDL2 Assets',
      )..addFont(icons.readAsBytes().then(ByteData.sublistView))).load();
    }
  });

  test(
    'pending counts overlap, search crosses pages and deleting a row keeps the next page',
    () async {
      final dir = await Directory.systemTemp.createTemp('film_pending_store_');
      final store = await FilmCatalogStore.open(p.join(dir.path, 'catalog.db'));
      addTearDown(() async {
        await store.close();
        await dir.delete(recursive: true);
      });
      final first = await _seed(store, 'Primary', 'local:one', 1003);
      final second = await _seed(store, 'Secondary', 'local:two', 2);
      final hidden = await _seed(store, 'Disabled', 'local:one', 3);
      await store.setRootEnabled(hidden.id, false);
      final original = (await store.resources(rootId: first.id, limit: 3));
      await store.applyMetadata(first.id, {
        original.first.pathKey: const FilmScanMatch(
          work: _current,
          origin: 'search',
          bindingVersion: 0,
          reviewRequired: true,
        ),
        original[1].pathKey: const FilmScanMatch(
          work: _current,
          origin: 'search',
          bindingVersion: 0,
        ),
        original[2].pathKey: const FilmScanMatch(
          work: _current,
          origin: 'search',
          bindingVersion: 0,
          episode: (1, 3),
        ),
      });
      final page = await store.pendingResources(
        sourceId: 'local:one',
        limit: 60,
      );
      expect(page.rows, hasLength(60));
      expect(page.total, 1002);
      expect(page.counts, {
        FilmPendingReason.unmatched: 1000,
        FilmPendingReason.review: 1,
        FilmPendingReason.episodes: 2,
      });
      expect(await store.pendingCount(sourceId: 'local:one'), page.total);
      expect(await store.pendingCount(rootId: second.id), 2);
      expect(await store.pendingCount(rootId: hidden.id), 0);

      final search = await store.pendingResources(
        rootId: first.id,
        limit: 60,
        query: 'File1003',
      );
      expect(search.rows.single.name, 'File1003.mkv');
      final title = await store.pendingResources(
        rootId: first.id,
        limit: 60,
        query: 'Current Show',
        reason: FilmPendingReason.episodes,
      );
      expect(title.rows.map((r) => r.id), [original[0].id, original[1].id]);
      await expectLater(
        store.confirmScrapeReviews(title.rows),
        throwsA(
          isA<FilmCatalogException>().having(
            (e) => e.code,
            'code',
            'staleMatch',
          ),
        ),
      );
      expect((await store.resource(original[0].id))!.reviewRequired, isTrue);

      final natural = await store.pendingResources(
        rootId: first.id,
        limit: 60,
        sort: FilmPendingSort.name,
      );
      expect(natural.rows.take(3).map((r) => r.name), [
        'File1.mkv',
        'File2.mkv',
        'File4.mkv',
      ]);
      final selected = await store.pendingResources(
        rootId: first.id,
        limit: 1,
        sort: FilmPendingSort.name,
        selectedIds: {original[1].id, original[2].id},
      );
      expect(selected.selected.single.id, original[1].id);
      await store.mapEpisodes({title.rows[1]: (1, 2)});
      final more = await store.pendingResources(rootId: first.id, limit: 120);
      expect(more.rows, hasLength(120));
      expect(more.rows.map((r) => r.id).toSet(), hasLength(120));
      expect(
        more.rows.take(59).map((r) => r.id),
        page.rows.where((r) => r.id != original[1].id).map((r) => r.id),
      );
    },
  );

  testWidgets(
    'workbench selects ranges, isolates filters, and plays the original resource',
    (tester) async {
      final fixture = await _fixture(tester, count: 102);
      tester.view.physicalSize = const Size(1920, 1080);
      final root = fixture.root;
      final reviews = (await tester.runAsync(
        () => fixture.catalog.store.resources(rootId: root.id, limit: 2),
      ))!;
      final first = reviews.first;
      await tester.runAsync(
        () => fixture.catalog.store.applyMetadata(root.id, {
          for (final resource in reviews)
            resource.pathKey: const FilmScanMatch(
              work: _current,
              origin: 'search',
              bindingVersion: 0,
              reviewRequired: true,
            ),
        }),
      );
      MediaLibraryItem? opened;
      final canvas = GlobalKey();
      await tester.pumpWidget(
        _frame(
          fixture,
          FilmPendingPage(
            catalog: fixture.catalog,
            onOpenItem: (item) async => opened = item,
          ),
          canvas: canvas,
          glass: true,
          accentColor: 0xFFFFFFFF,
        ),
      );
      await pumpUntil(
        tester,
        () => find.text('File1.mkv').evaluate().isNotEmpty,
        reason: 'first page loaded',
      );
      expect(find.widgetWithText(FilledButton, '全部待整理  102'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '待确认  2'), findsOneWidget);
      expect(find.text('待补季集  2'), findsOneWidget);
      expect(find.text('当前匹配：Current Show (2018)'), findsNWidgets(2));
      final surface = find.byKey(const ValueKey('film-pending-surface'));
      expect(
        tester.widget<GlassSurface>(surface).level,
        GlassSurfaceLevel.content,
      );
      expect(tester.getSize(surface).width, 1888);
      expect(
        Theme.of(tester.element(surface)).glass.contentSurface.a,
        lessThan(1),
      );
      final refresh = find.byKey(const ValueKey('film-pending-refresh'));
      expect(
        tester.getSize(refresh).height,
        tester.getSize(find.byType(TextField)).height,
      );
      expect(find.text('File35.mkv'), findsNothing);
      await tester.tap(find.byTooltip('播放此文件').first);
      expect(opened?.name, first.playbackItem.name);
      expect(opened?.sourceId, first.playbackItem.sourceId);
      expect(opened?.playbackScope, first.playbackItem.playbackScope);
      expect(find.text('已选 1 项'), findsNothing);
      await tester.tap(find.byTooltip('选择文件：File1.mkv'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tap(find.byTooltip('选择文件：File3.mkv'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(find.text('已选 3 项'), findsOneWidget);
      final map = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, '批量映射季集'),
      );
      expect(map.onPressed, isNull);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认作品匹配'))
            .onPressed,
        isNull,
      );
      await _capture(tester, canvas, 'workbench-wide');
      await tester.tap(find.byTooltip('选择当前已加载结果'));
      await tester.pump();
      expect(find.text('已选 60 项'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'not a match');
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('全部待整理  —'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'File102');
      await pumpUntil(
        tester,
        () => find.text('File102.mkv').evaluate().isNotEmpty,
        reason: 'search reaches unloaded rows',
      );
      expect(find.text('File1.mkv'), findsNothing);
      await tester.tap(find.byTooltip('清除搜索'));
      await pumpUntil(
        tester,
        () => find.text('File1.mkv').evaluate().isNotEmpty,
        reason: 'clearing restores first page',
      );
      final list = find.byType(SliverFixedExtentList);
      final scroll = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(CustomScrollView).first,
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      scroll.jumpTo(scroll.maxScrollExtent - 100);
      await pumpUntil(
        tester,
        () =>
            tester
                .widget<SliverFixedExtentList>(list)
                .delegate
                .estimatedChildCount ==
            102,
        reason: 'scrolling appends without a manual pagination button',
      );
      expect(find.text('加载更多'), findsNothing);
      await tester.tap(find.text('待确认  2'));
      await tester.pump();
      expect(find.widgetWithText(FilledButton, '待确认  2'), findsOneWidget);
      expect(find.text('全部待整理  102'), findsOneWidget);
      expect(find.text('未匹配  100'), findsOneWidget);
      expect(find.text('待补季集  2'), findsOneWidget);
      await pumpUntil(
        tester,
        () =>
            tester
                    .widget<SliverFixedExtentList>(list)
                    .delegate
                    .estimatedChildCount ==
                2 &&
            find.text('File1.mkv').evaluate().isNotEmpty,
        reason: 'only review rows remain',
      );
      expect(find.text('File1.mkv'), findsOneWidget);
      await tester.tap(find.byTooltip('选择当前已加载结果'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '确认作品匹配'));
      await tester.pumpAndSettle();
      final preview = find.byType(SPDialog);
      expect(
        find.descendant(of: preview, matching: find.text('File2.mkv')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: preview,
          matching: find.widgetWithText(FilledButton, '确认作品匹配'),
        ),
      );
      await pumpUntil(
        tester,
        () => find.text('没有符合条件的待整理文件').evaluate().isNotEmpty,
        reason: 'confirmed review leaves the active filter',
      );
      expect(find.text('待补季集  2'), findsOneWidget);
      expect(find.text('清除筛选'), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'match dialog rejects stale lookups, previews scope and preserves a partially completed save',
    (tester) async {
      final fixture = await _fixture(tester, count: 3, explicitEpisodes: true);
      final store = fixture.catalog.store;
      final snapshots = (await tester.runAsync(
        () => store.resources(rootId: fixture.root.id),
      ))!;
      final r = snapshots.first;
      await tester.runAsync(() => store.bind([snapshots[1]], _current));
      final manual = (await tester.runAsync(
        () => store.resource(snapshots[1].id),
      ))!;
      final canvas = GlobalKey();
      await tester.pumpWidget(
        _frame(
          fixture,
          Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showFilmMatchDialog(
                    context,
                    fixture.catalog,
                    r,
                    initialResources: [r],
                  ),
                  child: const Text('Open match'),
                ),
              ),
            ),
          ),
          canvas: canvas,
          glass: true,
          accentColor: 0xFFFFFFFF,
        ),
      );
      await tester.tap(find.text('Open match'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'slow');
      await tester.tap(find.byTooltip('搜索'));
      await pumpUntil(
        tester,
        () => fixture.tmdb.slowStarted,
        reason: 'request in flight',
      );
      expect(find.widgetWithText(FilledButton, '名称搜索'), findsOneWidget);
      await tester.tap(find.widgetWithText(OutlinedButton, '按 TMDB ID 查找'));
      await tester.pump();
      expect(find.widgetWithText(FilledButton, '按 TMDB ID 查找'), findsOneWidget);
      expect(
        tester.widget<SPSearchField>(find.byType(SPSearchField)).trailingButton,
        isTrue,
      );
      await tester.enterText(find.byType(TextField), '0');
      await tester.tap(find.byKey(const ValueKey('film-match-search-submit')));
      await pumpUntil(
        tester,
        () => find
            .text(filmCatalogErrorText('invalidMetadata'))
            .evaluate()
            .isNotEmpty,
        reason: 'invalid ID feedback',
      );

      await tester.enterText(find.byType(TextField), '7');
      await tester.tap(find.byKey(const ValueKey('film-match-search-submit')));
      await pumpUntil(
        tester,
        () => find.textContaining('→ Target 7').evaluate().isNotEmpty,
        reason: 'verified ID can be previewed',
      );
      fixture.tmdb.slow.complete([_current]);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Current Show'), findsNothing);
      final highlighted = find.byWidgetPredicate(
        (w) => w is SPTile && w.selected,
      );
      expect(
        tester.widget<SPTile>(highlighted).selectedColor!.a,
        lessThan(.10),
      );

      await tester.tap(find.text('确认作品目录归属'));
      await pumpUntil(
        tester,
        () => find.text('已选 2 / 共 3 项').evaluate().isNotEmpty,
        reason: 'folder skips manual binding',
      );
      final manualTile = find.widgetWithText(CheckboxListTile, manual.name);
      await tester.ensureVisible(manualTile);
      expect(tester.widget<CheckboxListTile>(manualTile).value, isFalse);
      expect(find.text('已人工匹配'), findsOneWidget);
      expect(find.text('确认匹配 2 项'), findsOneWidget);
      await _capture(tester, canvas, 'match-wide');

      fixture.tmdb.failSeason = true;
      await tester.tap(find.widgetWithText(FilledButton, '确认匹配 2 项'));
      await pumpUntil(
        tester,
        () => find.textContaining('季集验证未完成').evaluate().isNotEmpty,
        reason: 'association saved before verification error',
      );
      expect(find.widgetWithText(FilledButton, '确认匹配 2 项'), findsNothing);
      expect(
        (await tester.runAsync(() => store.resource(r.id)))?.matchedTmdbId,
        7,
      );
      expect(
        (await tester.runAsync(
          () => store.resource(manual.id),
        ))?.bindingVersion,
        manual.bindingVersion,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'name candidates paginate and invalidate confirmation after editing',
    (tester) async {
      final fixture = await _fixture(tester, count: 1);
      final store = fixture.catalog.store;
      final resource = (await tester.runAsync(() => store.resources()))!.single;
      await tester.pumpWidget(
        _frame(
          fixture,
          Scaffold(
            body: Center(
              child: FilmMatchDialog(
                catalog: fixture.catalog,
                resource: resource,
              ),
            ),
          ),
          canvas: GlobalKey(),
        ),
      );
      final input = find.byType(TextField);
      final submit = find.byKey(const ValueKey('film-match-search-submit'));
      final confirm = find.widgetWithText(FilledButton, '确认匹配 1 项');
      await tester.enterText(input, 'paged');
      await tester.tap(submit);
      await pumpUntil(
        tester,
        () => find.text('Candidate 100').evaluate().isNotEmpty,
        reason: 'name search returns candidates',
      );
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.pumpAndSettle();
      final disabledSize = tester.getSize(confirm);
      final cancel = find.widgetWithText(OutlinedButton, '取消');
      expect(tester.getCenter(cancel).dy, tester.getCenter(confirm).dy);
      await tester.tap(find.text('Candidate 100'));
      await tester.pump();
      final confirmButton = tester.widget<FilledButton>(confirm);
      expect(confirmButton.onPressed, isNotNull);
      expect(tester.getSize(confirm), disabledSize);
      final style = confirmButton.style!;
      final focusSide = style.side!.resolve({WidgetState.focused})!;
      expect(focusSide.width, 2);
      expect(focusSide.color, isNot(style.backgroundColor!.resolve({})));
      final list = find
          .descendant(
            of: find.byType(CustomScrollView).first,
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(find.text('加载更多'), 440, scrollable: list);
      await tester.tap(find.text('加载更多'));
      await tester.pump();
      tester.state<ScrollableState>(list).position.jumpTo(0);
      await pumpUntil(
        tester,
        () => find.text('已加载 21 个候选').evaluate().isNotEmpty,
        reason: 'second page appends',
      );
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.enterText(input, 'different');
      await tester.pump();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      expect(
        (await tester.runAsync(() => store.resource(resource.id)))!.workId,
        isNull,
      );
    },
  );

  testWidgets(
    'episode mapping displays season zero and saves the checked file',
    (tester) async {
      final fixture = await _fixture(tester, count: 2, explicitEpisodes: true);
      final store = fixture.catalog.store;
      final resources = (await tester.runAsync(() async {
        await store.bind(await store.resources(), _current);
        return store.resources();
      }))!;
      final canvas = GlobalKey();
      tester.view.physicalSize = const Size(670, 740);
      await tester.pumpWidget(
        _frame(
          fixture,
          Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showFilmEpisodeMapping(
                    context,
                    fixture.catalog,
                    resources.reversed.toList(),
                  ),
                  child: const Text('Open mapping'),
                ),
              ),
            ),
          ),
          canvas: canvas,
          scale: 1.5,
        ),
      );
      await tester.tap(find.text('Open mapping'));
      await tester.pumpAndSettle();
      expect(find.text('设置版本归属'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '0');
      await tester.enterText(find.byType(TextField).last, '8');
      await tester.tap(find.text('生成映射预览'));
      await tester.pumpAndSettle();
      final first = find.widgetWithText(CheckboxListTile, resources[0].name);
      final second = find.widgetWithText(CheckboxListTile, resources[1].name);
      expect(
        find.descendant(of: first, matching: find.text('— → S00E08')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: second, matching: find.text('— → S00E09')),
        findsOneWidget,
      );
      await tester.ensureVisible(second);
      await tester.tap(second);
      await tester.pump();
      await _capture(tester, canvas, 'episodes-narrow');
      await tester.tap(find.text('保存 1 项季集映射'));
      await pumpUntil(
        tester,
        () => find.text('季集映射预览').evaluate().isEmpty,
        reason: 'mapping saved',
      );
      final remaining = (await tester.runAsync(() => store.resources()))!;
      expect(
        remaining.firstWhere((r) => r.id == resources[0].id).season,
        isNull,
      );
      final saved = remaining.firstWhere((r) => r.id == resources[1].id);
      expect(
        (saved.season, saved.episode, saved.mappingOrigin),
        (0, 9, 'manual'),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
    },
  );
}

const _current = FilmWork(
  type: FilmMediaType.tv,
  tmdbId: 3,
  title: 'Current Show',
  originalTitle: 'Original show',
  year: 2018,
  overview: '',
  language: 'zh-CN',
);

Future<FilmCatalogRoot> _seed(
  FilmCatalogStore store,
  String directory,
  String source,
  int count, {
  bool explicitEpisodes = false,
}) async {
  final id = await store.addRoot(
    sourceId: source,
    kind: MediaSourceKind.local,
    path: directory,
    type: FilmMediaType.tv,
    name: directory,
  );
  final root = (await store.root(id))!;
  final generation = await store.beginScan(id);
  await store.stage(root, generation, [
    for (var i = 1; i <= count; i++)
      FilmScanEntry(
        path: '$directory/${_fileName(i, explicitEpisodes)}',
        parentPath: directory,
        name: _fileName(i, explicitEpisodes),
        mediaKind: 'video',
      ),
  ]);
  await store.commitScan(id, generation, cancelled: () => false);
  return root;
}

String _fileName(int number, bool explicitEpisodes) => explicitEpisodes
    ? 'Series.S01E${number.toString().padLeft(2, '0')}.mkv'
    : 'File$number.mkv';

class _Tmdb extends TmdbMetadataService {
  _Tmdb() : super();
  final slow = Completer<List<FilmWork>>();
  bool slowStarted = false;
  bool failSeason = false;

  @override
  Future<bool> hasToken() async => false;

  @override
  Future<List<FilmWork>> search(
    FilmMediaType type,
    String query,
    String language, {
    int? year,
    int page = 1,
  }) async {
    if (query == 'paged') {
      return [
        for (var index = 0; index < (page == 1 ? 20 : 1); index++)
          FilmWork(
            type: type,
            tmdbId: page * 100 + index,
            title: 'Candidate ${page * 100 + index}',
            originalTitle: '',
            overview: '',
            language: language,
          ),
      ];
    }
    slowStarted = true;
    return slow.future;
  }

  @override
  Future<FilmWork> details(
    FilmMediaType type,
    int id,
    String language, {
    Future<String?> Function(List<LogoChoice> candidates)? chooseLogo,
  }) async => FilmWork(
    type: type,
    tmdbId: id,
    title: 'Target $id',
    originalTitle: 'Original $id',
    year: 2020,
    overview: '',
    language: language,
  );

  @override
  Future<Map<String, dynamic>> season(
    int id,
    int number,
    String language,
  ) async {
    if (failSeason) throw const FilmCatalogException('invalidMetadata');
    return {'season_number': number, 'episodes': []};
  }
}

typedef _Fixture = ({
  FilmCatalogController catalog,
  AppState app,
  FilmCatalogRoot root,
  _Tmdb tmdb,
});

Future<_Fixture> _fixture(
  WidgetTester tester, {
  required int count,
  bool explicitEpisodes = false,
}) async {
  final (
    dir,
    catalog,
    root,
    app,
    progress,
    tmdb,
  ) = (await tester.runAsync(() async {
    final dir = await Directory.systemTemp.createTemp('film_pending_widgets_');
    final store = await FilmCatalogStore.open(p.join(dir.path, 'catalog.db'));
    final root = await _seed(
      store,
      'Episodes',
      'local:test',
      count,
      explicitEpisodes: explicitEpisodes,
    );
    final tmdb = _Tmdb();
    final catalog = FilmCatalogController(
      tmdb: tmdb,
      store: store,
      images: FilmCatalogImageCache(
        Directory(p.join(dir.path, 'images')),
        tmdb,
      ),
      sourceFor: (_) => throw StateError('Unexpected source access'),
    );
    final progress = await PlaybackProgressService.open(
      inMemoryDatabasePath,
      factory: databaseFactoryFfi,
    );
    final app = AppState(
      configStore: StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      ),
      playbackHistoryStore: PlaybackHistoryStore.forPath(
        p.join(dir.path, 'history.json'),
      ),
      progressService: progress,
    );
    return (dir, catalog, root, app, progress, tmdb);
  }))!;
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    await tester.runAsync(() async {
      app.dispose();
      await catalog.close();
      await progress.close();
      await dir.delete(recursive: true);
    });
  });
  return (catalog: catalog, app: app, root: root, tmdb: tmdb);
}

Widget _frame(
  _Fixture fixture,
  Widget page, {
  required GlobalKey canvas,
  double scale = 1,
  bool glass = false,
  int accentColor = defaultAccentColor,
}) => RepaintBoundary(
  key: canvas,
  child: ChangeNotifierProvider.value(
    value: fixture.app,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(
        glass: glass,
        accentColor: accentColor,
        fontFamily: const String.fromEnvironment('PENDING_SCREENSHOTS').isEmpty
            ? null
            : 'Sarasa UI SC',
      ),
      home: page,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
    ),
  ),
);

Future<void> _capture(
  WidgetTester tester,
  GlobalKey canvas,
  String name,
) async {
  const output = String.fromEnvironment('PENDING_SCREENSHOTS');
  if (output.isEmpty) return;
  await tester.pumpAndSettle();
  final boundary =
      canvas.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await Directory(output).create(recursive: true);
      await File(
        p.join(output, '$name.png'),
      ).writeAsBytes(bytes.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}
