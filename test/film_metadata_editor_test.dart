import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_metadata_edit.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/film_metadata_artwork.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/localization/metadata_editor_translations.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/film_metadata_editor.dart';
import 'package:streampath/presentation/widgets/film_segmented_control.dart';
import 'package:streampath/presentation/widgets/sp_icons.dart';
import 'package:streampath/presentation/widgets/sp_menu.dart';

import 'helpers/pump_until.dart';

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 80));
  }
}

class _DeferredImageCandidates extends TmdbMetadataService {
  _DeferredImageCandidates() : super(credentials: const _NoCredentials());
  final result = Completer<Map<String, List<Map<String, dynamic>>>>();

  @override
  Future<Map<String, List<Map<String, dynamic>>>> imageCandidates(
    FilmMediaType type,
    int id, {
    int? season,
    int? episode,
  }) => result.future;
}

class _NoCredentials extends TmdbCredentialStore {
  const _NoCredentials();

  @override
  Future<String?> read() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    final font = File('C:/Windows/Fonts/segoeui.ttf');
    if (await font.exists()) {
      await (FontLoader(
        'Segoe UI',
      )..addFont(font.readAsBytes().then(ByteData.sublistView))).load();
    }
  });

  test('编辑器文案覆盖四语言并保留参数', () {
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final row in metadataEditorTranslations.entries) {
        expect(
          l10n.text(row.key),
          language == AppLanguage.simplifiedChinese
              ? row.key
              : row.value[language.index - 1],
        );
      }
    }
  });

  testWidgets('季集页按文件选择、批量编号、逐行预览并统一保存', (tester) async {
    const longFolder =
        'TV/动画归档与版本管理/进击的巨人特别篇与附赠影像整理目录/'
        '原盘与重制版分集资料/保留字幕与音轨说明的完整文件路径';
    await tester.binding.setSurfaceSize(const Size(620, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('episode-editor-'),
    ))!;
    final store = (await tester.runAsync(
      () => FilmCatalogStore.open(p.join(dir.path, 'catalog.db')),
    ))!;
    final tmdb = TmdbMetadataService();
    final catalog = FilmCatalogController(
      store: store,
      tmdb: tmdb,
      images: FilmCatalogImageCache(Directory(p.join(dir.path, 'cache')), tmdb),
      sourceFor: (_) => throw UnimplementedError(),
      ownsResources: false,
    );
    addTearDown(() async {
      catalog.dispose();
      tmdb.close();
      await store.close();
      await dir.delete(recursive: true);
    });
    final rows = (await tester.runAsync(() async {
      final rootId = await store.addRoot(
        sourceId: 'local',
        kind: MediaSourceKind.local,
        path: 'TV',
        type: FilmMediaType.tv,
        name: 'Source A',
      );
      final root = (await store.root(rootId))!;
      final generation = await store.beginScan(rootId);
      await store.stage(root, generation, [
        for (final name in [
          '01-A.mkv',
          '01-B.mkv',
          '02.mkv',
          'Special.mkv',
          'Unmapped.mkv',
        ])
          FilmScanEntry(
            path: '$longFolder/$name',
            parentPath: longFolder,
            name: name,
            mediaKind: 'video',
          ),
      ]);
      await store.commitScan(rootId, generation, cancelled: () => false);
      await store.bind(
        await store.resources(),
        FilmWork(
          type: FilmMediaType.tv,
          tmdbId: 77,
          title: 'Show',
          originalTitle: 'Show',
          overview: '',
          language: 'zh-CN',
          metadata: const {},
        ),
      );
      final rows = {for (final r in await store.resources()) r.name: r};
      await store.mapEpisodes({
        rows['01-A.mkv']!: (1, 1),
        rows['01-B.mkv']!: (1, 1),
        rows['02.mkv']!: (2, 1),
        rows['Special.mkv']!: (0, 1),
      }, origin: 'filename');
      return rows;
    }))!;
    final a = rows['01-A.mkv']!.id;
    final b = rows['01-B.mkv']!.id;
    final target = FilmMetadataTarget.resource(a);
    await tester.pumpWidget(
      MaterialApp(
        locale: AppLanguage.simplifiedChinese.locale,
        supportedLocales: AppLanguage.values.map((e) => e.locale),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        theme: AppTheme.dark(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showFilmMetadataEditor(context, catalog, target),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    final list = find.byKey(const Key('episode-mapping-list'));
    final seasonFilter = find.byKey(const Key('episode-mapping-season-filter'));
    final search = find.byKey(const Key('episode-mapping-search'));
    final searchHint = find.descendant(
      of: search,
      matching: find.text('搜索文件名或路径'),
    );
    Future<void> listStart() async {
      tester.widget<CustomScrollView>(list).controller!.jumpTo(0);
      await tester.pumpAndSettle();
    }

    Future<void> reveal(Finder finder) async {
      if (finder.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          finder,
          80,
          scrollable: find
              .descendant(of: list, matching: find.byType(Scrollable))
              .first,
        );
      }
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
    }

    Future<void> openMapping() async {
      await tester.tap(find.text('Open'));
      await settle(tester);
      await tester.tap(find.byKey(const Key('edit-resource-episode-mapping')));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await settle(tester);
      expect(
        find.text('已选 1 · 已修改 0'),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((t) => t.data)
            .toList()
            .toString(),
      );
      await reveal(find.text('01-A.mkv'));
      expect(find.text('01-A.mkv'), findsOneWidget);
      expect(find.text('01-B.mkv'), findsNothing);
      await listStart();
    }

    Finder select(int id) =>
        find.byKey(ValueKey(('episode-mapping-select', id)));
    Finder rowEpisode(int id, int? revision) =>
        find.byKey(ValueKey(('episode-mapping-episode', id, revision)));
    Future<void> tap(Finder finder) async {
      await reveal(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> enter(Finder finder, String value) async {
      await reveal(finder);
      await tester.enterText(finder, value);
      await tester.pumpAndSettle();
    }

    await openMapping();
    for (final size in [const Size(1018, 982), const Size(620, 820)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      expect(find.text('当前季'), findsNothing);
      final countRect = tester.getRect(find.text('已选 1 · 已修改 0'));
      final selectAllRect = tester.getRect(
        find.widgetWithText(OutlinedButton, '全选筛选结果'),
      );
      expect(
        countRect.left >= selectAllRect.right ||
            countRect.top >= selectAllRect.bottom,
        isTrue,
      );
      final searchRect = tester.getRect(search);
      final hintRect = tester.getRect(searchHint);
      expect(searchRect.contains(hintRect.topLeft), isTrue);
      expect(searchRect.contains(hintRect.bottomRight), isTrue);
      final hintColor = tester.widget<Text>(searchHint).style?.color;
      expect(
        hintColor,
        Theme.of(tester.element(search)).inputDecorationTheme.hintStyle?.color,
      );
      expect(hintColor, isNot(Colors.white));
      final row = find.byKey(ValueKey(('episode-mapping-row', a)));
      final episodeField = rowEpisode(a, null);
      await reveal(episodeField);
      final path = find.descendant(
        of: row,
        matching: find.text('Source A · $longFolder/01-A.mkv'),
      );
      final label = find.descendant(of: row, matching: find.text('目标集号'));
      expect(
        tester.getTopLeft(label).dy - tester.getRect(path).bottom,
        greaterThanOrEqualTo(12),
      );
      expect(
        tester.getTopLeft(episodeField).dy - tester.getRect(label).bottom,
        greaterThanOrEqualTo(6),
      );
      expect(tester.widget<Text>(path).maxLines, 2);
      await listStart();
    }
    final hintAnimation = find.descendant(
      of: find.ancestor(
        of: searchHint,
        matching: find.byWidgetPredicate(
          (widget) => widget is AnimatedOpacity && widget.child is Text,
        ),
      ),
      matching: find.byType(FadeTransition),
    );
    double hintOpacity() =>
        tester.widget<FadeTransition>(hintAnimation).opacity.value;
    expect(hintOpacity(), 1);
    await tester.tap(search);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 75));
    expect(hintOpacity(), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(hintOpacity(), 0);
    tester.widget<TextField>(search).focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(hintOpacity(), 1);
    await tap(seasonFilter);
    await tap(find.text('全部季').hitTestable());
    await enter(search, '01-');
    await tap(select(a));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tap(select(b));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(find.text('已选 2 · 已修改 0'), findsOneWidget);
    await tap(find.text('批量编号'));
    await enter(find.byKey(const Key('episode-mapping-batch-season')), '2');
    await enter(find.byKey(const Key('episode-mapping-batch-episode')), '1');
    await tap(find.text('按列表顺序连续编号'));
    expect(find.text('已选 2 · 已修改 2'), findsOneWidget);
    await listStart();
    await reveal(find.text('目标集将有 2 个文件'));
    expect(find.text('目标集将有 2 个文件'), findsOneWidget);
    await enter(rowEpisode(b, 1), '0');
    expect(find.text('编号无效'), findsOneWidget);
    await enter(rowEpisode(b, 1), '5');
    expect((await tester.runAsync(() => store.resource(a)))!.season, 1);
    await listStart();
    await enter(search, '02.mkv');
    final changedOnly = find.widgetWithText(OutlinedButton, '只看已修改');
    final toggleBounds = tester.getRect(changedOnly);
    ui.Tristate toggleState() => tester
        .getSemantics(changedOnly)
        .getSemanticsData()
        .flagsCollection
        .isToggled;
    expect(toggleState(), ui.Tristate.isFalse);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: toggleBounds.center);
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getRect(changedOnly), toggleBounds);
    await mouse.down(toggleBounds.center);
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getRect(changedOnly), toggleBounds);
    await mouse.moveTo(toggleBounds.topLeft - const Offset(8, 8));
    await mouse.up();
    await mouse.removePointer();
    await tester.pumpAndSettle();
    expect(toggleState(), ui.Tristate.isFalse);
    await tap(find.text('只看已修改'));
    expect(toggleState(), ui.Tristate.isTrue);
    expect(tester.getRect(changedOnly), toggleBounds);
    expect(find.text('已选 0 · 已修改 2'), findsOneWidget);
    await reveal(find.text('01-A.mkv'));
    expect(find.text('01-A.mkv'), findsOneWidget);
    expect(find.text('02.mkv'), findsNothing);
    await tap(find.text('基本资料'));
    await enter(find.byKey(const ValueKey('metadata:title')), 'Updated show');
    await tester.tap(find.text('保存'));
    await settle(tester);
    final resultA = (await tester.runAsync(() => store.resource(a)))!;
    final resultB = (await tester.runAsync(() => store.resource(b)))!;
    expect((resultA.season, resultA.episode), (2, 1));
    expect((resultB.season, resultB.episode), (2, 5));
    expect(
      (await tester.runAsync(() => store.work(resultA.workId!)))!.title,
      'Updated show',
    );
    expect(
      (await tester.runAsync(
        () => store.resource(rows['Special.mkv']!.id),
      ))!.season,
      0,
    );
    expect(
      (await tester.runAsync(
        () => store.resource(rows['Unmapped.mkv']!.id),
      ))!.episode,
      isNull,
    );
    await openMapping();
    await enter(rowEpisode(a, null), '10');
    await tap(find.text('取消'));
    await tap(find.text('放弃'));
    await settle(tester);
    expect((await tester.runAsync(() => store.resource(a)))!.episode, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final language in AppLanguage.values) {
    for (final dark in [false, true]) {
      testWidgets('编辑弹窗 ${language.name} dark=$dark 保存取消及窄窗', (tester) async {
        final delayedImages = language == AppLanguage.english && dark
            ? _DeferredImageCandidates()
            : null;
        await tester.binding.setSurfaceSize(const Size(900, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final dir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('metadata-ui-'),
        );
        final store = (await tester.runAsync(
          () => FilmCatalogStore.open(p.join(dir!.path, 'catalog.db')),
        ))!;
        await tester.runAsync(
          () => store.refreshWork(
            FilmWork(
              type: FilmMediaType.movie,
              tmdbId: 77,
              metadataOrigin: delayedImages == null ? 'nfo' : 'network',
              title: 'Original title',
              originalTitle: 'Original',
              overview: 'Overview',
              language: 'zh-CN',
              year: 2020,
              posterPath: '/fixture-poster.png',
              metadata: {
                if (language == AppLanguage.simplifiedChinese && dark)
                  'credits': {
                    'cast': [
                      for (var i = 0; i < 180; i++)
                        {'identity': 'fixture:$i', 'name': '演员 $i'},
                    ],
                  },
                'poster_candidates': [
                  {
                    'file_path': '/fixture-poster.png',
                    'iso_639_1': 'ja',
                    'width': 32,
                    'height': 32,
                  },
                ],
              },
            ),
          ),
        );
        final work = (await tester.runAsync(
          () => store.cachedWork(FilmMediaType.movie, 77),
        ))!;
        final tmdb =
            delayedImages ??
            TmdbMetadataService(credentials: const _NoCredentials());
        final images = FilmCatalogImageCache(
          Directory(p.join(dir!.path, 'cache')),
          tmdb,
        );
        if (delayedImages == null) {
          await tester.runAsync(() async {
            await images.directory.create(recursive: true);
            final poster = img.Image(width: 32, height: 32);
            img.fill(poster, color: img.ColorRgb8(75, 88, 106));
            final bytes = img.encodePng(poster);
            for (final size in ['w300', 'w342']) {
              final key = FilmCatalogImageCache.cacheKey(
                '/fixture-poster.png',
                size,
              );
              await File(
                p.join(images.directory.path, '$key.img'),
              ).writeAsBytes(bytes);
            }
          });
        }
        final catalog = FilmCatalogController(
          store: store,
          tmdb: tmdb,
          images: images,
          sourceFor: (_) => throw UnimplementedError(),
          ownsResources: false,
        );
        final l10n = AppLocalizations(language);
        final previewKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            locale: language.locale,
            supportedLocales: AppLanguage.values.map((e) => e.locale),
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            theme: dark ? AppTheme.dark() : AppTheme.light(),
            builder: (context, child) => RepaintBoundary(
              key: previewKey,
              child: MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.5)),
                child: child!,
              ),
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showFilmMetadataEditor(
                    context,
                    catalog,
                    FilmMetadataTarget.work(work.id),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        final open = find.text('Open');
        Future<void> waitForClose() => pumpUntil(
          tester,
          () => open.hitTestable().evaluate().isNotEmpty,
          reason: '编辑器关闭后入口应重新可点击',
        );

        await tester.tap(open);
        await settle(tester);
        expect(find.byKey(const ValueKey('metadata:title')), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('metadata:title')),
          'Edited title',
        );
        await tester.pump();
        await tester.tap(find.text(l10n.text('保存')).last);
        await waitForClose();
        expect(
          (await tester.runAsync(() => store.work(work.id)))!.title,
          'Edited title',
        );
        await tester.tap(open);
        await settle(tester);
        await tester.enterText(
          find.byKey(const ValueKey('metadata:title')),
          'Discard title',
        );
        await tester.tap(find.text(l10n.text('取消')).last);
        await tester.pumpAndSettle();
        expect(find.text(l10n.text('保存修改？')), findsOneWidget);
        await tester.tap(find.text(l10n.text('放弃')));
        await waitForClose();
        expect(
          (await tester.runAsync(() => store.work(work.id)))!.title,
          'Edited title',
        );
        await tester.tap(open);
        await settle(tester);
        if (language == AppLanguage.simplifiedChinese && dark) {
          final indicator = find.descendant(
            of: find.byType(FilmSegmentedControl<int>),
            matching: find.byType(FractionallySizedBox),
          );
          final start = tester.getCenter(indicator).dx;
          await tester.tap(find.text('分类与人员'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byType(CustomScrollView), findsNothing);
          final moving = tester.getCenter(indicator).dx;
          await tester.pumpAndSettle();
          expect(moving, greaterThan(start));
          expect(moving, lessThan(tester.getCenter(indicator).dx));
          final scrollable = find
              .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              )
              .first;
          final page = tester.state<ScrollableState>(scrollable).position;
          final viewport = tester.getRect(find.byType(CustomScrollView));
          for (final offset in [3200.0, 6400.0, 1600.0]) {
            page.jumpTo(offset);
            await tester.pump();
            final names = tester
                .stateList<EditableTextState>(find.byType(EditableText))
                .map((state) => state.renderEditable)
                .where(
                  (render) =>
                      render.text!.toPlainText().startsWith('演员 ') &&
                      viewport.overlaps(
                        render.localToGlobal(Offset.zero) & render.size,
                      ),
                );
            expect(names, isNotEmpty);
            for (final name in names) {
              expect(
                name.offset.pixels,
                closeTo(0, .01),
                reason: '输入框文字在滚动到 $offset 的首帧应完整显示',
              );
            }
          }
          page.jumpTo(0);
          await tester.pump();
          final heading = find.text('演职员');
          await tester.scrollUntilVisible(heading, 250, scrollable: scrollable);
          final headingActions = find.ancestor(
            of: heading,
            matching: find.byType(Wrap),
          );
          final restoreCredits = find.descendant(
            of: headingActions,
            matching: find.widgetWithText(TextButton, '恢复来源值'),
          );
          expect(
            tester.getCenter(heading).dy,
            closeTo(tester.getCenter(restoreCredits).dy, .5),
          );
          final firstPerson = find.byKey(const ValueKey('fixture:0:name:cast'));
          await tester.scrollUntilVisible(
            firstPerson,
            250,
            scrollable: scrollable,
          );
          expect(firstPerson, findsOneWidget);
          final up = find.widgetWithText(OutlinedButton, '上移').first;
          final down = find.widgetWithText(OutlinedButton, '下移').first;
          expect(tester.widget<OutlinedButton>(up).onPressed, isNull);
          expect(tester.widget<OutlinedButton>(down).onPressed, isNotNull);
          expect(
            find.byKey(const ValueKey('fixture:179:name:cast')),
            findsNothing,
          );
          await tester.enterText(firstPerson, '编辑演员');
          final peopleOffset = page.pixels;
          expect(peopleOffset, greaterThan(0));
          await tester.tap(find.text('基本资料'));
          await tester.pumpAndSettle();
          expect(
            tester.widget<ListView>(find.byType(ListView)).controller!.offset,
            0,
          );
          await tester.tap(find.text('分类与人员'));
          await tester.pumpAndSettle();
          expect(
            tester.state<ScrollableState>(scrollable).position.pixels,
            closeTo(peopleOffset, .01),
          );
          expect(
            tester.widget<TextFormField>(firstPerson).initialValue,
            '编辑演员',
          );
          await tester.tap(find.text('基本资料'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(l10n.text('图片')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(l10n.text('本地图片')), findsNothing);
        await settle(tester);
        expect(find.text(l10n.text('本地图片')), findsOneWidget);
        if (delayedImages != null) {
          final refresh = find.widgetWithText(
            OutlinedButton,
            l10n.text('刷新图片候选'),
          );
          final languageFilter = find.byType(SPDropdownButtonFormField<String>);
          final filterBounds = tester.getRect(languageFilter);
          expect(tester.widget<OutlinedButton>(refresh).onPressed, isNull);
          expect(find.byType(LinearProgressIndicator), findsNothing);
          delayedImages.result.complete({});
          await pumpUntil(
            tester,
            () => tester.widget<OutlinedButton>(refresh).onPressed != null,
            reason: '图片候选写入完成后允许手动刷新',
          );
          expect(tester.widget<OutlinedButton>(refresh).onPressed, isNotNull);
          expect(tester.getRect(languageFilter), filterBounds);
        }
        expect(
          tester
              .widget<SPDropdownButtonFormField<String>>(
                find.byType(SPDropdownButtonFormField<String>),
              )
              .items!
              .map((e) => e.value),
          contains('ja'),
        );
        expect(tester.takeException(), isNull);
        await tester.binding.setSurfaceSize(const Size(620, 820));
        await tester.pumpAndSettle();
        final candidate = find.text('ja · 32×32');
        await tester.scrollUntilVisible(
          candidate,
          180,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        expect(find.text(l10n.text('已选中')), findsNothing);
        final selected = find.ancestor(
          of: candidate,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.selected == true,
          ),
        );
        expect(selected, findsOneWidget);
        final frame = find.descendant(
          of: selected,
          matching: find.byType(AnimatedContainer),
        );
        final shell = tester.widget<AnimatedContainer>(frame);
        final decoration = shell.decoration! as BoxDecoration;
        final scheme = Theme.of(tester.element(frame)).colorScheme;
        expect(shell.duration, const Duration(milliseconds: 120));
        expect(decoration.color, scheme.primary.withValues(alpha: .05));
        expect(decoration.border, Border.all(color: scheme.primary));
        expect(decoration.borderRadius, BorderRadius.circular(12));
        expect(tester.getRect(frame), tester.getRect(selected));
        final marker = find.descendant(
          of: selected,
          matching: find.byIcon(SPIcons.checkmark),
        );
        final fade = find
            .ancestor(of: marker, matching: find.byType(AnimatedOpacity))
            .first;
        expect(tester.getSize(fade), const Size.square(20));
        expect(tester.widget<AnimatedOpacity>(fade).opacity, 1);
        expect(tester.getRect(fade).right, tester.getRect(frame).right - 8);
        expect(tester.getRect(fade).top, tester.getRect(frame).top + 8);
        expect(tester.takeException(), isNull);
        final restore = find.widgetWithText(OutlinedButton, l10n.text('恢复全部'));
        final cancel = find.widgetWithText(OutlinedButton, l10n.text('取消'));
        final save = find.widgetWithText(FilledButton, l10n.text('保存'));
        expect(
          tester.getRect(restore).right,
          lessThan(tester.getRect(cancel).left),
        );
        expect(tester.getCenter(cancel).dy, tester.getCenter(save).dy);
        if (language == AppLanguage.english) {
          final boundary =
              previewKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          await tester.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final file = File(
              'build/metadata-editor-${dark ? 'dark' : 'light'}.png',
            );
            await file.writeAsBytes(data!.buffer.asUint8List());
          });
        }
        await tester.tap(find.text(l10n.text('取消')).last);
        if (language == AppLanguage.simplifiedChinese && dark) {
          await tester.pumpAndSettle();
          await tester.tap(find.text(l10n.text('放弃')));
        }
        await waitForClose();
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(catalog.close);
        images.close();
        tmdb.close();
        await tester.runAsync(() async {
          await store.close();
          await dir.delete(recursive: true);
        });
      });
    }
  }

  for (final imageKey in ['poster_path', 'backdrop_path', 'logo_path']) {
    testWidgets('$imageKey 保存退场每帧保留新图片及选中高亮', (tester) async {
      tester.view.physicalSize = const Size(1440, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const first = '/first.png';
      const second = '/second.png';
      final dir = Directory.systemTemp.createTempSync('metadata-artwork-exit-');
      final tmdb = TmdbMetadataService(credentials: const _NoCredentials());
      final images = FilmCatalogImageCache(
        Directory(p.join(dir.path, 'cache')),
        tmdb,
      );
      final store = (await tester.runAsync(() async {
        await images.directory.create();
        for (final path in [first, second]) {
          final artwork = img.Image(width: 32, height: 32, numChannels: 4);
          img.fill(
            artwork,
            color: path == first
                ? img.ColorRgba8(92, 135, 188, 255)
                : img.ColorRgba8(192, 156, 104, 255),
          );
          final bytes = img.encodePng(artwork);
          for (final size in ['w300', 'w342', 'original']) {
            final key = FilmCatalogImageCache.cacheKey(path, size);
            await File(
              p.join(images.directory.path, '$key.img'),
            ).writeAsBytes(bytes);
          }
        }
        return FilmCatalogStore.open(p.join(dir.path, 'catalog.db'));
      }))!;
      final catalog = FilmCatalogController(
        store: store,
        tmdb: tmdb,
        images: images,
        sourceFor: (_) => throw UnimplementedError(),
        ownsResources: false,
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await catalog.close();
          images.close();
          tmdb.close();
          await store.close();
          await dir.delete(recursive: true);
        });
      });
      final work = (await tester.runAsync(() async {
        await store.refreshWork(
          FilmWork(
            type: FilmMediaType.movie,
            tmdbId: 174,
            metadataOrigin: 'nfo',
            title: 'Sample film',
            originalTitle: 'Sample film',
            overview: '',
            language: 'zh-CN',
            posterPath: imageKey == 'poster_path' ? first : null,
            backdropPath: imageKey == 'backdrop_path' ? first : null,
            metadata: {
              if (imageKey == 'logo_path') imageKey: first,
              imageKey.replaceFirst('_path', '_candidates'): [
                for (final path in [first, second])
                  {'file_path': path, 'width': 32, 'height': 32},
              ],
            },
          ),
        );
        return store.cachedWork(FilmMediaType.movie, 174);
      }))!;
      final target = FilmMetadataTarget.work(work.id);
      await tester.pumpWidget(
        MaterialApp(
          locale: AppLanguage.simplifiedChinese.locale,
          supportedLocales: [AppLanguage.simplifiedChinese.locale],
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: AppTheme.dark(glass: true),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showFilmMetadataEditor(
                  context,
                  catalog,
                  target,
                  image: imageKey,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      Finder candidate(String path) => find.byKey(
        ValueKey(('metadata-artwork-candidate', path)),
        skipOffstage: false,
      );
      bool selected(String path) =>
          tester.widget<Semantics>(candidate(path)).properties.selected!;
      String? preview() => tester
          .widget<FilmArtwork>(
            find.byWidgetPredicate(
              (w) => w is FilmArtwork && w.target == 'w342',
              skipOffstage: false,
            ),
          )
          .path;

      for (final (previous, next, confirmClose) in [
        (first, second, false),
        (second, first, true),
      ]) {
        await tester.tap(find.text('Open'));
        await pumpUntil(
          tester,
          () => candidate(previous).evaluate().isNotEmpty,
          reason: '图片候选已加载',
        );
        await tester.pumpAndSettle();
        expect(selected(previous), isTrue);
        final route = ModalRoute.of(tester.element(candidate(next)))!;
        await tester.ensureVisible(candidate(next));
        await tester.pumpAndSettle();
        await tester.tap(candidate(next));
        await pumpUntil(tester, () => selected(next), reason: '新图片进入草稿');
        await tester.pumpAndSettle();
        final committedPreview = preview();
        expect(committedPreview, startsWith('sp-image:'));

        if (confirmClose) {
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(find.text('保存修改？'), findsOneWidget);
        }
        await tester.tap(find.widgetWithText(FilledButton, '保存').last);
        void expectCommittedArtwork() {
          expect(selected(previous), isFalse, reason: '旧候选不得在保存退场时重新高亮');
          expect(selected(next), isTrue);
          expect(preview(), committedPreview);
        }

        await pumpUntil(
          tester,
          () {
            expectCommittedArtwork();
            return route.animation!.status == AnimationStatus.reverse;
          },
          frameDuration: const Duration(milliseconds: 16),
          reason: '编辑器开始退场',
        );
        while (candidate(next).evaluate().isNotEmpty) {
          expectCommittedArtwork();
          await tester.pump(const Duration(milliseconds: 16));
        }
        final saved = (await tester.runAsync(
          () => store.metadataSnapshot(target),
        ))!;
        expect(saved.values[imageKey], committedPreview);
        expect(saved.values['image_sources'][imageKey], next);
      }
      expect(tester.takeException(), isNull);
    });
  }

  test('人工图片复制去重、取消草稿及清缓存后仍可读取', () async {
    final temp = await Directory.systemTemp.createTemp('metadata-images-');
    final managed = Directory(p.join(temp.path, 'library', 'imported_artwork'));
    final tmdb = TmdbMetadataService();
    final cache = FilmCatalogImageCache(
      Directory(p.join(temp.path, 'cache', 'film_artwork')),
      tmdb,
      managedArtworkDirectory: managed,
    );
    final importer = FilmMetadataArtwork(managed, cache);
    try {
      final source = File(p.join(temp.path, 'source.png'));
      await source.writeAsBytes(
        img.encodePng(img.Image(width: 32, height: 32, numChannels: 4)),
      );
      final ref = await importer.fromFile(source);
      expect(await importer.fromFile(source), ref);
      expect(await managed.list().length, 1);
      await source.delete();
      await importer.cleanup({ref});
      expect(await (await cache.get(ref)).length(), greaterThan(0));
      await cache.clear();
      expect(await (await cache.get(ref)).length(), greaterThan(0));
      importer.track([ref]);
      await importer.cleanup({});
      expect(await managed.list().length, 0);
      final invalid = File(p.join(temp.path, 'bad.png'));
      await invalid.writeAsString('invalid');
      await expectLater(
        importer.fromFile(invalid),
        throwsA(isA<FilmCatalogException>()),
      );
    } finally {
      importer.cancel();
      cache.close();
      tmdb.close();
      await temp.delete(recursive: true);
    }
  });

  test('图片网址下载、流式上限、取消后重试与格式错误', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final temp = await Directory.systemTemp.createTemp('metadata-url-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final png = img.encodePng(img.Image(width: 32, height: 32, numChannels: 4));
    final hanging = Completer<void>();
    final tmdb = TmdbMetadataService();
    final cache = FilmCatalogImageCache(
      Directory(p.join(temp.path, 'cache')),
      tmdb,
      maxImageBytes: 1024,
    );
    final importer = FilmMetadataArtwork(
      Directory(p.join(temp.path, 'assets')),
      cache,
    );
    server.listen((request) async {
      expect(request.headers.value('authorization'), isNull);
      if (request.uri.path == '/hang') {
        request.response.add([1]);
        await request.response.flush();
        if (!hanging.isCompleted) hanging.complete();
        return;
      }
      request.response.add(
        request.uri.path == '/large'
            ? List.filled(2048, 0)
            : request.uri.path == '/bad'
            ? [1, 2, 3]
            : png,
      );
      await request.response.close();
    });
    final base = 'http://127.0.0.1:${server.port}';
    try {
      final first = await importer.fromUrl('$base/image');
      expect(await importer.fromUrl('$base/image'), first);
      await expectLater(
        importer.fromUrl('$base/large'),
        throwsA(isA<FilmCatalogException>()),
      );
      await expectLater(
        importer.fromUrl('$base/bad'),
        throwsA(isA<FilmCatalogException>()),
      );
      final pending = importer.fromUrl('$base/hang');
      final rejected = expectLater(
        pending,
        throwsA(isA<FilmCatalogException>()),
      );
      await hanging.future;
      importer.cancelDownloads();
      await rejected;
      expect(await importer.fromUrl('$base/image'), first);
      await expectLater(
        importer.fromUrl('file:///C:/image.png'),
        throwsA(isA<FilmCatalogException>()),
      );
    } finally {
      importer.cancel();
      await server.close(force: true);
      cache.close();
      tmdb.close();
      await temp.delete(recursive: true);
    }
  });
}
