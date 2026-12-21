import 'package:streampath/presentation/widgets/film_watch_overlay.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/adaptive_film_backdrop.dart';
import 'package:streampath/data/models/video_queue.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/media_library_store.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/local_root_config.dart';
import 'package:streampath/data/models/media_library_config.dart';
import 'package:streampath/data/models/media_library_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/pages/film_detail_page.dart';
import 'package:streampath/presentation/pages/film_library_page.dart';
import 'package:streampath/presentation/pages/film_media_center_page.dart';
import 'package:streampath/presentation/pages/media_library_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/theme/window_appearance_status.dart';
import 'package:streampath/presentation/widgets/cinematic_states.dart';
import 'package:streampath/presentation/widgets/film_artwork_picker.dart';
import 'package:streampath/presentation/widgets/film_continue_card.dart';
import 'package:streampath/presentation/widgets/film_poster_wall.dart';
import 'package:streampath/presentation/widgets/skeleton_scope.dart';
import 'package:streampath/presentation/widgets/film_library_layout.dart';
import 'package:streampath/presentation/widgets/film_navigation_button.dart';
import 'package:streampath/presentation/widgets/film_shelf.dart';
import 'package:streampath/presentation/widgets/directory_wheel_scroll_region.dart';
import 'package:streampath/presentation/widgets/film_work_menu.dart';
import 'package:streampath/presentation/widgets/startup_overlay.dart';
import 'package:streampath/presentation/widgets/sp_back_icon.dart';
import 'package:streampath/presentation/widgets/sp_reorderable.dart';

import 'helpers/pump_until.dart';
import 'helpers/shell_test_app_state.dart';

void main() {
  setUpAll(sqfliteFfiInit);
  late Directory temp;
  late ShellTestAppState app;
  late FilmCatalogController c;
  late PlaybackProgressService progress;
  late FilmCatalogRoot root;
  late List<FilmResource> resources;
  late File picture;
  Finder expectShowAllArrow(WidgetTester tester, Finder label) {
    final button = find.ancestor(of: label, matching: find.byType(TextButton));
    final rotation = find.descendant(
      of: button,
      matching: find.byType(RotatedBox),
    );
    final icon = find.descendant(
      of: rotation,
      matching: find.byType(SPBackIcon),
    );
    expect(tester.widget<RotatedBox>(rotation).quarterTurns, 2);
    expect(tester.getSize(icon), const Size.square(12));
    final arrowRect = tester.getRect(rotation);
    final textRect = tester.getRect(label);
    expect(arrowRect.left - textRect.right, closeTo(4, .01));
    return icon;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Widget frame(
    Widget page, {
    ThemeData? theme,
    AppLanguage language = AppLanguage.simplifiedChinese,
    double scale = 1,
  }) => ChangeNotifierProvider<AppState>.value(
    value: app,
    child: MaterialApp(
      locale: language.locale,
      supportedLocales: AppLanguage.values.map((l) => l.locale),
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
        child: RepaintBoundary(key: const Key('phase4-frame'), child: child!),
      ),
      theme: theme ?? AppTheme.dark(fontFamily: 'FilmTestFont'),
      home: page,
    ),
  );
  Future<void> render(WidgetTester tester, String name) async {
    if (Platform.environment['FILM_PHASE4_RENDER'] != '1') return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const Key('phase4-frame')),
      );
      final image = await boundary.toImage(pixelRatio: 1);
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      image.dispose();
      final out = File(
        p.join(
          Directory.current.path,
          'build',
          'film_phase4_visuals',
          '$name.png',
        ),
      );
      await out.parent.create(recursive: true);
      await out.writeAsBytes(data.buffer.asUint8List());
    });
  }

  Future<void> prepare(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('film_phase4_ui_');
      final config = StreamPathConfigStore.forPath(
        p.join(temp.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          localRoots: [
            LocalRootConfig(
              rootId: 'fixture',
              displayName: 'Fixture',
              path: temp.path,
            ),
          ],
        ),
      );
      progress = await PlaybackProgressService.open(
        p.join(temp.path, 'streampath.db'),
      );
      app = ShellTestAppState(
        configStore: config,
        playbackHistoryStore: PlaybackHistoryStore.forPath(
          p.join(temp.path, 'history.json'),
        ),
        mediaLibraryStore: MediaLibraryStore.forPath(
          p.join(temp.path, 'records.json'),
        ),
        progressService: progress,
      );
      c = await app.getFilmCatalog();
      final id = await c.store.addRoot(
        sourceId: 'local:fixture',
        kind: MediaSourceKind.local,
        path: 'Movies',
        type: FilmMediaType.movie,
        name: 'Movies',
      );
      root = (await c.store.root(id))!;
      final generation = await c.store.beginScan(id);
      await c.store.stage(root, generation, [
        for (final name in ['a.mkv', 'b.mkv', 'c.mkv'])
          FilmScanEntry(
            path: 'Movies/$name',
            parentPath: 'Movies',
            name: name,
            mediaKind: 'video',
          ),
      ]);
      await c.store.commitScan(id, generation, cancelled: () => false);
      resources = await c.store.resources();
      await c.store.bind(
        resources.take(2).toList(),
        const FilmWork(
          type: FilmMediaType.movie,
          tmdbId: 1,
          title: 'A long film title that must remain on a single line',
          originalTitle: 'Long title',
          overview: 'Offline fixture',
          language: 'zh-CN',
          year: 2024,
          posterPath: '/poster.jpg',
          metadata: {
            'runtime': 100,
            'genres': ['动画'],
            'origin_country': ['JP'],
          },
        ),
      );
      await c.store.bind(
        [resources.last],
        const FilmWork(
          type: FilmMediaType.movie,
          tmdbId: 2,
          title: 'Second film',
          originalTitle: 'Second film',
          overview: '',
          language: 'zh-CN',
          year: 1998,
          posterPath: '/second.jpg',
          metadata: {
            'genres': ['科幻'],
            'origin_country': ['US'],
          },
        ),
      );
      for (final resource in await c.store.resources()) {
        await c.store.setExtraType(resource, null);
      }
      resources = await c.store.resources();
      await c.store.saveProbe(resources.first.id, {
        'duration': 7200,
        'state': 'complete',
      });
      await c.store.saveProbe(resources[1].id, {
        'duration': 7500,
        'state': 'complete',
      });
      await c.store.setFavorite(resources.first.workId!, true);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawRect(
        const Rect.fromLTWH(0, 0, 240, 360),
        Paint()..color = const Color(0xFF284D79),
      );
      canvas.drawCircle(
        const Offset(120, 145),
        72,
        Paint()..color = const Color(0xFF67B7D1),
      );
      final drawing = recorder.endRecording();
      final image = await drawing.toImage(240, 360);
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.png,
      ))!.buffer.asUint8List();
      drawing.dispose();
      image.dispose();
      picture = File(p.join(temp.path, 'chosen.png'));
      await picture.writeAsBytes(bytes);
      await c.images.directory.create(recursive: true);
      await File(
        p.join(
          c.images.directory.path,
          '${FilmCatalogImageCache.cacheKey('/poster.jpg', 'w342')}.img',
        ),
      ).writeAsBytes(bytes);
      final font = File(r'C:\Windows\Fonts\msyh.ttc');
      if (await font.exists()) {
        final loader = FontLoader('FilmTestFont')
          ..addFont(
            Future.value(ByteData.sublistView(await font.readAsBytes())),
          );
        await loader.load();
      }
      await app.initializeFilmPlayback();
      await c.refresh();
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        app.dispose();
        await app.closeTestStores();
        await progress.close();
        await temp.delete(recursive: true);
      });
    });
  }

  Future<void> seedContinue(WidgetTester tester) async {
    await tester.runAsync(() async {
      await app.filmMediaLibraryStore!.recordPlayback(
        resources.first.playbackItem,
        playbackSessionId: 'film',
      );
      await app.filmProgressService.saveProgress(
        url: p.join(temp.path, 'Movies', 'a.mkv'),
        profileId: root.sourceId,
        positionMs: 90000,
        durationMs: 7200000,
      );
    });
  }

  testWidgets('影视库页头在四语言与窄窗保持操作入口和待整理角标', (tester) async {
    await prepare(tester);
    await seedContinue(tester);
    await tester.runAsync(() async {
      final font = FontLoader('FilmToolbarTest')
        ..addFont(
          rootBundle.load('assets/fonts/sarasa-ui-sc/SarasaUiSC-Regular.ttf'),
        );
      await font.load();
    });
    final theme = AppTheme.dark(fontFamily: 'FilmToolbarTest');
    tester.view.physicalSize = const Size(1920, 900);
    final page = FilmLibraryPage(sidebarInset: 64, onOpenItem: (_) async {});
    await tester.pumpWidget(frame(page, theme: theme));
    await settle(tester);
    final toolbar = find.byKey(const Key('film-library-toolbar'));
    final searchButton = find.byKey(const Key('film-library-search-toggle'));
    final sourceButton = find.byKey(const Key('film-root-filter'));
    final sortButton = find.byKey(const Key('film-sort-filter'));
    final playlists = find.byKey(const Key('film-playlists-button'));
    final relations = find.byKey(const Key('film-relations-button'));
    final pending = find.byKey(const Key('film-pending-button'));
    final badge = find.descendant(of: pending, matching: find.byType(Badge));
    final indicator = find.byKey(const Key('film-toolbar-popup-indicator'));
    final libraryTitle = find.text('主影视库');
    final librarySelector = find.byKey(const Key('film-library-selector'));
    final dailyTitle = find.text('每日精选');
    final continueTitle = find.text('继续播放');
    final headingRect = tester.getRect(dailyTitle);
    final toolbarRect = tester.getRect(toolbar);
    final dailyShelf = find.ancestor(
      of: dailyTitle,
      matching: find.byType(FilmShelf),
    );
    final firstPoster = find
        .descendant(of: dailyShelf, matching: find.byType(FilmWorkCard))
        .first;
    final posterRect = tester.getRect(firstPoster);
    expect(posterRect.top - headingRect.bottom, inInclusiveRange(12, 20));
    final divider = find.descendant(
      of: toolbar,
      matching: find.byType(VerticalDivider),
    );
    expect(divider, findsOneWidget);
    expect(
      tester.getCenter(divider).dx,
      greaterThan(tester.getCenter(sortButton).dx),
    );
    expect(
      tester.getCenter(divider).dx,
      lessThan(tester.getCenter(playlists).dx),
    );

    IconThemeData glyphTheme(Finder button) => IconTheme.of(
      tester.element(find.descendant(of: button, matching: find.byType(Icon))),
    );
    for (final button in [
      searchButton,
      sourceButton,
      sortButton,
      playlists,
      relations,
      pending,
    ]) {
      expect(glyphTheme(button).color, Colors.white);
      expect(glyphTheme(button).size, 20);
    }
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(searchButton));
    await tester.pump(const Duration(milliseconds: 250));
    expect(glyphTheme(searchButton).color, Colors.white);
    await mouse.removePointer();
    await tester.pump();
    expect(
      tester.renderObject<RenderParagraph>(libraryTitle).text.style!.fontSize,
      24,
    );
    for (final heading in [continueTitle, dailyTitle]) {
      expect(tester.widget<Text>(heading).style!.fontSize, 18);
      expect(tester.getTopLeft(heading).dx, tester.getTopLeft(libraryTitle).dx);
    }
    final libraryArrow = find.descendant(
      of: librarySelector,
      matching: find.byType(Icon),
    );
    expect(
      tester.getRect(libraryTitle).left - tester.getRect(librarySelector).left,
      10,
    );
    expect(
      tester.getRect(librarySelector).right -
          tester.getRect(libraryArrow).right,
      10,
    );

    void expectPopupIndicator(Finder? button) {
      expect(indicator, button == null ? findsNothing : findsOneWidget);
      if (button != null) {
        expect(
          find.descendant(of: button, matching: indicator),
          findsOneWidget,
        );
      }
    }

    expect(tester.widget<Badge>(badge).isLabelVisible, isFalse);
    expect(find.byType(EditableText), findsNothing);
    await render(tester, 'library-header');
    await tester.tap(searchButton);
    await tester.pumpAndSettle();
    final search = find.descendant(
      of: find.byKey(const Key('film-library-search')),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(search).focusNode.hasFocus, isTrue);
    final searchInput = tester.widget<TextField>(
      find.ancestor(of: search, matching: find.byType(TextField)),
    );
    expect(searchInput.decoration!.filled, isFalse);
    expect(searchInput.decoration!.focusedBorder, InputBorder.none);
    final focusOutline = find.ancestor(
      of: search,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.position == DecorationPosition.foreground &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).borderRadius ==
                AppTheme.controlRadius,
      ),
    );
    expect(focusOutline, findsOneWidget);
    expect(tester.getRect(toolbar), toolbarRect);
    expect(tester.getRect(dailyTitle), headingRect);
    expect(tester.getRect(firstPoster), posterRect);
    expectPopupIndicator(searchButton);
    await render(tester, 'library-header-search');
    await tester.tapAt(tester.getCenter(dailyTitle));
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expectPopupIndicator(null);
    await tester.tap(searchButton);
    await tester.pump();
    await tester.tap(searchButton);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expectPopupIndicator(null);

    await tester.tap(searchButton);
    await tester.pump();
    await tester.tap(sourceButton);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(find.byType(PopupMenuItem<int>), findsWidgets);
    expectPopupIndicator(sourceButton);
    await tester.tapAt(tester.getCenter(dailyTitle));
    await tester.pumpAndSettle();
    expect(find.byType(PopupMenuItem<int>), findsNothing);
    expectPopupIndicator(null);

    await tester.tap(sortButton);
    await tester.pumpAndSettle();
    expectPopupIndicator(sortButton);
    final selectedSortEntries = find.byWidgetPredicate(
      (widget) => widget is ColoredBox && widget.color == theme.highlightColor,
    );
    void expectSortHighlights(String mode, String direction) {
      expect(selectedSortEntries, findsNWidgets(2));
      for (final label in [mode, direction]) {
        expect(
          find.descendant(of: selectedSortEntries, matching: find.text(label)),
          findsOneWidget,
        );
      }
    }

    expectSortHighlights('按标题', '升序');
    await tester.tap(find.text('按评分'));
    await settle(tester);
    expect(c.sortMode, FilmCatalogSortMode.rating);
    expectPopupIndicator(null);
    await tester.tap(sortButton);
    await tester.pumpAndSettle();
    expectSortHighlights('按评分', '降序');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(searchButton);
    await tester.pumpAndSettle();
    await tester.enterText(search, 'Fixture');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(search, findsNothing);
    expect(c.query, 'Fixture');
    expectPopupIndicator(null);
    expect(tester.widget<IconButton>(searchButton).focusNode!.hasFocus, isTrue);

    expect(tester.widget<Material>(toolbar).type, MaterialType.transparency);
    final first = find.byKey(const Key('film-toolbar-library'));
    final back = find.byKey(const Key('film-toolbar-home'));
    expect(
      tester.getRect(librarySelector).left - tester.getRect(back).right,
      8,
    );
    expect(tester.getRect(libraryTitle).left - tester.getRect(back).right, 18);
    final last = pending;
    for (final language in AppLanguage.values) {
      await tester.pumpWidget(frame(page, language: language, theme: theme));
      await settle(tester);
      expect(tester.getCenter(last).dy, closeTo(tester.getCenter(first).dy, 1));
      expect(
        tester.getCenter(relations).dx,
        lessThan(tester.getCenter(last).dx),
      );
      expect(tester.getCenter(back).dy, closeTo(tester.getCenter(first).dy, 1));
      expect(tester.getRect(toolbar).right, 1920);
      expect(tester.getRect(last).right, 1920 - 24);
    }

    tester.view.physicalSize = const Size(480, 900);
    await settle(tester);
    expect(tester.getCenter(last).dy, greaterThan(tester.getCenter(first).dy));
    expect(tester.getRect(last).right, 480 - 24);
    await tester.tap(back);
    await settle(tester);
    expect(back, findsNothing);
    expect(last, findsOneWidget);

    for (final (pixels, dpiScale, singleLine) in [
      (const Size(1520, 720), 1.0, true),
      (const Size(1900, 900), 1.25, true),
      (const Size(1920, 1080), 1.5, true),
      (const Size(3040, 1440), 2.0, true),
    ]) {
      tester.view.devicePixelRatio = dpiScale;
      tester.view.physicalSize = pixels;
      await settle(tester);
      final offset = tester.getCenter(last).dy - tester.getCenter(first).dy;
      expect(offset, singleLine ? closeTo(0, 1) : greaterThan(0));
      expect(
        tester.getRect(last).right,
        closeTo(pixels.width / dpiScale - 24, 1),
      );
    }
    c.pendingCount = 3;
    await tester.pumpWidget(frame(page, theme: theme, scale: 2));
    await settle(tester);
    expect(tester.widget<Badge>(badge).isLabelVisible, isTrue);
    expect(
      find.descendant(of: badge, matching: find.text('3')),
      findsOneWidget,
    );
    expect(find.byTooltip('待整理（3）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('来源筛选标签、选中值与菜单随四语言切换', (tester) async {
    await prepare(tester);
    Element? sourceElement;
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      await tester.pumpWidget(
        frame(FilmLibraryPage(onOpenItem: (_) async {}), language: language),
      );
      await settle(tester);
      final source = find.byKey(const ValueKey('film-root-filter'));
      expect(source, findsOneWidget);
      sourceElement ??= tester.element(source);
      expect(tester.element(source), same(sourceElement));
      final label = "${l10n.text('来源')} · ${l10n.text('全部来源')}";
      expect(find.byTooltip(label), findsOneWidget);
      await tester.tap(source);
      await tester.pumpAndSettle();
      expect(find.text(l10n.text('全部来源')), findsWidgets);
      expect(find.text(root.displayName), findsWidgets);
      if (language != AppLanguage.simplifiedChinese) {
        expect(find.text('全部来源'), findsNothing);
        expect(find.text('来源：'), findsNothing);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'continue checkpoint stays above title with unchanged card geometry',
    (tester) async {
      await prepare(tester);
      final record = MediaLibraryRecord(
        item: resources.first.playbackItem,
        updatedAt: DateTime.now(),
      );
      await tester.pumpWidget(
        frame(
          Scaffold(
            body: Center(
              child: SizedBox(
                width: FilmContinueCard.landscapeWidth,
                height: FilmContinueCard.landscapeHeight,
                child: FilmContinueCard(
                  catalog: c,
                  record: record,
                  positionMs: 30000,
                  durationMs: 120000,
                  onTap: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      final card = find.byType(FilmContinueCard);
      final bar = find.descendant(
        of: card,
        matching: find.byType(LinearProgressIndicator),
      );
      expect(bar, findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(bar).value, .25);
      expect(tester.getSize(card), const Size(300, 220));
      final cover = find.descendant(
        of: card,
        matching: find.byType(FilmWatchOverlay),
      );
      expect(tester.getRect(bar).bottom, tester.getRect(cover).bottom);
      final title = find
          .descendant(of: card, matching: find.byType(Text))
          .first;
      expect(tester.getRect(bar).bottom, lessThan(tester.getRect(title).top));
      await render(tester, 'continue-progress');
    },
  );

  testWidgets('封面第二行计数四语言、即时开关与放大文字保持单行', (tester) async {
    await prepare(tester);
    for (final scale in [1.0, 2.0]) {
      for (final language in AppLanguage.values) {
        for (final type in FilmMediaType.values) {
          final suffix = type == FilmMediaType.tv
              ? ['2季', '2季', '2シーズン', '2 seasons'][language.index]
              : ['2项内容', '2項內容', '2件のコンテンツ', '2 items'][language.index];
          await tester.runAsync(
            () => c.store.setPreference('show_poster_content_count', false),
          );
          await tester.pumpWidget(
            frame(
              Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 180,
                    height: 350,
                    child: FilmWorkCard(
                      store: c.store,
                      work: FilmWork(
                        type: type,
                        title: 'Poster title',
                        originalTitle: 'Poster title',
                        overview: '',
                        language: 'zh-CN',
                        year: 2023,
                        resourceCount: 2,
                        seasonCount: 2,
                      ),
                      cache: c.images,
                      onTap: () {},
                      onMenu: (_) {},
                    ),
                  ),
                ),
              ),
              language: language,
              scale: scale,
            ),
          );
          await settle(tester);
          expect(find.text('2023'), findsOneWidget);
          final before = tester.getTopLeft(find.text('Poster title'));
          await tester.runAsync(
            () => c.store.setPreference('show_poster_content_count', true),
          );
          await tester.pump();
          final caption = find.text('2023 · $suffix');
          expect(caption, findsOneWidget);
          expect(tester.widget<Text>(caption).maxLines, 1);
          expect(tester.widget<Text>(caption).style?.fontSize, 12);
          expect(
            tester.widget<Text>(caption).style?.fontWeight,
            FontWeight.w400,
          );
          expect(
            tester.widget<Text>(find.text('Poster title')).style?.fontWeight,
            FontWeight.w500,
          );
          if (scale == 1) {
            expect(
              tester.renderObject<RenderParagraph>(caption).didExceedMaxLines,
              isFalse,
            );
          }
          expect(tester.getTopLeft(find.text('Poster title')), before);
          expect(tester.takeException(), isNull);
          await render(
            tester,
            'poster-count-${language.name}-${type.name}-$scale',
          );
          await tester.runAsync(
            () => c.store.setPreference('show_poster_content_count', false),
          );
          await tester.pump();
          expect(find.text('2023'), findsOneWidget);
        }
      }
    }
  });

  testWidgets('过长的作品标题保持单行省略显示', (tester) async {
    await prepare(tester);
    const title = '这是一个非常非常长的电影标题用来验证卡片截断行为';
    await tester.pumpWidget(
      frame(
        Scaffold(
          body: Center(
            child: SizedBox(
              width: 160,
              height: 320,
              child: FilmWorkCard(
                store: c.store,
                work: FilmWork(
                  type: FilmMediaType.movie,
                  title: title,
                  originalTitle: title,
                  overview: '',
                  language: 'zh-CN',
                ),
                cache: c.images,
                onTap: () {},
                onMenu: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    final titleFinder = find.text(title);
    expect(titleFinder, findsOneWidget);
    final titleText = tester.widget<Text>(titleFinder);
    expect(titleText.maxLines, 1);
    expect(titleText.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(titleFinder).didExceedMaxLines,
      isTrue,
    );
    final cover = find.descendant(
      of: find.byType(FilmWorkCard),
      matching: find.byType(FilmArtwork),
    );
    final bounds = tester.getRect(cover);
    expect(bounds.height, closeTo(1.5 * bounds.width, .001));
    final titleBounds = tester.getRect(titleFinder);
    expect(titleBounds.top - bounds.bottom, closeTo(8, .001));
    expect(find.byTooltip(title), findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    for (final target in [
      bounds.center,
      Offset.zero,
      bounds.center,
      Offset.zero,
    ]) {
      await mouse.moveTo(target);
      for (var frame = 0; frame < 14; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(tester.getRect(titleFinder), titleBounds);
      }
    }
    await mouse.removePointer();
    await render(tester, 'title-truncation');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'card hover keeps markers aligned with the cover and rounded clipping',
    (tester) async {
      await prepare(tester);
      final work = (await tester.runAsync(
        () => c.store.work(resources.first.workId!),
      ))!;
      await tester.pumpWidget(
        frame(
          Scaffold(
            body: Center(
              child: SizedBox(
                width: 220,
                height: 350,
                child: FilmWorkCard(
                  work: work,
                  cache: c.images,
                  store: c.store,
                  onTap: () {},
                  onMenu: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await settle(tester);
      final card = find.byType(FilmWorkCard);
      final overlay = find.descendant(
        of: card,
        matching: find.byType(FilmWatchOverlay),
      );
      expect(
        find.ancestor(of: overlay, matching: find.byType(FilmPosterHover)),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilmPosterHover>(
              find.ancestor(
                of: overlay,
                matching: find.byType(FilmPosterHover),
              ),
            )
            .borderRadius,
        AppTheme.workPosterRadius,
      );
      final cardShape = tester.widget<Card>(
        find.descendant(of: card, matching: find.byType(Card)).first,
      );
      expect(
        (cardShape.shape! as RoundedRectangleBorder).borderRadius,
        AppTheme.workPosterRadius,
      );
      final corner = find.descendant(
        of: overlay,
        matching: find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_UnwatchedCorner',
        ),
      );
      expect(corner, findsOneWidget);
      final cornerRect = tester.getRect(corner);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(card));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        tester.getRect(corner).width,
        closeTo(cornerRect.width * 1.05, .001),
      );
      expect(
        tester.getRect(corner).height,
        closeTo(cornerRect.height * 1.05, .001),
      );
      final artwork = find.descendant(
        of: card,
        matching: find.byType(FilmArtwork),
      );
      expect(
        tester.getRect(artwork).width / tester.getSize(artwork).width,
        closeTo(1.05, .001),
      );
      await tester.runAsync(
        () => c.store.recordVideoProgress(
          VideoProgressUpdate(
            sourceId: resources.first.sourceId,
            path: resources.first.path,
            positionMs: 30000,
            durationMs: 120000,
            recordedAt: DateTime.now(),
          ),
        ),
      );
      await settle(tester);
      final bar = find.descendant(
        of: overlay,
        matching: find.byType(LinearProgressIndicator),
      );
      expect(tester.widget<LinearProgressIndicator>(bar).value, .25);
      final barRect = tester.getRect(bar);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.getRect(bar).width, closeTo(barRect.width / 1.05, .001));
      final clip = find
          .ancestor(of: overlay, matching: find.byType(ClipRRect))
          .first;
      expect(
        tester.widget<ClipRRect>(clip).borderRadius,
        AppTheme.workPosterRadius,
      );
      await mouse.removePointer();
      await render(tester, 'fixed-cover-markers');
    },
  );

  testWidgets('收藏封面与标题年份在窗口、放大及高 DPI 下保持同一左边界', (tester) async {
    await prepare(tester);
    for (final dimensions in [(1280.0, 1.0), (1920.0, 1.0), (2560.0, 1.5)]) {
      tester.view.physicalSize = Size(dimensions.$1, 1080);
      tester.view.devicePixelRatio = dimensions.$2;
      final works = await tester.runAsync(
        () => c.store.works(type: FilmMediaType.movie),
      );
      await tester.pumpWidget(
        frame(
          Scaffold(
            body: FilmPosterGrid(
              store: c.store,
              works: works!,
              cache: c.images,
              onOpen: (_) {},
              onMenu: (_, _) {},
            ),
          ),
          scale: dimensions.$2,
        ),
      );
      await settle(tester);
      final card = find.byType(FilmWorkCard).first;
      final artwork = find
          .descendant(of: card, matching: find.byType(FilmArtwork))
          .first;
      final title = find.descendant(
        of: card,
        matching: find.text(works.first.title),
      );
      final year = find.descendant(
        of: card,
        matching: find.text('${works.first.year}'),
      );
      expect(
        tester.getTopLeft(artwork).dx,
        closeTo(tester.getTopLeft(title).dx, .01),
      );
      expect(
        tester.getTopLeft(artwork).dx,
        closeTo(tester.getTopLeft(year).dx, .01),
      );
      expect(tester.takeException(), isNull);
      await render(
        tester,
        'implicit_favorites_${dimensions.$1}_${dimensions.$2}',
      );
    }
  });

  testWidgets('隐藏主页的最后续播删除后，返回第一帧直接收起栏目', (tester) async {
    await prepare(tester);
    await seedContinue(tester);
    await tester.pumpWidget(frame(FilmLibraryPage(onOpenItem: (_) async {})));
    await settle(tester);
    expect(find.byType(FilmContinueCard), findsOneWidget);
    final home = tester.element(find.byType(FilmLibraryPage));
    Navigator.of(home).push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Child page')),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => app.filmMediaLibraryStore!.removePlayback(
        resources.first.playbackItem,
      ),
    );
    Navigator.of(home).pop();
    await tester.pump();
    expect(find.byType(FilmContinueCard), findsNothing);
    expect(find.text('继续播放'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('启动遮罩等续播查询与背景解码就绪再释放', (tester) async {
    await prepare(tester);
    await seedContinue(tester);
    await tester.runAsync(() async {
      await c.store.setBackgroundPath(picture.path);
    });
    await tester.pumpWidget(
      frame(
        StartupOverlay(
          ready: app.startupReady,
          child: FilmLibraryPage(onOpenItem: (_) async {}),
        ),
      ),
    );
    var observedReady = false;
    for (var i = 0; i < 80; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump(const Duration(milliseconds: 5));
      if (!app.startupReady.value) continue;
      observedReady = true;
      expect(find.byType(FilmContinueCard), findsOneWidget);
      final background = find.byKey(const Key('film-library-background'));
      expect(
        tester
            .widget<RawImage>(
              find.descendant(of: background, matching: find.byType(RawImage)),
            )
            .image,
        isNotNull,
      );
      break;
    }
    expect(observedReady, true);
    await settle(tester);
  });

  testWidgets('主页滚轮在内容和空白处只滚动一次，任务刷新保持控制器与位置', (tester) async {
    await prepare(tester);
    tester.view.physicalSize = const Size(1280, 640);
    await tester.pumpWidget(frame(FilmLibraryPage(onOpenItem: (_) async {})));
    await settle(tester);
    final region = find.ancestor(
      of: find.byKey(const Key('film-home-scroll')),
      matching: find.byType(DirectoryWheelScrollRegion),
    );
    expect(region, findsOneWidget);
    final controller = tester
        .widget<DirectoryWheelScrollRegion>(region)
        .controller;
    expect(controller.positions, hasLength(1));
    final pointer = TestPointer(4, PointerDeviceKind.mouse);
    Future<void> wheel(Offset location) async {
      await tester.sendEventToBinding(pointer.hover(location));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: location,
          scrollDelta: const Offset(0, 80),
        ),
      );
      await tester.pump();
    }

    final area = tester.getRect(region);
    await wheel(Offset(area.left + 60, area.top + 60));
    expect(controller.offset, 80);
    c.busy = true;
    c.scrapePaused = true;
    c.scrapeError = 'noToken';
    await tester.runAsync(() => c.refresh());
    await tester.pump();
    expect(
      tester.widget<DirectoryWheelScrollRegion>(region).controller,
      same(controller),
    );
    expect(controller.offset, 80);
    final refreshed = tester.getRect(region);
    await wheel(Offset(refreshed.right - 50, refreshed.top + 40));
    expect(controller.offset, 160);
    c.busy = false;
    c.scrapeError = null;
    await tester.runAsync(() => c.refresh());
    await tester.pump();
    expect(controller.offset, 160);
    expect(tester.takeException(), isNull);
  });

  testWidgets('封面未观看角标、观看中进度和已看清除使用独立状态', (tester) async {
    await prepare(tester);
    final item = resources.first;
    await tester.pumpWidget(
      frame(
        Center(
          child: SizedBox(
            width: 200,
            height: 300,
            child: FilmWatchOverlay(
              store: c.store,
              resource: item,
              child: const ColoredBox(color: Colors.blue),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    final overlay = find.byType(FilmWatchOverlay);
    expect(
      find.descendant(of: overlay, matching: find.byType(CustomPaint)),
      findsOneWidget,
    );
    await tester.runAsync(
      () => c.store.recordVideoProgress(
        VideoProgressUpdate(
          sourceId: item.sourceId,
          path: item.path,
          positionMs: 50,
          durationMs: 100,
          recordedAt: DateTime.now(),
        ),
      ),
    );
    await settle(tester);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .5,
    );
    await tester.runAsync(() => c.store.markWatched([item], true));
    await settle(tester);
    expect(
      find.descendant(of: overlay, matching: find.byType(CustomPaint)),
      findsNothing,
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.runAsync(() => c.store.markWatched([item], false));
    await settle(tester);
    expect(
      find.descendant(of: overlay, matching: find.byType(CustomPaint)),
      findsOneWidget,
    );
  });

  testWidgets('外部与顶部作品菜单标记所有季，季菜单只标记当前季并包含手动光盘', (tester) async {
    await prepare(tester);
    final series = (await tester.runAsync(() async {
      final id = await c.store.addRoot(
        sourceId: root.sourceId,
        kind: root.sourceKind,
        path: 'TV',
        type: FilmMediaType.tv,
        name: 'TV',
      );
      final tvRoot = (await c.store.root(id))!;
      final generation = await c.store.beginScan(id);
      await c.store.stage(tvRoot, generation, [
        for (final (name, kind) in [
          ('e1.mkv', 'video'),
          ('e2.mkv', 'video'),
          ('disc.iso', 'iso'),
        ])
          FilmScanEntry(
            path: 'TV/$name',
            parentPath: 'TV',
            name: name,
            mediaKind: kind,
          ),
      ]);
      await c.store.commitScan(id, generation, cancelled: () => false);
      await c.store.bind(
        await c.store.resources(rootId: id),
        const FilmWork(
          type: FilmMediaType.tv,
          tmdbId: 77,
          title: 'Series',
          originalTitle: 'Series',
          overview: '',
          language: 'zh-CN',
          metadata: {'presentation_version': 3},
        ),
      );
      final rows = await c.store.resources(rootId: id);
      await c.store.mapEpisodes({
        for (final r in rows.where((r) => !r.isDisc))
          r: (r.name == 'e1.mkv' ? 1 : 2, 1),
      });
      return (await c.store.work(rows.first.workId!))!;
    }))!;
    await tester.pumpWidget(
      frame(
        Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: SizedBox(
                width: 174,
                height: 304,
                child: FilmWorkCard(
                  store: c.store,
                  work: series,
                  cache: c.images,
                  onTap: () {},
                  onMenu: (position) => showFilmWorkMenu(
                    context,
                    catalog: c,
                    work: series,
                    position: position,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.byType(FilmWorkCard), buttons: kSecondaryMouseButton);
    await settle(tester);
    expect(find.text('标记已看完'), findsOneWidget);
    await tester.tap(find.text('标记已看完'));
    await settle(tester);
    Future<List<FilmResource>> rows() => c.store.resources(workId: series.id);
    Future<List<bool>> marks() async => [
      for (final r in await rows())
        (await c.store.resourceWatchState(r))!.fraction == 1,
    ];
    expect(await tester.runAsync(marks), everyElement(true));
    await tester.pumpWidget(
      frame(
        FilmDetailPage(catalog: c, workId: series.id, onOpenItem: (_) async {}),
      ),
    );
    await settle(tester);
    await tester.tap(
      find.byKey(const Key('film-detail-poster')),
      buttons: kSecondaryMouseButton,
    );
    await settle(tester);
    await tester.tap(find.text('标记未观看'));
    await settle(tester);
    expect(await tester.runAsync(marks), everyElement(false));
    await tester.ensureVisible(
      find.descendant(
        of: find.byKey(const Key('film-season-selector')),
        matching: find.byKey(const ValueKey<int?>(1)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('film-season-selector')),
        matching: find.byKey(const ValueKey<int?>(1)),
      ),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(find.byWidgetPredicate((w) => w is PopupMenuItem), findsNWidgets(6));
    await render(tester, 'minimal_season_watch_menu');
    await tester.tap(find.text('标记已看完'));
    await settle(tester);
    final states = await tester.runAsync(
      () async => {
        for (final r in await rows())
          r.name: (await c.store.resourceWatchState(r))!.fraction,
      },
    );
    expect(states, {'e1.mkv': 1.0, 'e2.mkv': 0.0, 'disc.iso': 0.0});
    expect(tester.takeException(), isNull);
  });

  for (final hasContinue in [true, false]) {
    testWidgets(
      'Home return preserves the first frame (continue: $hasContinue)',
      (tester) async {
        await prepare(tester);
        if (hasContinue) await seedContinue(tester);
        await tester.pumpWidget(
          frame(
            FilmLibraryPage(sidebarInset: 64, onOpenItem: (_) async {}),
            scale: hasContinue ? 1 : 2,
          ),
        );
        await settle(tester);
        final state = tester.state(
          find.byType(MediaLibraryPage, skipOffstage: false),
        );
        final continueTop = hasContinue
            ? tester.getTopLeft(find.byType(FilmContinueCard))
            : null;
        Future<void> selectSource() async {
          await tester.tap(find.byKey(const ValueKey('film-root-filter')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Movies').last);
          await settle(tester);
        }

        for (var i = 0; i < 3; i++) {
          await selectSource();
          expect(find.byType(FilmContinueCard), findsNothing);
          final back = find.byType(FilmNavigationBackButton);
          final playlist = find.byKey(const ValueKey('film-playlists-button'));
          final sort = find.byKey(const ValueKey('film-sort-filter'));
          expect(tester.getSize(back), const Size.square(40));
          expect(tester.getSize(playlist), const Size.square(40));
          expect(tester.getSize(sort), const Size.square(40));
          expect(tester.getCenter(sort).dy, tester.getCenter(playlist).dy);
          expect(find.text('主页'), findsNothing);
          expect(find.byTooltip('主页'), findsOneWidget);
          final arrow = find.descendant(
            of: back,
            matching: find.byType(SPBackIcon),
          );
          expect(tester.getSize(arrow), const Size.square(22));
          await tester.tap(back);
          await tester.pump();
          expect(
            find.byType(FilmContinueCard),
            hasContinue ? findsOneWidget : findsNothing,
          );
          expect(
            tester.state(find.byType(MediaLibraryPage, skipOffstage: false)),
            same(state),
          );
          if (hasContinue) {
            expect(
              tester.getTopLeft(find.byType(FilmContinueCard)),
              continueTop,
            );
          }
          await settle(tester);
        }
        if (hasContinue) {
          await selectSource();
          await tester.runAsync(
            () => app.filmMediaLibraryStore!.removePlayback(
              resources.first.playbackItem,
            ),
          );
          await settle(tester);
          await tester.tap(find.byType(FilmNavigationBackButton));
          await tester.pump();
          expect(find.byType(FilmContinueCard), findsNothing);
          expect(find.text('继续播放'), findsNothing);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'Expanded continue shares the library background and sidebar inset',
    (tester) async {
      await prepare(tester);
      await seedContinue(tester);
      await tester.runAsync(() async {
        await c.store.setBackgroundPath(picture.path);
        await c.refresh();
      });
      var plays = 0;
      var menus = 0;
      await tester.pumpWidget(
        frame(
          FilmLibraryPage(
            sidebarInset: 64,
            onOpenItem: (_) async {},
            onContinueSelected: (_) => plays++,
            onContinueMenu: (_, _) => menus++,
          ),
        ),
      );
      await settle(tester);
      final libraryHeader = tester.getRect(
        find.byKey(const ValueKey('film-library-toolbar')),
      );
      final homeHeader = Rect.fromLTWH(0, libraryHeader.top, 1280, 48);
      final continueShelf = find.byWidgetPredicate(
        (w) => w is FilmShelf && w.title == '继续播放',
      );
      final showAll = find.descendant(
        of: continueShelf,
        matching: find.text('查看全部'),
      );
      final showAllArrow = expectShowAllArrow(tester, showAll);
      final scheme = Theme.of(tester.element(showAll)).colorScheme;
      Color? labelColor() =>
          DefaultTextStyle.of(tester.element(showAll)).style.color;
      expect(
        labelColor(),
        scheme.onSurfaceVariant.withValues(
          alpha: scheme.onSurfaceVariant.a * .88,
        ),
      );
      expect(IconTheme.of(tester.element(showAllArrow)).color, labelColor());
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(showAll));
      await tester.pumpAndSettle();
      expect(labelColor(), scheme.onSurface);
      expect(IconTheme.of(tester.element(showAllArrow)).color, labelColor());
      await mouse.removePointer();
      await tester.tap(showAll);
      await settle(tester);
      expect(find.text('主页'), findsNothing);
      expect(find.byType(FilmSubpageAppBar), findsOneWidget);
      final back = find.byType(BackButton);
      expect(tester.getRect(back).left, greaterThanOrEqualTo(64));
      expect(tester.getRect(find.byType(AppBar)), homeHeader);
      expect(
        tester.getTopLeft(find.text('继续播放')).dx,
        64 + 56 + AppTheme.pageInset,
      );
      expect(tester.getCenter(find.text('继续播放')).dy, homeHeader.center.dy);
      final row = find.byType(FilmLibraryListTile);
      expect(row, findsOneWidget);
      expect(tester.getTopLeft(row).dx, 80);
      expect(find.byType(GridView), findsNothing);
      final tile = tester.widget<ListTile>(
        find.descendant(of: row, matching: find.byType(ListTile)),
      );
      expect((tile.leading! as SizedBox).width, 96);
      expect((tile.leading! as SizedBox).height, 54);
      final background = find.byKey(const Key('film-library-background'));
      expect(background, findsOneWidget);
      expect(tester.getRect(background), const Rect.fromLTWH(0, 0, 1280, 900));
      expect(
        tester.widget<AdaptiveFilmBackdrop>(background).file!.path,
        picture.path,
      );
      expect(
        tester
            .widget<RawImage>(
              find.descendant(
                of: background,
                matching: find.byKey(const Key('adaptive-backdrop-sharp')),
              ),
            )
            .image,
        isNotNull,
      );
      await render(tester, 'continue-expanded');
      await tester.tap(find.byType(FilmContinueCard));
      await tester.tap(
        find.byType(FilmContinueCard),
        buttons: kSecondaryMouseButton,
      );
      expect(plays, 1);
      expect(menus, 1);
      await tester.runAsync(() async {
        await c.store.setBackgroundPath(null);
        await c.refresh();
      });
      for (final theme in [
        AppTheme.dark(),
        AppTheme.dark(glass: true, windowBackdrop: WindowBackdropType.mica),
        AppTheme.light(
          glass: true,
          windowBackdrop: WindowBackdropType.systemAcrylic,
        ),
      ]) {
        await tester.pumpWidget(
          frame(
            FilmLibraryPage(sidebarInset: 64, onOpenItem: (_) async {}),
            theme: theme,
          ),
        );
        await settle(tester);
        expect(
          tester
              .widget<ColoredBox>(
                find.descendant(
                  of: background,
                  matching: find.byType(ColoredBox),
                ),
              )
              .color,
          theme.scaffoldBackgroundColor,
        );
        expect(tester.getRect(find.byType(AppBar)), homeHeader);
      }
      await tester.tap(back);
      await tester.pump();
      await settle(tester);
      expect(find.byType(FilmContinueCard), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('继续播放拖动顺序在影视主页与展开页共享，媒体中心沿用原顺序', (tester) async {
    await prepare(tester);
    final store = app.filmMediaLibraryStore!;
    final progress = app.filmProgressService;
    String progressUrl(MediaLibraryItem item) =>
        p.normalize(p.join(temp.path, item.targetPath));
    Future<void> seed(FilmResource resource, String session) async {
      await store.recordPlayback(
        resource.playbackItem,
        playbackSessionId: session,
      );
      await progress.saveProgress(
        url: progressUrl(resource.playbackItem),
        profileId: root.sourceId,
        positionMs: 90000,
        durationMs: 7200000,
      );
    }

    Future<List<MediaLibraryRecord>> history() =>
        store.playbackHistory(root.sourceId, audio: false);

    await tester.runAsync(() async {
      await seed(resources.first, 'first');
      await seed(resources.last, 'last');
    });
    final original = (await tester.runAsync(history))!;
    final originalKeys = original.map((record) => record.recordKey).toList();
    final selected = <String>[];
    await tester.pumpWidget(
      frame(
        FilmLibraryPage(
          sidebarInset: 64,
          onOpenItem: (_) async {},
          onContinueSelected: (record) => selected.add(record.recordKey),
          onContinueMenu: (_, _) {},
        ),
      ),
    );
    await settle(tester);

    List<String> visibleOrder() {
      final cards = tester
          .widgetList<FilmContinueCard>(find.byType(FilmContinueCard))
          .toList();
      Offset positionOf(FilmContinueCard card) =>
          tester.getTopLeft(find.byKey(card.key!));
      cards.sort((a, b) {
        final first = positionOf(a);
        final second = positionOf(b);
        final vertical = first.dy.compareTo(second.dy);
        return vertical == 0 ? first.dx.compareTo(second.dx) : vertical;
      });
      return cards.map((card) => card.record.recordKey).toList();
    }

    final shelf = find.byWidgetPredicate(
      (widget) => widget is FilmShelf && widget.title == '继续播放',
    );
    Future<void> openList() async {
      await tester.tap(find.descendant(of: shelf, matching: find.text('查看全部')));
      await settle(tester);
    }

    await openList();
    expect(visibleOrder(), originalKeys);
    final handles = find.byType(SPReorderHandle);
    expect(handles, findsNWidgets(2));
    expect(find.byTooltip('拖动排序'), findsNWidgets(2));
    expect(
      IconTheme.of(tester.element(handles.first)),
      IconTheme.of(tester.element(find.byType(ReorderableListView))),
    );
    expect(
      tester.getCenter(handles.first).dx,
      greaterThan(tester.getCenter(find.byTooltip('更多操作').first).dx),
    );
    final first = tester.getCenter(handles.first);
    final second = tester.getCenter(handles.last);
    final drag = await tester.startGesture(first);
    await drag.moveBy(const Offset(0, 20));
    await tester.pump(const Duration(milliseconds: 250));
    await drag.moveTo(second - const Offset(0, 10));
    await tester.pump(const Duration(milliseconds: 500));
    await drag.up();
    final reordered = originalKeys.reversed.toList();
    for (var frame = 0; frame < 20; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (frame < 16) continue;
      expect(visibleOrder(), reordered, reason: '落位后第 ${frame + 1} 帧');
    }
    await settle(tester);
    expect(visibleOrder(), reordered);
    expect(
      (await tester.runAsync(history))!.map((record) => record.toJson()),
      original.map((record) => record.toJson()),
    );
    final url = progressUrl(original.first.item);
    expect(
      (await tester.runAsync(
        () => progress.getProgress(url, profileId: root.sourceId),
      ))!.positionMs,
      90000,
    );
    await tester.tap(find.byKey(ValueKey(reordered.first)));
    expect(selected, [reordered.first]);
    await tester.runAsync(() async {
      await progress.saveProgress(
        url: url,
        profileId: root.sourceId,
        positionMs: 125000,
        durationMs: 7200000,
      );
    });
    await settle(tester);
    expect(visibleOrder(), reordered);
    expect(
      tester
          .widget<FilmContinueCard>(find.byKey(ValueKey(originalKeys.first)))
          .positionMs,
      125000,
    );

    final pendingDrag = await tester.startGesture(
      tester.getCenter(handles.first),
    );
    await pendingDrag.moveBy(const Offset(0, 20));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() => seed(resources[1], 'new'));
    await settle(tester);
    final freshKeys = (await tester.runAsync(
      history,
    ))!.map((record) => record.recordKey).toList();
    final added = freshKeys.singleWhere((key) => !reordered.contains(key));
    await pendingDrag.up();
    await settle(tester);
    expect(visibleOrder(), [...reordered, added]);

    await tester.tap(find.byType(BackButton));
    await settle(tester);
    expect(visibleOrder(), [...reordered, added]);
    expect(handles, findsNothing);
    await openList();
    expect(visibleOrder(), [...reordered, added]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      frame(
        FilmMediaCenterPage(
          onOpenItem: (_) {},
          onOpenLegacyItem: (_) {},
          onContinueSelected: (_) {},
          onContinueMenu: (_, _) {},
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('继续播放'));
    await settle(tester);
    expect(visibleOrder(), freshKeys);
    expect(handles, findsNothing);

    await tester.pumpWidget(frame(FilmLibraryPage(onOpenItem: (_) async {})));
    await settle(tester);
    expect(visibleOrder(), [...reordered, added]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'source shading follows the poster while both labels stay still',
    (tester) async {
      await prepare(tester);
      c.rootCoverFiles[root.id] = picture;
      await tester.pumpWidget(frame(FilmLibraryPage(onOpenItem: (_) async {})));
      await settle(tester);
      final shelf = find.byWidgetPredicate(
        (w) => w is FilmShelf && w.title == '媒体来源',
      );
      final card = find
          .descendant(of: shelf, matching: find.byType(FilmPosterHover))
          .first;
      final image = find
          .descendant(of: card, matching: find.byType(Image))
          .first;
      final shade = find.descendant(
        of: card,
        matching: find.byWidgetPredicate(
          (w) =>
              w is ColoredBox && w.color == Colors.black.withValues(alpha: .35),
        ),
      );
      expect(shade, findsOneWidget);
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      final labels = find.descendant(of: card, matching: find.byType(Text));
      final labelRects = labels
          .evaluate()
          .map((e) => tester.getRect(find.byWidget(e.widget)))
          .toList();
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      final original = tester.getRect(image);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(card));
      for (var i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final shadeRect = tester.getRect(shade);
        final imageRect = tester.getRect(image);
        expect(shadeRect.left, closeTo(imageRect.left, .001));
        expect(shadeRect.top, closeTo(imageRect.top, .001));
        expect(shadeRect.width, closeTo(imageRect.width, .001));
        expect(shadeRect.height, closeTo(imageRect.height, .001));
        expect(
          labels.evaluate().map((e) => tester.getRect(find.byWidget(e.widget))),
          labelRects,
        );
      }
      expect(tester.getRect(image).width, closeTo(original.width * 1.05, .01));
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(tester.getRect(shade).width, closeTo(original.width, .001));
      expect(tester.getRect(shade).top, closeTo(original.top, .001));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('默认背景随主题材质变化，筛选无布局进度条，封面单行并轻微放大', (tester) async {
    await prepare(tester);
    final page = FilmLibraryPage(onOpenItem: (_) async {});
    for (final theme in [
      AppTheme.dark(),
      AppTheme.dark(glass: true, windowBackdrop: WindowBackdropType.mica),
      AppTheme.light(
        glass: true,
        windowBackdrop: WindowBackdropType.systemAcrylic,
      ),
    ]) {
      await tester.pumpWidget(frame(page, theme: theme));
      await settle(tester);
      expect(
        tester
            .widget<ColoredBox>(
              find.descendant(
                of: find.byKey(const Key('film-library-background')),
                matching: find.byType(ColoredBox),
              ),
            )
            .color,
        theme.scaffoldBackgroundColor,
      );
      expect(find.byType(LinearProgressIndicator), findsNothing);
    }
    await tester.pumpWidget(frame(page));
    await settle(tester);
    final card = find
        .byWidgetPredicate(
          (widget) =>
              widget is FilmWorkCard &&
              widget.work.title.startsWith('A long film'),
        )
        .first;
    final title = tester
        .widgetList<Text>(
          find.descendant(of: card, matching: find.byType(Text)),
        )
        .firstWhere((w) => w.data!.startsWith('A long film'));
    expect(title.maxLines, 1);
    expect(title.overflow, TextOverflow.ellipsis);
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer();
    await pointer.moveTo(tester.getCenter(card));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final artwork = find.descendant(
      of: card,
      matching: find.byType(FilmArtwork),
    );
    expect(
      tester.getRect(artwork).width / tester.getSize(artwork).width,
      closeTo(1.05, .001),
    );
    await pointer.removePointer();
    await render(tester, 'home');
    final source = find.widgetWithText(Card, 'Movies').last;
    expect(
      find.ancestor(of: source, matching: find.byType(FilmPosterHover)),
      findsOneWidget,
    );
    await tester.ensureVisible(source);
    await tester.pumpAndSettle();
    final sourceSize = tester.getSize(source);
    final sourcePointer = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await sourcePointer.addPointer(location: Offset.zero);
    await sourcePointer.moveTo(tester.getCenter(source));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.getRect(source).width, closeTo(sourceSize.width, .001));
    await sourcePointer.removePointer();
    final rightClick = await tester.createGesture(
      buttons: kSecondaryMouseButton,
    );
    await rightClick.down(tester.getCenter(source));
    await tester.pump(const Duration(milliseconds: 200));
    await rightClick.up();
    await settle(tester);
    expect(find.text('编辑影视目录'), findsOneWidget);
    expect(find.text('修改图片'), findsOneWidget);
    expect(find.text('设置全局背景'), findsNothing);
    await tester.tap(find.text('编辑影视目录'));
    await settle(tester);
    final name = find.byWidgetPredicate(
      (w) => w is TextField && w.controller?.text == 'Movies',
    );
    await tester.enterText(name, 'Renamed source');
    await tester.tap(find.text('保存'));
    await settle(tester);
    expect(
      (await tester.runAsync(() => c.store.root(root.id)))!.displayName,
      'Renamed source',
    );
    expect(
      (await tester.runAsync(() => c.store.resources()))!.first.workId,
      resources.first.workId,
    );
    await tester.pumpWidget(
      frame(
        FilmDetailPage(
          catalog: c,
          workId: resources.first.workId!,
          onOpenItem: (_) async {},
        ),
      ),
    );
    await settle(tester);
    expect(
      find.descendant(
        of: find.byKey(const Key('film-detail-metadata')),
        matching: find.text('120 & 125 分钟'),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('film-detail-poster')),
      buttons: kSecondaryMouseButton,
    );
    await settle(tester);
    expect(find.text('纠正作品匹配'), findsOneWidget);
    await tester.tapAt(const Offset(1150, 850));
    await settle(tester);
    await render(tester, 'detail');
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地与已缓存图片持久复制，自定义来源固定封面，默认恢复轮换', (tester) async {
    await prepare(tester);
    const channel = MethodChannel('streampath/folder_picker');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'pickImage');
      return picture.path;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      frame(
        Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                TextButton(
                  onPressed: () =>
                      showFilmArtworkPicker(context, c, rootId: root.id),
                  child: const Text('Open'),
                ),
                TextButton(
                  onPressed: () => showFilmArtworkPicker(context, c),
                  child: const Text('Background'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await settle(tester);
    expect(find.byType(Image), findsOneWidget);
    await tester.runAsync(() async {
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '选择本地图片'))
          .onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await settle(tester);
    final custom = await tester.runAsync(
      () => c.store.customRootCover(root.id),
    );
    expect(
      custom,
      isNotNull,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((w) => w.data)
          .join('|'),
    );
    expect(custom, contains('film_custom_artwork'));
    await tester.tap(find.text('Background'));
    await settle(tester);
    final gallery = find
        .ancestor(of: find.byType(Image), matching: find.byType(InkWell))
        .first;
    await tester.runAsync(() async {
      tester.widget<InkWell>(gallery).onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await settle(tester);
    expect(c.backgroundFile?.path, custom);
    await tester.runAsync(() async {
      await picture.delete();
      await c.images.clear();
      await c.refresh();
    });
    expect(c.rootCoverFiles[root.id]!.path, custom);
    expect(await tester.runAsync(() => File(custom!).exists()), isTrue);
    await tester.tap(find.text('Open'));
    await settle(tester);
    await tester.tap(find.text('默认'));
    await settle(tester);
    expect(
      await tester.runAsync(() => c.store.customRootCover(root.id)),
      isNull,
    );
    expect(c.rootCoverFiles[root.id], isNull);
    expect(await tester.runAsync(() => c.backgroundFile!.exists()), isTrue);
    await tester.tap(find.text('Background'));
    await settle(tester);
    await tester.tap(find.text('默认'));
    await settle(tester);
    expect(c.backgroundFile, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('媒体中心新增入口在四语言、窄宽窗口和大字号下可访问', (tester) async {
    await prepare(tester);
    final page = FilmMediaCenterPage(
      onOpenItem: (_) {},
      onContinueSelected: (_) {},
      onContinueMenu: (_, _) {},
      onOpenLegacyItem: (_) {},
    );
    for (final language in AppLanguage.values) {
      for (final width in [720.0, 900.0, 1280.0]) {
        for (final scale in [1.0, 2.0]) {
          tester.view.physicalSize = Size(width, 900);
          await tester.pumpWidget(
            frame(page, language: language, scale: scale),
          );
          await settle(tester);
          expect(
            find.text(AppLocalizations(language).text('旧媒体中心')),
            findsOneWidget,
          );
          expect(
            tester.takeException(),
            isNull,
            reason: '$language $width $scale',
          );
        }
      }
    }
  });

  testWidgets('播放海报的季集骨架从第一帧保持到淡出', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      final id = await c.store.addRoot(
        sourceId: root.sourceId,
        kind: MediaSourceKind.local,
        path: 'Series',
        type: FilmMediaType.tv,
        name: 'Series',
      );
      final series = (await c.store.root(id))!;
      final generation = await c.store.beginScan(id);
      await c.store.stage(series, generation, [
        for (final name in ['special.mkv', 'unmapped.mkv'])
          FilmScanEntry(
            path: 'Series/$name',
            parentPath: 'Series',
            name: name,
            mediaKind: 'video',
          ),
      ]);
      await c.store.commitScan(id, generation, cancelled: () => false);
      await c.store.bind(
        await c.store.resources(rootId: id),
        const FilmWork(
          type: FilmMediaType.tv,
          tmdbId: 3,
          title: 'A series with a longer name',
          originalTitle: 'Series',
          overview: '',
          language: 'zh-CN',
        ),
      );
      final special = (await c.store.resourceAt(
        root.sourceId,
        'Series/special.mkv',
      ))!;
      await c.store.mapEpisodes({special: (0, 1)});
      for (final resource in [
        resources.first,
        ...await c.store.resources(rootId: id),
      ]) {
        await c.store.setExtraType(resource, null);
        await app.filmMediaLibraryStore!.recordPlayback(resource.playbackItem);
        await app.filmProgressService.saveProgress(
          url: p.join(temp.path, resource.parentPath, resource.name),
          profileId: root.sourceId,
          positionMs: 90000,
          durationMs: 7200000,
        );
      }
      await c.refresh();
    });
    await tester.pumpWidget(
      frame(
        FilmMediaCenterPage(
          onOpenItem: (_) {},
          onContinueSelected: (_) {},
          onContinueMenu: (_, _) {},
          onOpenLegacyItem: (_) {},
        ),
      ),
    );
    await settle(tester);

    List<Rect> bars(Finder card) => tester
        .elementList(
          find.descendant(
            of: find.descendant(
              of: card,
              matching: find.byType(FilmPosterLabel),
            ),
            matching: find.byType(FractionallySizedBox),
          ),
        )
        .map(
          (element) => tester.getRect(
            find.descendant(
              of: find.byElementPredicate((candidate) => candidate == element),
              matching: find.byType(DecoratedBox),
            ),
          ),
        )
        .toList();

    for (final (tab, baseRows) in [('最近播放', 1), ('继续播放', 2)]) {
      await tester.tap(find.text('收藏'));
      await settle(tester);
      final unlock = Completer<void>();
      late Future<void> transaction;
      await tester.runAsync(() async {
        final db = await databaseFactoryFfi.openDatabase(c.store.path);
        final locked = Completer<void>();
        transaction = db.transaction((txn) async {
          locked.complete();
          await unlock.future;
          if (baseRows == 2) {
            await txn.rawUpdate(
              "UPDATE resources SET season_number = 1, episode_number = 2, episode_mapping_origin = 'manual' WHERE path_key = ?",
              ['series/unmapped.mkv'],
            );
          }
        });
        await locked.future;
      });
      late Map<String, (Finder, Rect, List<Rect>)> first;
      try {
        await tester.tap(find.text(tab));
        for (
          var i = 0;
          i < 25 && find.byType(FilmContinueCard).evaluate().isEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        first = {};
        for (final (name, rows) in [
          ('a.mkv', baseRows),
          ('unmapped.mkv', baseRows),
          ('special.mkv', baseRows + 1),
        ]) {
          final card = find.byWidgetPredicate(
            (w) => w is FilmContinueCard && w.record.item.name == name,
          );
          final cover = find.descendant(
            of: card,
            matching: find.byType(FilmArtwork),
          );
          final labelBars = bars(card);
          expect(
            labelBars,
            hasLength(rows),
            reason: '$tab / $name first skeleton',
          );
          first[name] = (card, tester.getRect(cover), labelBars);
        }
        await tester.pump(const Duration(milliseconds: 144));
        for (final (card, _, labelBars) in first.values) {
          expect(bars(card), labelBars);
        }
      } finally {
        await tester.runAsync(() async {
          unlock.complete();
          await transaction;
        });
      }
      await pumpUntil(
        tester,
        () => first.values.every(
          (row) => tester
              .widgetList<SkeletonLoadBoundary>(
                find.descendant(
                  of: row.$1,
                  matching: find.byType(SkeletonLoadBoundary),
                ),
              )
              .any((boundary) => !boundary.artwork && boundary.ready),
        ),
        reason: 'Episode metadata must replace the initial card data',
        frameDuration: const Duration(milliseconds: 16),
      );
      for (final (card, coverRect, labelBars) in first.values) {
        expect(bars(card), labelBars);
        expect(
          tester.getRect(
            find.descendant(of: card, matching: find.byType(FilmArtwork)),
          ),
          coverRect,
        );
      }
      await tester.pumpAndSettle();
      expect(find.byType(CinematicSkeleton), findsNothing);
      if (baseRows == 2) {
        expect(find.text('第 1 季 · 第 2 集'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('新中心三页签、影视标题搜索、继续进度，旧中心保留布局与来源入口', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      await app.filmMediaLibraryStore!.recordPlayback(
        resources.first.playbackItem,
        playbackSessionId: 'film',
      );
      await app.filmProgressService.saveProgress(
        url: p.join(temp.path, 'Movies', 'a.mkv'),
        profileId: root.sourceId,
        positionMs: 90000,
        durationMs: 7200000,
      );
    });
    var plays = 0;
    await tester.pumpWidget(
      frame(
        FilmMediaCenterPage(
          onOpenItem: (_) => plays++,
          onContinueSelected: (_) => plays++,
          onContinueMenu: (_, _) {},
          onOpenLegacyItem: (_) {},
        ),
      ),
    );
    await settle(tester);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs, hasLength(3));
    expect(find.text('目录'), findsNothing);
    expect(find.text('音频'), findsNothing);
    final header = tester.getRect(find.byType(AppBar));
    final title = tester.getRect(find.text('媒体中心'));
    final filter = tester.getRect(
      find.byKey(const Key('media-library-source-filter')),
    );
    await render(tester, 'center-favorites');
    await tester.tap(find.text('继续播放'));
    await settle(tester);
    expect(find.text('已播放 0:01:30'), findsOneWidget);
    expect(
      tester.widget<FilmContinueCard>(find.byType(FilmContinueCard)).poster,
      isTrue,
    );
    final continueCard = find.byType(FilmContinueCard);
    await pumpUntil(
      tester,
      () => continueCard.hitTestable().evaluate().isNotEmpty,
      reason: 'The continue card accepts taps after the skeleton reveal',
    );
    await render(tester, 'center-continue');
    await tester.tap(continueCard);
    await settle(tester);
    expect(plays, 1);
    await tester.tap(find.text('最近播放'));
    await settle(tester);
    expect(
      find.text('A long film title that must remain on a single line'),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), 'Second');
    await settle(tester);
    expect(find.byType(FilmContinueCard), findsNothing);
    await tester.enterText(find.byType(TextField), 'long film');
    await settle(tester);
    expect(find.byType(FilmContinueCard), findsOneWidget);
    await tester.tap(find.text('旧媒体中心'));
    await settle(tester);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs, hasLength(4));
    expect(find.text('音频'), findsOneWidget);
    expect(tester.getRect(find.byType(AppBar)), header);
    expect(tester.getRect(find.text('媒体中心')).topLeft, title.topLeft);
    expect(tester.getRect(find.text('媒体中心')).height, title.height);
    final legacyFilter = tester.getRect(
      find.byKey(const Key('media-library-source-filter')),
    );
    expect(legacyFilter.size, filter.size);
    expect(legacyFilter.top, filter.top);
    expect(
      legacyFilter.right,
      lessThanOrEqualTo(header.right - AppTheme.pageInset),
    );
    await render(tester, 'center-legacy');
    await tester.tap(find.text('返回新媒体中心'));
    await settle(tester);
    expect(tester.widget<TabBar>(find.byType(TabBar)).tabs, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('影视媒体中心按来源限制续播并即时更新共享分组', (tester) async {
    await prepare(tester);
    Future<void> mutate(Future<void> Function() action) async {
      var done = false;
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = action().whenComplete(() => done = true);
      });
      await pumpUntil(tester, () => done, reason: 'Media update completes');
      await tester.runAsync(() => pending);
      await settle(tester);
    }

    Future<void> configure(MediaLibraryConfig mediaLibrary) async {
      final store = app.configStore;
      final current = store.current;
      await store.save(
        current.copyWithGlobalSettings(
          player: current.toPlayerConfig(),
          appearance: current.appearance,
          mediaLibrary: mediaLibrary,
        ),
      );
      await app.applyMediaLibraryConfig(current.mediaLibrary);
    }

    await tester.runAsync(() async {
      final store = app.configStore;
      await store.save(
        store.current.withLocalRoots([
          ...store.current.localRoots,
          LocalRootConfig(
            rootId: 'second',
            displayName: 'Second source',
            path: p.join(temp.path, 'second'),
          ),
        ]),
      );
      await configure(const MediaLibraryConfig(maxContinuePerLane: 1));
      final records = app.filmMediaLibraryStore!;
      await app.initializeFilmPlayback();
      for (final (index, source) in [
        root.sourceId,
        root.sourceId,
        'local:second',
      ].indexed) {
        final item = MediaLibraryItem(
          sourceId: source,
          sourceKind: MediaSourceKind.local,
          parentPath: 'Movies',
          name: 'Recorded$index.mkv',
          kind: MediaLibraryKind.video,
        );
        await records.recordPlayback(item);
        await app.filmProgressService.saveProgress(
          url: app.resolveMediaLibraryTarget(item)!,
          profileId: source,
          positionMs: 20000,
          durationMs: 80000,
        );
      }
    });
    await tester.pumpWidget(
      frame(
        FilmMediaCenterPage(
          onOpenItem: (_) {},
          onContinueSelected: (_) {},
          onContinueMenu: (_, _) {},
          onOpenLegacyItem: (_) {},
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('继续播放'));
    await settle(tester);
    final cards = find.byType(FilmContinueCard);
    expect(
      tester
          .widgetList<FilmContinueCard>(cards)
          .map((card) => card.record.item.sourceId),
      unorderedEquals([root.sourceId, 'local:second']),
    );

    await mutate(
      () => configure(const MediaLibraryConfig(maxContinuePerLane: 2)),
    );
    expect(cards, findsNWidgets(3));

    final filter = find.byKey(const Key('media-library-source-filter'));
    await tester.tap(filter);
    await settle(tester);
    expect(find.text('本地挂载文件夹共享'), findsOneWidget);
    await tester.tap(find.text('本地挂载文件夹共享'));
    await settle(tester);
    await mutate(
      () => configure(
        const MediaLibraryConfig(
          sharingMode: MediaLibrarySharingMode.independent,
          maxContinuePerLane: 2,
        ),
      ),
    );
    await tester.tap(filter);
    await settle(tester);
    expect(find.text('本地挂载文件夹共享'), findsNothing);
    expect(find.text('Second source'), findsOneWidget);
    await tester.tap(find.text('Second source'));
    await settle(tester);
    await tester.tap(find.text('继续播放'));
    await settle(tester);
    expect(
      tester.widget<FilmContinueCard>(cards).record.item.sourceId,
      'local:second',
    );
    await mutate(() => app.filmMediaLibraryStore!.clearContinuePlayback());
    expect(cards, findsNothing);
    expect(find.text('还没有可继续播放的内容'), findsOneWidget);
    await tester.tap(find.text('最近播放'));
    await settle(tester);
    expect(cards, findsOneWidget);
  });

  testWidgets('新媒体中心继续播放与最近播放空状态复用共享面板', (tester) async {
    await prepare(tester);
    await tester.pumpWidget(
      frame(
        FilmMediaCenterPage(
          onOpenItem: (_) {},
          onContinueSelected: (_) {},
          onContinueMenu: (_, _) {},
          onOpenLegacyItem: (_) {},
        ),
      ),
    );
    await settle(tester);

    await tester.tap(find.text('继续播放'));
    await settle(tester);
    expect(find.text('还没有可继续播放的内容'), findsOneWidget);
    expect(find.byType(ImmersiveEmptyState), findsOneWidget);
    await render(tester, 'center-empty-continue');

    await tester.tap(find.text('最近播放'));
    await settle(tester);
    expect(find.text('还没有最近播放'), findsOneWidget);
    expect(find.byType(ImmersiveEmptyState), findsOneWidget);
    await render(tester, 'center-empty-recent');
    expect(tester.takeException(), isNull);
  });
}
