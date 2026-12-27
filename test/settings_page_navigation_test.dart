import 'package:streampath/presentation/widgets/sp_menu.dart';
import 'package:streampath/data/models/video_window_mode.dart';
import 'helpers/pump_until.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/models/playback_history.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/appearance_config.dart';
import 'package:streampath/data/models/accent_color_preset.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/episode_network_failure_mode.dart';
import 'package:streampath/data/models/media_library_config.dart';
import 'package:streampath/data/models/mcp_autonomy_level.dart';
import 'package:streampath/data/models/openlist_recovery_config.dart';
import 'package:streampath/data/models/server_profile.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/data/models/video_playlist_mode.dart';
import 'package:streampath/domain/services/cache_cleanup_service.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/domain/services/openlist_index_service.dart';
import 'package:streampath/domain/services/openlist_recovery_service.dart';
import 'package:streampath/features/cache_control/models/cache_intelligence_config.dart';
import 'package:streampath/features/cache_control/models/cache_policy_config.dart';
import 'package:streampath/features/cache_control/store/cache_intelligence_config_store.dart';
import 'package:streampath/features/cache_control/store/cache_policy_config_store.dart';
import 'package:streampath/features/cache_expiration/models/cache_expiration_config.dart';
import 'package:streampath/features/cache_expiration/store/cache_expiration_config_store.dart';
import 'package:streampath/presentation/pages/settings_page.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/models/settings_config_draft.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/theme/appearance_controller.dart';
import 'package:streampath/presentation/theme/glass_tokens.dart';
import 'package:streampath/presentation/widgets/directory_wheel_scroll_region.dart';
import 'package:streampath/presentation/widgets/glass_surface.dart';
import 'package:streampath/presentation/widgets/sp_controls.dart';
import 'package:streampath/presentation/widgets/sp_icons.dart';
import 'package:streampath/presentation/widgets/sp_font_picker.dart';
import 'package:streampath/presentation/widgets/settings_group_card.dart';

void main() {
  late Directory tempDir;
  late AppState appState;
  late FilmCatalogController filmCatalog;
  late StreamPathConfigStore configStore;
  late AppearanceController appearanceController;
  late _RecordingWindowAppearanceDriver appearanceDriver;
  late _RecordingCacheCleaner cacheCleaner;
  late _RecordingCacheCleaner learningDataCleaner;
  late CachePolicyConfigStore cachePolicyStore;
  late CacheIntelligenceConfigStore intelligenceStore;
  late CacheExpirationConfigStore expirationStore;

  setUpAll(() => HttpOverrides.global = null);

  setUp(() async {
    SettingsPageMemory.reset();
    tempDir = Directory.systemTemp.createTempSync('settings_page_navigation_');
    configStore = StreamPathConfigStore.forPath(
      '${tempDir.path}${Platform.pathSeparator}stream_path_config.json',
    );
    await configStore.save(StreamPathConfig.defaults());
    appearanceDriver = _RecordingWindowAppearanceDriver();
    appearanceController = AppearanceController(
      initialConfig: configStore.current.appearance,
      driver: appearanceDriver,
    );
    cacheCleaner = _RecordingCacheCleaner();
    learningDataCleaner = _RecordingCacheCleaner();
    cachePolicyStore = CachePolicyConfigStore.forPath(
      '${tempDir.path}${Platform.pathSeparator}cache_policy.json',
    );
    intelligenceStore = CacheIntelligenceConfigStore.forPath(
      '${tempDir.path}${Platform.pathSeparator}cache_intelligence.json',
    );
    expirationStore = CacheExpirationConfigStore.forPath(
      '${tempDir.path}${Platform.pathSeparator}cache_expiration.json',
    );
    final progressService = await PlaybackProgressService.open(
      inMemoryDatabasePath,
      factory: databaseFactoryFfi,
    );
    final filmStore = await FilmCatalogStore.open('${tempDir.path}/films.db');
    final tmdb = TmdbMetadataService(credentials: _NoFilmCredentials());
    filmCatalog = FilmCatalogController(
      store: filmStore,
      tmdb: tmdb,
      images: FilmCatalogImageCache(Directory('${tempDir.path}/images'), tmdb),
      sourceFor: (_) => throw const FilmCatalogException('sourceUnavailable'),
    );
    appState = _SettingsFilmApp(
      filmCatalog,
      configStore: configStore,
      playbackHistoryStore: PlaybackHistoryStore.forPath(
        '${tempDir.path}${Platform.pathSeparator}playback_history.json',
      ),
      progressService: progressService,
      cachePolicyConfigStore: cachePolicyStore,
      cacheIntelligenceConfigStore: intelligenceStore,
      cacheExpirationConfigStore: expirationStore,
      cacheCleaner: cacheCleaner,
      learningDataCleaner: learningDataCleaner,
    );
  });

  tearDown(() async {
    appearanceController.dispose();
    await appState.prepareForClose();
    appState.dispose();
    await filmCatalog.close();
    for (var attempt = 0; attempt < 10 && tempDir.existsSync(); attempt++) {
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  });

  Widget buildSettings({
    ValueChanged<SettingsSection>? onSectionBuilt,
    AppLanguage language = AppLanguage.simplifiedChinese,
    ThemeData? theme,
    double textScale = 1,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: appState),
        ChangeNotifierProvider<AppearanceController>.value(
          value: appearanceController,
        ),
      ],
      child: MaterialApp(
        theme: theme,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        locale: language.locale,
        supportedLocales: AppLanguage.values
            .map((candidate) => candidate.locale)
            .toList(),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: SettingsPage(onSectionBuilt: onSectionBuilt),
      ),
    );
  }

  Future<void> settleFilmSettings(WidgetTester tester) async {
    final namesField = find.byKey(const Key('film-excluded-folders-field'));
    await pumpUntil(
      tester,
      () => namesField.evaluate().isNotEmpty,
      reason: '影视库偏好需要读回已保存的屏蔽规则',
    );
    await tester.pumpAndSettle();
  }

  for (final language in AppLanguage.values) {
    testWidgets('${language.name} 设置缩窄与放大后保持选中分类可见', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1520, 720);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SettingsPageMemory.select(SettingsSection.general);
      final selected = find.byKey(const Key('settings-section-general'));
      final nav = find.byKey(const Key('settings-navigation-bar'));
      final scrollable = find.descendant(
        of: nav,
        matching: find.byType(Scrollable),
      );
      ScrollPosition position() =>
          tester.state<ScrollableState>(scrollable).position;

      void expectVisible() {
        final viewport = tester.getRect(scrollable);
        final button = tester.getRect(selected);
        expect(button.left, greaterThanOrEqualTo(viewport.left - .01));
        expect(button.right, lessThanOrEqualTo(viewport.right + .01));
        expect(selected.hitTestable(), findsOneWidget);
      }

      await tester.pumpWidget(buildSettings(language: language));
      await pumpUntil(
        tester,
        () => selected.evaluate().isNotEmpty,
        reason: '设置页需要完成加载',
      );
      await tester.pumpAndSettle();
      expectVisible();
      tester.view.physicalSize = const Size(760, 720);
      await tester.pumpAndSettle();
      expectVisible();
      for (final scale in [1.25, 1.5, 2.0]) {
        await tester.pumpWidget(
          buildSettings(language: language, textScale: scale),
        );
        await tester.pumpAndSettle();
        expectVisible();
      }

      position().jumpTo(0);
      await tester.pumpAndSettle();
      expect(position().pixels, 0);
      expect(selected.hitTestable(), findsNothing);
      tester.view.physicalSize = const Size(1920, 900);
      await tester.pumpAndSettle();
      expectVisible();
    });
  }

  testWidgets('文件夹屏蔽名称与匹配模式随全部配置保存', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final filmSection = find.byKey(const Key('settings-section-films'));
    final generalSection = find.byKey(const Key('settings-section-general'));
    final save = find.byKey(const Key('save-settings-button'));
    final namesField = find.byKey(const Key('film-excluded-folders-field'));
    final modeField = find.byType(SPDropdownButtonFormField<bool>);
    String namesText() =>
        tester.widget<TextFormField>(namesField).controller!.text;
    bool? exact() =>
        tester.widget<SPDropdownButtonFormField<bool>>(modeField).initialValue;

    Future<void> openFilmSettings() async {
      await tester.tap(filmSection);
      await settleFilmSettings(tester);
      await tester.ensureVisible(namesField);
      await tester.ensureVisible(modeField);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(buildSettings());
    await pumpUntil(
      tester,
      () => filmSection.evaluate().isNotEmpty,
      reason: '设置页需要完成加载',
    );
    await openFilmSettings();
    expect(namesText(), isEmpty);
    expect(exact(), isFalse);
    expect(find.text('保存文件夹屏蔽'), findsNothing);
    expect(find.text('保存后，下次扫描或刮削时清理已入库及待整理的屏蔽资源'), findsNothing);

    const input = ' Specials, 特典, ,Specials ';
    await tester.enterText(namesField, input);
    await tester.ensureVisible(modeField);
    await tester.tap(modeField);
    await tester.pumpAndSettle();
    await tester.tap(find.text('精确匹配（完整名称相同）').last);
    await tester.pumpAndSettle();
    await tester.tap(generalSection);
    await tester.pumpAndSettle();

    final beforeSave = (await tester.runAsync(
      filmCatalog.store.directoryExclusions,
    ))!;
    expect(beforeSave.names, isEmpty);
    expect(beforeSave.exact, isFalse);
    await openFilmSettings();
    expect(namesText(), input);
    expect(exact(), isTrue);

    await tester.tap(generalSection);
    await tester.pumpAndSettle();
    final onPressed = tester.widget<FilledButton>(save).onPressed!;
    await tester.runAsync(() async => onPressed());
    await pumpUntil(
      tester,
      () => find.text('全部配置已保存').evaluate().isNotEmpty,
      reason: '全局保存需要先持久化两项屏蔽设置',
    );

    final saved = (await tester.runAsync(
      filmCatalog.store.directoryExclusions,
    ))!;
    expect(saved.names, ['Specials', '特典']);
    expect(saved.exact, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(buildSettings());
    await pumpUntil(
      tester,
      () => filmSection.evaluate().isNotEmpty,
      reason: '重新打开设置页需要完成加载',
    );
    await openFilmSettings();
    expect(namesText(), 'Specials, 特典');
    expect(exact(), isTrue);
  });

  testWidgets('视频缓存目录草稿随全部配置保存', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const channel = MethodChannel('streampath/folder_picker');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final manual = Directory('${tempDir.path}/手动目录')..createSync();
    final selected = Directory('${tempDir.path}/选择目录')..createSync();
    final cacheConfig = File('${tempDir.path}/config/video_cache.json');
    final defaultDirectory = appState.defaultVideoCacheDirectory;

    await tester.pumpWidget(buildSettings(theme: AppTheme.dark(glass: true)));
    final cacheSection = find.byKey(const Key('settings-section-cache'));
    final generalSection = find.byKey(const Key('settings-section-general'));
    final save = find.byKey(const Key('save-settings-button'));
    final field = find.byKey(const Key('video-cache-directory-field'));
    final picker = find.byTooltip('选择视频缓存目录');
    final reset = find.widgetWithText(SPButton, '恢复默认目录');
    final manage = find.widgetWithText(SPButton, '管理离线视频');
    final automatic = find.widgetWithText(SPToggleTile, '自动缓存外挂文件');
    final audio = find.widgetWithText(SPToggleTile, '缓存外挂音轨');
    String text() => tester.widget<TextFormField>(field).controller!.text;
    Future<void> open(Finder section) async {
      await tester.tap(section);
      await tester.pumpAndSettle();
    }

    Future<void> submit() async {
      final onPressed = tester.widget<FilledButton>(save).onPressed!;
      await tester.runAsync(() async => onPressed());
    }

    await pumpUntil(
      tester,
      () => cacheSection.evaluate().isNotEmpty,
      reason: 'Settings must be loaded before selecting the cache section',
    );
    await open(cacheSection);
    expect(text(), defaultDirectory);
    expect(audio, findsNothing);
    expect(find.text('保存目录'), findsNothing);
    expect(
      tester.widget<SPButton>(reset).kind,
      tester.widget<SPButton>(manage).kind,
    );
    expect(
      (tester.widget<SPButton>(reset).icon! as Icon).icon,
      SPIcons.restore,
    );
    expect(
      (tester.widget<SPButton>(manage).icon! as Icon).icon,
      SPIcons.settings,
    );

    await tester.enterText(field, manual.path);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(appState.videoCacheDirectory, defaultDirectory);
    expect(cacheConfig.existsSync(), isFalse);
    await tester.ensureVisible(automatic);
    await tester.tap(automatic);
    await tester.pumpAndSettle();
    await tester.ensureVisible(audio);
    await tester.tap(audio);
    await tester.pumpAndSettle();
    expect(tester.widget<SPToggleTile>(audio).value, isFalse);
    await open(generalSection);
    await open(cacheSection);
    expect(text(), manual.path);
    await open(generalSection);
    await submit();
    await pumpUntil(
      tester,
      () => appState.videoCacheDirectory == manual.path,
      reason: 'Global save must persist the draft even from another section',
    );
    expect(
      jsonDecode(cacheConfig.readAsStringSync())['directory'],
      manual.path,
    );
    expect(jsonDecode(cacheConfig.readAsStringSync())['attachments'], {
      'enabled': true,
      'subtitles': true,
      'fonts': true,
      'audio': false,
    });

    await open(cacheSection);
    await tester.enterText(field, 'relative');
    await open(generalSection);
    await submit();
    await pumpUntil(
      tester,
      () => find.text('缓存目录不存在').evaluate().isNotEmpty,
      reason: 'An invalid cache path must prevent the global save',
    );
    expect(text(), 'relative');
    expect(appState.videoCacheDirectory, manual.path);
    await tester.pumpAndSettle();

    await tester.ensureVisible(picker);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickDirectory');
      return null;
    });
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(text(), 'relative');

    messenger.setMockMethodCallHandler(channel, (_) async => selected.path);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(text(), selected.path);
    expect(appState.videoCacheDirectory, manual.path);
    await submit();
    await pumpUntil(
      tester,
      () => appState.videoCacheDirectory == selected.path,
      reason: 'Global save must persist the folder picked in the draft',
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(reset);
    await tester.tap(reset);
    await tester.pump();
    expect(text(), defaultDirectory);
    expect(appState.videoCacheDirectory, selected.path);
    await submit();
    await pumpUntil(
      tester,
      () => appState.videoCacheDirectory == defaultDirectory,
      reason: 'Global save must persist the default folder',
    );
    expect(jsonDecode(cacheConfig.readAsStringSync())['directory'], isNull);
  });

  testWidgets('切回播放设置时参数文字在首帧保持独立滚动位置', (tester) async {
    tester.view.physicalSize = const Size(1440, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    final playback = find.byKey(const Key('settings-section-playback'));
    final mediaLibrary = find.byKey(const Key('settings-section-mediaLibrary'));
    final args = find.byKey(const Key('player-args-field'));
    final page = find.byKey(
      const PageStorageKey<String>('settings-page-playback'),
    );
    ScrollController pageScroll() =>
        tester.widget<SingleChildScrollView>(page).controller!;
    ScrollPosition argsScroll() => tester
        .state<ScrollableState>(
          find.descendant(of: args, matching: find.byType(Scrollable)),
        )
        .position;

    await tester.tap(playback);
    await tester.pumpAndSettle();
    final draftArgs = List.generate(
      24,
      (index) => '--fixture-$index',
    ).join('\n');
    tester
            .widget<EditableText>(
              find.descendant(of: args, matching: find.byType(EditableText)),
            )
            .controller
            .text =
        draftArgs;
    await tester.pumpAndSettle();
    await tester.ensureVisible(args);
    await tester.pumpAndSettle();
    final pageOffset = pageScroll().offset;
    expect(pageOffset, greaterThan(0));
    expect(argsScroll().pixels, 0);

    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(mediaLibrary);
      await tester.pumpAndSettle();
      expect(args, findsNothing);
      await tester.tap(playback);
      await tester.pump();
      for (var i = 0; i < 20 && args.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(args, findsOneWidget);
      expect(pageScroll().offset, pageOffset);
      expect(argsScroll().pixels, 0, reason: '参数文字首帧');
      await tester.pump(const Duration(milliseconds: 16));
      expect(argsScroll().pixels, 0);
      await tester.pumpAndSettle();
      expect(argsScroll().pixels, 0);
      expect(tester.widget<TextFormField>(args).controller!.text, draftArgs);
      argsScroll().jumpTo(64);
      await tester.pumpAndSettle();
      expect(argsScroll().pixels, 64);
      expect(pageScroll().offset, pageOffset);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置左右切页仅挂载一个表单，动画帧不重建内容，快速选择定位最后目标', (tester) async {
    tester.view.physicalSize = const Size(1120, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final builds = <SettingsSection, int>{};
    await tester.pumpWidget(
      buildSettings(
        onSectionBuilt: (s) =>
            builds.update(s, (n) => n + 1, ifAbsent: () => 1),
      ),
    );
    await tester.pumpAndSettle();
    final initial = builds[SettingsSection.server]!;
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 30));
      expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    }
    expect(
      tester
          .widget<Transform>(
            find.byKey(
              const ValueKey(('section-slide', SettingsSection.playback)),
            ),
          )
          .transform
          .storage[12],
      greaterThan(0),
    );
    expect(builds[SettingsSection.server], initial);
    expect(builds[SettingsSection.playback], isNull);
    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();
    expect(SettingsPageMemory.selectedSection, SettingsSection.general);
    expect(find.byKey(const Key('reset-settings-button')), findsOneWidget);
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-section-server')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(
      tester
          .widget<Transform>(
            find.byKey(
              const ValueKey(('section-slide', SettingsSection.server)),
              skipOffstage: false,
            ),
          )
          .transform
          .storage[12],
      lessThan(0),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('影视库设置宽窗双列，窄窗及四语言放大文字保留单列卡片', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SettingsPageMemory.select(SettingsSection.films);
    await tester.pumpWidget(buildSettings());
    await settleFilmSettings(tester);
    Finder card(String title) => find.byWidgetPredicate(
      (w) => w is SettingsGroupCard && w.title == title,
    );
    void expectCardGap(String upper, String lower) {
      expect(
        tester.getRect(card(lower)).top - tester.getRect(card(upper)).bottom,
        16,
      );
    }

    expectCardGap('扫描与资源识别', '首页栏目');
    expectCardGap('扫描与资源识别', '显示偏好');
    final scanCard = card('扫描与资源识别');
    final scanToggle = find.descendant(
      of: scanCard,
      matching: find.byType(Switch),
    );
    final scanInterval = find.descendant(
      of: scanCard,
      matching: find.byType(SPDropdownButtonFormField<int>),
    );
    expect(find.text('两次自动扫描之间的间隔'), findsNothing);
    expect(
      tester.getCenter(scanInterval).dy,
      closeTo(tester.getCenter(scanToggle).dy, 0.5),
    );
    expect(
      tester.getTopLeft(card('显示偏好')).dx,
      greaterThan(tester.getTopLeft(card('首页栏目')).dx),
    );
    for (final language in AppLanguage.values) {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.physicalSize = const Size(640, 700);
      await tester.pumpWidget(buildSettings(language: language, textScale: 2));
      await settleFilmSettings(tester);
      expectCardGap('扫描与资源识别', '首页栏目');
      expectCardGap('首页栏目', '显示偏好');
      expectCardGap('显示偏好', '作品关联');
      expect(
        tester.getTopLeft(card('显示偏好')).dx,
        tester.getTopLeft(card('首页栏目')).dx,
      );
      expect(find.byType(SettingsGroupCard), findsNWidgets(7));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('缓存页宽窗配对卡片，保留期限跨双栏，窄窗按顺序单列', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SettingsPageMemory.select(SettingsSection.cache);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    Rect card(String key) => tester.getRect(find.byKey(Key(key)));
    final policy = card('cache-settings-section');
    final intelligence = card('cache-intelligence-settings-section');
    final retention = card('cache-expiration-settings-section');
    final cleanup = card('cache-cleanup-settings-section');
    final learning = card('learning-data-cleanup-settings-section');
    expect(policy.top, intelligence.top);
    expect(policy.right, lessThan(intelligence.left));
    expect(retention.top, greaterThan(policy.bottom));
    expect(retention.top, greaterThan(intelligence.bottom));
    expect(retention.left, policy.left);
    expect(retention.right, intelligence.right);
    expect(
      card('media-metadata-retention-days-field').left,
      card('directory-freshness-minutes-field').left,
    );
    expect(cleanup.top, learning.top);
    expect(cleanup.top, greaterThan(retention.bottom));
    final apply = find.byKey(const Key('cache-intelligence-apply-switch'));
    final description = find.text('在安全范围内调整缓存目标，遵守内存预算，样本不足时沿用原策略。');
    expect(find.descendant(of: apply, matching: description), findsOneWidget);
    expect(find.text('智能修正不会突破内存预算；样本不足时仍使用原策略。'), findsNothing);

    tester.view.physicalSize = const Size(680, 760);
    await tester.pumpAndSettle();
    const groups = [
      'cache-settings-section',
      'cache-intelligence-settings-section',
      'cache-expiration-settings-section',
      'cache-cleanup-settings-section',
      'learning-data-cleanup-settings-section',
    ];
    for (var index = 1; index < groups.length; index++) {
      final previous = card(groups[index - 1]);
      final current = card(groups[index]);
      expect(current.left, previous.left);
      expect(current.top, greaterThan(previous.bottom));
    }
    expect(find.descendant(of: apply, matching: description), findsOneWidget);
    await tester.ensureVisible(apply);
    await tester.tap(find.descendant(of: apply, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(find.text('影子模式：只学习和记录建议，不改变原策略'), findsOneWidget);
    expect(description, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('通用设置中的目录位置记忆和托盘模式可跨分类保存', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SettingsPageMemory.select(SettingsSection.films);
    await tester.pumpWidget(buildSettings());
    await settleFilmSettings(tester);
    final background = find.byKey(const Key('global-background-button'));
    final memory = find.byKey(const Key('directory-memory-mode'));
    expect(background, findsNothing);

    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    expect(memory, findsNothing);
    await tester.tap(background);
    await pumpUntil(
      tester,
      () => find.text('全局背景').evaluate().isNotEmpty,
      reason:
          'The appearance shortcut should open the existing background picker',
    );
    expect(find.text('选择本地图片'), findsOneWidget);
    Navigator.of(tester.element(find.text('选择本地图片'))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();
    expect(background, findsNothing);
    final trayMode = find.byKey(const Key('tray-mode-switch'));
    if (Platform.isWindows) {
      expect(tester.widget<SwitchListTile>(trayMode).value, isFalse);
      await tester.ensureVisible(trayMode);
      await tester.tap(trayMode);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(trayMode).value, isTrue);
      expect(configStore.current.appearance.trayModeEnabled, isFalse);
    }
    await tester.ensureVisible(memory);
    await tester.tap(find.descendant(of: memory, matching: find.text('跨次保留')));
    await tester.pumpAndSettle();
    expect(
      configStore.current.appearance.directoryMemoryMode,
      DirectoryMemoryMode.temporary,
    );
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('save-settings-button')));
    await pumpUntil(
      tester,
      () => find.text('全部配置已保存').evaluate().isNotEmpty,
      reason: 'Global save should finish after leaving the edited category',
    );
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.appearance.trayModeEnabled, Platform.isWindows);
    expect(
      saved.appearance.directoryMemoryMode,
      DirectoryMemoryMode.persistent,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置固定标签在四语言、明暗主题和 1280×720 文字缩放下正常布局', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    for (final language in AppLanguage.values) {
      for (final textScale in [1.0, 1.25, 1.5]) {
        for (final brightness in Brightness.values) {
          await tester.pumpWidget(const SizedBox.shrink());
          SettingsPageMemory.reset();
          await tester.pumpWidget(
            buildSettings(
              language: language,
              theme: brightness == Brightness.light
                  ? AppTheme.light()
                  : AppTheme.dark(),
              textScale: textScale,
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '${language.name}, $brightness, $textScale, general',
          );
          final appearanceTab = find.byKey(
            const Key('settings-section-appearance'),
          );
          await tester.ensureVisible(appearanceTab);
          await tester.tap(appearanceTab);
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '${language.name}, $brightness, $textScale, appearance',
          );
        }
      }
    }
  });

  testWidgets('播放页保留 WebDAV 音轨标注并显示默认开启的远程字体缓存', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    expect(find.text('自动加载外挂音轨'), findsOneWidget);
    expect(find.text('缓存远程外挂字体'), findsOneWidget);
    expect(find.text('蓝光菜单进度'), findsOneWidget);
    final toggle = find.byKey(const Key('webdav-font-cache'));
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
  });

  testWidgets('简洁命名开关默认开启，可保存关闭并重新加载', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final toggle = find.byKey(const Key('video-playlist-simple-naming'));
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    for (
      var i = 0;
      i < 20 && configStore.current.videoPlaylistSimpleNaming;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    expect(configStore.current.videoPlaylistSimpleNaming, isFalse);
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.videoPlaylistSimpleNaming, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类注入开关默认关闭，全部注入开启时不可操作', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final all = find.byKey(const Key('arg-injection-all'));
    await tester.ensureVisible(all);
    expect(tester.widget<SwitchListTile>(all).value, isTrue);
    for (final key in [
      'arg-injection-anime',
      'arg-injection-movie',
      'arg-injection-series',
    ]) {
      final toggle = find.byKey(Key(key));
      await tester.ensureVisible(toggle);
      final tile = tester.widget<SwitchListTile>(toggle);
      expect(tile.value, isFalse, reason: key);
      expect(tile.onChanged, isNull, reason: '$key 应在全部注入开启时变灰');
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭全部注入后可保存动漫注入开关', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final all = find.byKey(const Key('arg-injection-all'));
    await tester.ensureVisible(all);
    await tester.tap(all);
    await tester.pumpAndSettle();
    final anime = find.byKey(const Key('arg-injection-anime'));
    await tester.ensureVisible(anime);
    expect(tester.widget<SwitchListTile>(anime).onChanged, isNotNull);
    await tester.tap(anime);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(anime).value, isTrue);
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    for (
      var i = 0;
      i < 30 && !configStore.current.argInjectionAnimeEnabled;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    expect(configStore.current.argInjectionAllEnabled, isFalse);
    expect(configStore.current.argInjectionAnimeEnabled, isTrue);
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.argInjectionAllEnabled, isFalse);
    expect(saved.argInjectionAnimeEnabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('小数番外开关默认关闭，可保存开启并重新加载', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final toggle = find.byKey(
      const Key('video-playlist-insert-decimal-episodes'),
    );
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    for (
      var i = 0;
      i < 30 && !configStore.current.videoPlaylistInsertDecimalEpisodes;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    expect(configStore.current.videoPlaylistInsertDecimalEpisodes, isTrue);
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.videoPlaylistInsertDecimalEpisodes, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('连续播放与续播的相邻开关间距一致', (tester) async {
    SettingsPageMemory.select(SettingsSection.playback);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    final resume = find.widgetWithText(SPToggleTile, '自动续播');
    final nextSeason = find.byKey(const Key('auto-season-transition'));
    final skipGap = find.byKey(const Key('allow-season-gap'));
    final firstGap =
        tester.getRect(nextSeason).top - tester.getRect(resume).bottom;
    final secondGap =
        tester.getRect(skipGap).top - tester.getRect(nextSeason).bottom;

    expect(firstGap, secondGap);
  });

  testWidgets('剧集网络失败设置默认停止并保存自动切集', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('episode-network-failure-mode'));
    await tester.ensureVisible(field);
    await tester.pumpAndSettle();
    expect(
      tester.widget<FormField<EpisodeNetworkFailureMode>>(field).initialValue,
      EpisodeNetworkFailureMode.stop,
    );
    await tester.tap(field);
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动切集'));
    await tester.pumpAndSettle();
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    await pumpUntil(
      tester,
      () => find.text('全部配置已保存').evaluate().isNotEmpty,
      reason: 'Episode failure mode and related settings finish saving',
    );
    final saved = await tester.runAsync(configStore.load);
    expect(
      saved!.episodeNetworkFailureMode,
      EpisodeNetworkFailureMode.autoSkip,
    );
    expect(
      saved.toPlayerConfig().episodeNetworkFailureMode,
      EpisodeNetworkFailureMode.autoSkip,
    );
    expect(
      StreamPathConfig.fromJson({}).episodeNetworkFailureMode,
      EpisodeNetworkFailureMode.stop,
    );
    await tester.runAsync(configStore.resetToDefaults);
    expect(
      configStore.current.episodeNetworkFailureMode,
      EpisodeNetworkFailureMode.stop,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('隐式集数上限默认 2，可保存为 3 并重新加载', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('implicit-playlist-window-size'));
    await tester.ensureVisible(field);
    expect(tester.widget<TextFormField>(field).controller!.text, '2');
    await tester.enterText(field, '3');
    await tester.pump();
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    for (
      var i = 0;
      i < 30 && configStore.current.implicitPlaylistWindowSize != 3;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    expect(configStore.current.implicitPlaylistWindowSize, 3);
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.implicitPlaylistWindowSize, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('隐式集数上限超出 2～10 时阻止保存', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('implicit-playlist-window-size'));
    await tester.ensureVisible(field);
    await tester.enterText(field, '11');
    await tester.pump();
    tester
        .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
        .onPressed!();
    await tester.pumpAndSettle();
    expect(configStore.current.implicitPlaylistWindowSize, 2);
    expect(find.text('请输入 2.0～10.0 集'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('小数番外开关四语言窄窗放大正常，传统模式禁用并保留选择', (tester) async {
    tester.view.physicalSize = const Size(640, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    for (final language in AppLanguage.values) {
      await tester.pumpWidget(const SizedBox.shrink());
      SettingsPageMemory.select(SettingsSection.playback);
      await tester.pumpWidget(
        buildSettings(language: language, textScale: 1.5),
      );
      await tester.pumpAndSettle();
      final toggle = find.byKey(
        const Key('video-playlist-insert-decimal-episodes'),
      );
      await tester.ensureVisible(toggle);
      expect(
        find.text(AppLocalizations(language).text('按小数集号插入番外')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull, reason: language.name);
    }
    final toggle = find.byKey(
      const Key('video-playlist-insert-decimal-episodes'),
    );
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    final mode = find.byType(SPDropdownButtonFormField<VideoPlaylistMode>);
    await tester.ensureVisible(mode);
    await tester.tap(mode);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Legacy full playlist').last);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNull);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('深色设置按钮对比色与导航图标保持主题层级', (tester) async {
    await tester.pumpWidget(buildSettings(theme: AppTheme.dark()));
    await tester.pumpAndSettle();

    final saveFinder = find.byKey(const Key('save-settings-button'));
    final scheme = Theme.of(tester.element(saveFinder)).colorScheme;
    final saveButton = tester.widget<FilledButton>(saveFinder);
    expect(saveButton.style!.backgroundColor!.resolve({}), scheme.primary);
    expect(saveButton.style!.foregroundColor!.resolve({}), scheme.onPrimary);
    final saveLabel = find.descendant(
      of: saveFinder,
      matching: find.text('保存全部配置'),
    );
    expect(
      DefaultTextStyle.of(tester.element(saveLabel)).style.color,
      scheme.onPrimary,
    );
    expect(
      tester
          .widget<SPGlyph>(
            find.descendant(of: saveFinder, matching: find.byType(SPGlyph)),
          )
          .color,
      scheme.onPrimary,
    );
    expect(
      tester
          .widget<SPGlyph>(
            find.descendant(
              of: find.byKey(const Key('settings-section-server')),
              matching: find.byType(SPGlyph),
            ),
          )
          .color,
      scheme.onPrimary,
    );
    expect(
      tester
          .widget<SPGlyph>(
            find.descendant(
              of: find.byKey(const Key('settings-section-playback')),
              matching: find.byType(SPGlyph),
            ),
          )
          .color,
      Colors.white.withValues(alpha: 0.55),
    );
  });

  testWidgets('保存设置草稿保留侧栏即时切换的简略和悬浮偏好', (tester) async {
    await tester.pumpWidget(buildSettings(theme: AppTheme.light()));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await appState.setSidebarCompact(true);
      await appState.setSidebarMode(SidebarDisplayMode.autoHide);
    });
    await tester.pumpAndSettle();
    final saveButton = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(() async {
      saveButton.onPressed!();
      for (var attempt = 0; attempt < 200; attempt++) {
        await tester.pump();
        if (tester
                .widget<FilledButton>(
                  find.byKey(const Key('save-settings-button')),
                )
                .onPressed !=
            null) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(configStore.current.appearance.sidebarCompact, isTrue);
    expect(
      configStore.current.appearance.sidebarMode,
      SidebarDisplayMode.autoHide,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('强调色可保存、重新加载并切回蓝色，保留其他外观设置', (tester) async {
    await tester.pumpWidget(buildSettings(theme: AppTheme.dark()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    for (final entry in [
      for (final preset in AccentColorPreset.values.reversed)
        (preset.argb, preset.label),
    ]) {
      final selector = find.byKey(const Key('accent-color-selector'));
      await tester.ensureVisible(selector);
      await tester.tap(selector);
      await tester.pumpAndSettle();
      final choice = find.text(entry.$2).last;
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await tester.pumpAndSettle();
      final save = tester.widget<FilledButton>(
        find.byKey(const Key('save-settings-button')),
      );
      await tester.runAsync(() async {
        save.onPressed!();
        for (var i = 0; i < 200; i++) {
          if (configStore.current.appearance.accentColor == entry.$1) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pump();
      await pumpUntil(
        tester,
        () =>
            tester
                .widget<FilledButton>(
                  find.byKey(const Key('save-settings-button')),
                )
                .onPressed !=
            null,
        reason: 'Saving all settings must finish before the page is reloaded',
      );
      await tester.pumpAndSettle();
      expect(configStore.current.appearance.accentColor, entry.$1);
      expect(appearanceController.config.accentColor, entry.$1);
      final readback = StreamPathConfigStore.forPath(
        configStore.configFilePath,
      );
      await tester.runAsync(() => readback.load());
      expect(readback.current.appearance.accentColor, entry.$1);
      expect(appearanceDriver.applied, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(buildSettings(theme: AppTheme.dark()));
      await pumpUntil(
        tester,
        () => selector.evaluate().isNotEmpty,
        reason: 'Reloaded appearance settings must finish reading their drafts',
      );
      await tester.pumpAndSettle();
      final field = tester.widget<SPDropdownButtonFormField<int>>(selector);
      expect(field.initialValue, entry.$1);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('界面页从系统字体列表选择字体并保存', (tester) async {
    const channel = MethodChannel('streampath/appearance');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getInstalledFonts');
      return ['Segoe UI', 'Microsoft YaHei UI'];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(buildSettings(theme: AppTheme.light()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('interface-font-selector')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Microsoft YaHei UI').last);
    await tester.pumpAndSettle();
    expect(
      tester.widget<SPFontPicker>(find.byType(SPFontPicker)).selectedFamily,
      'Microsoft YaHei UI',
    );
    final saveButton = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(() async {
      saveButton.onPressed!();
      for (var i = 0; i < 200; i++) {
        if (configStore.current.appearance.fontFamily == 'Microsoft YaHei UI') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(configStore.current.appearance.fontFamily, 'Microsoft YaHei UI');
    expect(appearanceController.config.fontFamily, 'Microsoft YaHei UI');
    expect(appearanceDriver.applied, isEmpty);
  });

  testWidgets('软件字重滑块分五档，保存后重新读取仍有效', (tester) async {
    await tester.pumpWidget(buildSettings(theme: AppTheme.light()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();

    final slider = find.byKey(const Key('interface-font-weight-slider'));
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).divisions, 4);
    expect(tester.widget<Slider>(slider).label, '默认');
    await tester.drag(slider, Offset(tester.getSize(slider).width / 2, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, 2);
    expect(tester.widget<Slider>(slider).label, '更粗');
    expect(appearanceController.config.fontWeightOffset, 0);

    final save = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(() async {
      save.onPressed!();
      for (var i = 0; i < 200; i++) {
        if (configStore.current.appearance.fontWeightOffset == 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(
      (await tester.runAsync(configStore.load))!.appearance.fontWeightOffset,
      2,
    );
    expect(appearanceController.config.fontWeightOffset, 2);
    expect(appearanceDriver.applied, isEmpty);
  });

  testWidgets('各语言在窄屏与宽屏均可访问全部分类且无溢出', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final language in AppLanguage.values) {
      for (final size in [const Size(800, 600), const Size(1280, 800)]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          buildSettings(language: language, theme: AppTheme.light()),
        );
        await tester.pumpAndSettle();
        for (final section in SettingsSection.values) {
          final tab = find.byKey(Key('settings-section-${section.name}'));
          await tester.ensureVisible(tab);
          await tester.tap(tab);
          if (section == SettingsSection.films) {
            await settleFilmSettings(tester);
          } else {
            await tester.pumpAndSettle();
          }
          expect(
            tester.takeException(),
            isNull,
            reason: '$language $size $section',
          );
          expect(
            find.byKey(const Key('save-settings-button')).hitTestable(),
            findsOneWidget,
          );
        }
      }
    }
  });

  testWidgets('文字放大及深色材质下全部分类无溢出', (tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final scale in [1.25, 1.5]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        buildSettings(
          language: AppLanguage.english,
          theme: AppTheme.dark(glass: true),
        ),
      );
      await tester.pumpAndSettle();
      for (final section in SettingsSection.values) {
        final tab = find.byKey(Key('settings-section-${section.name}'));
        await tester.ensureVisible(tab);
        await tester.tap(tab);
        if (section == SettingsSection.films) {
          await settleFilmSettings(tester);
        } else {
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull, reason: '$scale $section');
      }
    }
  });

  testWidgets('跨双列断点保留输入焦点和未保存草稿', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings(theme: AppTheme.light()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('player-name-field'));
    await tester.enterText(field, '播放器草稿');
    final editable = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    final state = tester.state(editable);
    final focus = tester.widget<EditableText>(editable).focusNode;
    expect(focus.hasFocus, isTrue);
    for (final size in [const Size(800, 600), const Size(1440, 900)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.state(editable), same(state));
      expect(focus.hasFocus, isTrue);
      expect(tester.widget<TextFormField>(field).controller!.text, '播放器草稿');
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('重启目录默认用户目录并可保存安装目录', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    final field = find.byWidgetPredicate(
      (w) => w is SPDropdownButtonFormField<OpenListRestartDirectory>,
    );
    expect(
      tester
          .widget<SPDropdownButtonFormField<OpenListRestartDirectory>>(field)
          .initialValue,
      OpenListRestartDirectory.userProfile,
    );
    await tester.ensureVisible(field);
    await tester.tap(field);
    await tester.pumpAndSettle();
    await tester.tap(find.text('安装路径（程序所在目录）').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('save-settings-button')));
    for (
      var i = 0;
      i < 60 &&
          configStore.current.openListRecovery.restartDirectory !=
              OpenListRestartDirectory.installation;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      configStore.current.openListRecovery.restartDirectory,
      OpenListRestartDirectory.installation,
    );
    expect(
      (await tester.runAsync(
        configStore.load,
      ))!.openListRecovery.restartDirectory,
      OpenListRestartDirectory.installation,
    );
  });

  testWidgets('顶部分类切换后在进程内记住上次页面', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-section-server')), findsOneWidget);
    expect(find.byKey(const Key('settings-section-playback')), findsOneWidget);
    expect(
      find.byKey(const Key('settings-section-mediaLibrary')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('settings-section-cache')), findsOneWidget);
    expect(
      find.byKey(const Key('settings-section-appearance')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('settings-section-diagnostics')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('settings-section-general')), findsOneWidget);
    expect(find.byKey(const Key('openlist-recovery-base-url')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('cache-enabled-switch')), findsOneWidget);
    expect(SettingsPageMemory.selectedSection, SettingsSection.cache);

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('cache-enabled-switch')), findsOneWidget);
    expect(find.byKey(const Key('openlist-recovery-base-url')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('只挂载当前表单且保存会定位其他分类的无效草稿', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('openlist-recovery-base-url')),
      'https://draft.example/dav',
    );
    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('cache-memory-ratio-field')),
      '500',
    );
    await tester.tap(find.byKey(const Key('settings-section-server')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('openlist-recovery-base-url')),
          )
          .controller!
          .text,
      'https://draft.example/dav',
    );

    await tester.tap(find.byKey(const Key('save-settings-button')));
    await tester.pumpAndSettle();

    expect(SettingsPageMemory.selectedSection, SettingsSection.cache);
    expect(find.text('请输入 5.0～50.0 %'), findsOneWidget);
    expect(configStore.current.playerName, 'mpv');
  });

  testWidgets('菜单进度默认独立，可保存共享并切回独立', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    expect(configStore.current.menuProgressSharingEnabled, isFalse);
    for (final sharing in [true, false]) {
      final field = find.byKey(const Key('menu-progress-sharing'));
      await tester.ensureVisible(field);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(find.text(sharing ? '共享（供标题模式续播）' : '独立（不记录进度）').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('save-settings-button')));
      for (
        var i = 0;
        i < 30 && configStore.current.menuProgressSharingEnabled != sharing;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (tester
                .widget<FilledButton>(
                  find.byKey(const Key('save-settings-button')),
                )
                .onPressed !=
            null) {
          break;
        }
      }
      final saved = await tester.runAsync(configStore.load);
      expect(saved!.menuProgressSharingEnabled, sharing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('播放页将歌词开关与样式集中在独立设置卡片', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final card = find.byKey(const Key('audio-lyrics-settings'));
    expect(card, findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.text('MPV 动态歌词')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: card,
        matching: find.byKey(const Key('audio-lyrics-font-family')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: card,
        matching: find.byKey(const Key('audio-lyrics-outline-width')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: card,
        matching: find.byKey(const Key('audio-lyrics-transparency')),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Slider>(find.byKey(const Key('audio-lyrics-outline-width')))
          .value,
      2,
    );
    expect(
      tester
          .widget<Slider>(find.byKey(const Key('audio-lyrics-transparency')))
          .value,
      0,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('媒体中心共享模式可选择并保存', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-mediaLibrary')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sharing-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('save-settings-button')));
    for (
      var i = 0;
      i < 30 &&
          configStore.current.mediaLibrary.sharingMode !=
              MediaLibrarySharingMode.allShared;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(
      configStore.current.mediaLibrary.sharingMode,
      MediaLibrarySharingMode.allShared,
    );
    final saved = await tester.runAsync(configStore.load);
    expect(saved!.mediaLibrary.sharingMode, MediaLibrarySharingMode.allShared);
    expect(tester.takeException(), isNull);
  });

  testWidgets('磨砂设置分组使用无阴影的稳定内容层', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings(theme: AppTheme.dark(glass: true)));
    await tester.pumpAndSettle();

    final flatCards = tester
        .widgetList<GlassSurface>(find.byType(GlassSurface))
        .where(
          (surface) =>
              surface.level == GlassSurfaceLevel.raised &&
              surface.border != null,
        )
        .toList(growable: false);
    expect(flatCards, isNotEmpty);
    for (final card in flatCards) {
      expect(card.showShadow, isFalse);
      expect(card.border, isNotNull);
    }
  });

  testWidgets('已确认缺少增强端点时禁用恢复与索引更新并显示能力摘要', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const profile = ServerProfile(
      profileId: 'alist-360',
      name: 'AList 3.6.0',
      serverUrl: 'https://alist.test/dav',
      username: 'viewer',
      password: 'secret',
      openListRecovery: OpenListRecoveryConfig(
        enabled: true,
        baseUrl: 'https://alist.test',
        token: 'admin-token',
      ),
    );
    await tester.runAsync(
      () => configStore
          .save(StreamPathConfig.defaults().upsertProfile(profile))
          .timeout(const Duration(seconds: 5)),
    );
    final progressService = appState.progressService;
    appState.dispose();
    appState = AppState(
      configStore: configStore,
      playbackHistoryStore: PlaybackHistoryStore.forPath(
        '${tempDir.path}${Platform.pathSeparator}playback_history_capability.json',
      ),
      progressService: progressService,
      openListIndexService: OpenListIndexService(
        requestSender: (uri, {required method, headers, body, timeout}) async {
          if (uri.path == '/api/public/settings') {
            return const OpenListHttpResponse(
              statusCode: 200,
              data: {
                'code': 200,
                'data': {'version': 'v3.6.0'},
              },
            );
          }
          if (uri.path == '/api/admin/index/progress') {
            return const OpenListHttpResponse(
              statusCode: 200,
              data: {
                'code': 200,
                'data': {'is_done': true},
              },
            );
          }
          return const OpenListHttpResponse(statusCode: 404);
        },
      ),
      cachePolicyConfigStore: cachePolicyStore,
      cacheIntelligenceConfigStore: intelligenceStore,
      cacheExpirationConfigStore: expirationStore,
      cacheCleaner: cacheCleaner,
      learningDataCleaner: learningDataCleaner,
    );

    await tester.pumpWidget(buildSettings());
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    final recovery = tester.widget<SwitchListTile>(
      find.byKey(const Key('openlist-recovery-switch')),
    );
    final indexUpdate = tester.widget<SwitchListTile>(
      find.byKey(const Key('openlist-index-auto-update-switch')),
    );
    expect(recovery.onChanged, isNull);
    expect(indexUpdate.onChanged, isNull);
    expect(
      find.descendant(
        of: find.byKey(const Key('openlist-capability-summary')),
        matching: find.textContaining('存储恢复 不可用'),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(buildSettings(language: AppLanguage.english));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('openlist-capability-summary')),
        matching: find.textContaining(
          'Backend v3.6.0 capabilities: Basic WebDAV available',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        'The current backend does not provide the storage recovery endpoint, '
        'so automatic recovery is disabled',
      ),
      findsOneWidget,
    );
  });

  testWidgets('索引轮询只重建当前服务器分类', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const profile = ServerProfile(
      profileId: 'openlist-polling',
      name: 'OpenList polling',
      serverUrl: 'https://openlist.test/dav',
      username: 'viewer',
      password: 'secret',
      openListRecovery: OpenListRecoveryConfig(
        baseUrl: 'https://openlist.test',
        token: 'admin-token',
      ),
    );
    await tester.runAsync(
      () =>
          configStore.save(StreamPathConfig.defaults().upsertProfile(profile)),
    );
    final progressService = appState.progressService;
    appState.dispose();
    var progressRequests = 0;
    appState = AppState(
      configStore: configStore,
      playbackHistoryStore: PlaybackHistoryStore.forPath(
        '${tempDir.path}${Platform.pathSeparator}playback_history_polling.json',
      ),
      progressService: progressService,
      openListIndexService: OpenListIndexService(
        requestSender: (uri, {required method, headers, body, timeout}) async {
          if (uri.path == '/api/public/settings') {
            return const OpenListHttpResponse(
              statusCode: 200,
              data: {
                'code': 200,
                'data': {'version': 'v4.1.4'},
              },
            );
          }
          if (uri.path == '/api/admin/index/progress') {
            progressRequests++;
            return OpenListHttpResponse(
              statusCode: 200,
              data: {
                'code': 200,
                'data': {
                  'is_done': progressRequests >= 2,
                  'obj_count': progressRequests,
                },
              },
            );
          }
          return const OpenListHttpResponse(statusCode: 404);
        },
      ),
      cachePolicyConfigStore: cachePolicyStore,
      cacheIntelligenceConfigStore: intelligenceStore,
      cacheExpirationConfigStore: expirationStore,
      cacheCleaner: cacheCleaner,
      learningDataCleaner: learningDataCleaner,
    );
    final builds = <SettingsSection, int>{};
    await tester.pumpWidget(
      buildSettings(
        onSectionBuilt: (section) =>
            builds.update(section, (count) => count + 1, ifAbsent: () => 1),
      ),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (progressRequests >= 1 &&
          find
              .byKey(const Key('openlist-index-progress-status'))
              .evaluate()
              .isNotEmpty) {
        break;
      }
    }
    expect(progressRequests, 1);
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    builds.clear();

    await tester.pump(const Duration(seconds: 2));
    for (var i = 0; i < 10 && progressRequests < 2; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    expect(progressRequests, 2);
    expect(builds[SettingsSection.server] ?? 0, greaterThan(0));
    for (final section in SettingsSection.values) {
      if (section == SettingsSection.server) continue;
      expect(builds[section] ?? 0, 0, reason: '索引轮询不应重建 ${section.name} 分类');
    }
  });

  testWidgets('背景密度滑块只重建界面分类', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final builds = <SettingsSection, int>{};
    await tester.pumpWidget(
      buildSettings(
        onSectionBuilt: (section) =>
            builds.update(section, (count) => count + 1, ifAbsent: () => 1),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    tester
        .widget<SegmentedButton<InterfaceStyle>>(
          find.byKey(const Key('interface-style-selector')),
        )
        .onSelectionChanged!({InterfaceStyle.glass});
    await tester.pump();
    builds.clear();

    for (final value in const [0.61, 0.62, 0.63]) {
      tester
          .widget<Slider>(find.byKey(const Key('glass-opacity-slider')))
          .onChanged!(value);
      await tester.pump();
    }

    expect(builds[SettingsSection.appearance], 3);
    for (final section in SettingsSection.values) {
      if (section == SettingsSection.appearance) continue;
      expect(builds[section] ?? 0, 0, reason: '滑块采样不应重建 ${section.name} 分类');
    }
  });

  testWidgets('外观能力刷新只重建当前界面分类', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final builds = <SettingsSection, int>{};
    await tester.pumpWidget(
      buildSettings(
        onSectionBuilt: (section) =>
            builds.update(section, (count) => count + 1, ifAbsent: () => 1),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    builds.clear();
    final previousQueries = appearanceDriver.queryCount;
    final refreshButton = find.byKey(
      const Key('refresh-window-capabilities-button'),
    );

    await tester.ensureVisible(refreshButton);
    await tester.pump();
    await tester.tap(refreshButton);
    for (var attempt = 0; attempt < 10; attempt++) {
      await tester.pump(const Duration(milliseconds: 10));
      if (!appearanceController.checkingCapabilities) break;
    }

    expect(appearanceDriver.queryCount, previousQueries + 1);
    expect(builds[SettingsSection.appearance] ?? 0, greaterThan(0));
    for (final section in SettingsSection.values) {
      if (section == SettingsSection.appearance) continue;
      expect(builds[section] ?? 0, 0, reason: '能力刷新不应重建 ${section.name} 分类');
    }
    expect(find.byType(Form, skipOffstage: false), findsOneWidget);
  });

  testWidgets('诊断页提供检查、脱敏导出和非破坏性数据库维护入口', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-diagnostics')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('run-diagnostics-button')), findsOneWidget);
    expect(find.byKey(const Key('export-diagnostics-button')), findsOneWidget);
    expect(find.byKey(const Key('repair-databases-button')), findsOneWidget);
    expect(find.text('诊断隐私说明'), findsOneWidget);
    expect(SettingsPageMemory.selectedSection, SettingsSection.diagnostics);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置分页在表单区域接收滚轮且不会重复滚动', (tester) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();

    final page = find.byKey(
      const PageStorageKey<String>('settings-page-cache'),
    );
    final scrollbarFinder = find.byKey(
      const ValueKey<String>('settings-scrollbar-cache'),
    );
    final regionFinder = find.ancestor(
      of: scrollbarFinder,
      matching: find.byType(DirectoryWheelScrollRegion),
    );
    final region = tester.widget<DirectoryWheelScrollRegion>(regionFinder);
    final scrollView = tester.widget<SingleChildScrollView>(page);
    final scrollbar = tester.widget<Scrollbar>(scrollbarFinder);

    expect(identical(region.controller, scrollView.controller), isTrue);
    expect(identical(region.controller, scrollbar.controller), isTrue);
    expect(region.controller.offset, 0);

    final location = tester.getCenter(
      find.byKey(const Key('cache-enabled-switch')),
    );
    final pointer = TestPointer(1, ui.PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(location));
    await tester.sendEventToBinding(
      PointerScrollEvent(position: location, scrollDelta: const Offset(0, 120)),
    );
    await tester.pump();

    expect(region.controller.offset, 120);
    expect(tester.takeException(), isNull);
  });

  testWidgets('界面页保存磨砂样式与背景不透明度', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('settings-section-appearance')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();

    expect(find.text('Windows 材质'), findsOneWidget);
    expect(
      find.byKey(const Key('windows-appearance-capabilities-section')),
      findsOneWidget,
    );
    expect(find.text('Windows 10.0（内部版本 26100）'), findsOneWidget);
    expect(
      tester
          .widget<Slider>(find.byKey(const Key('glass-opacity-slider')))
          .onChanged,
      isNull,
    );

    tester
        .widget<SegmentedButton<InterfaceStyle>>(
          find.byKey(const Key('interface-style-selector')),
        )
        .onSelectionChanged!({InterfaceStyle.glass});
    await tester.pump();
    expect(
      tester
          .widget<SegmentedButton<InterfaceStyle>>(
            find.byKey(const Key('interface-style-selector')),
          )
          .selected,
      {InterfaceStyle.glass},
    );
    tester
        .widget<SegmentedButton<WindowMaterialPreference>>(
          find.byKey(const Key('window-material-selector')),
        )
        .onSelectionChanged!({WindowMaterialPreference.mica});
    await tester.pump();
    final slider = tester.widget<Slider>(
      find.byKey(const Key('glass-opacity-slider')),
    );
    slider.onChanged!(0.70);
    await tester.pump();
    final saveButton = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(() async {
      saveButton.onPressed!();
      final expectedFiles = [
        'stream_path_config.json',
        'cache_policy.json',
        'cache_intelligence.json',
        'cache_expiration.json',
      ];
      for (var i = 0; i < 200; i++) {
        final saveFinished =
            configStore.current.appearance.style == InterfaceStyle.glass &&
            expectedFiles.every(
              (name) => File(
                '${tempDir.path}${Platform.pathSeparator}$name',
              ).existsSync(),
            ) &&
            tempDir.listSync().whereType<File>().every(
              (file) => !file.path.endsWith('.tmp'),
            );
        if (saveFinished) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump(const Duration(milliseconds: 500));

    expect(
      SettingsPageMemory.selectedSection,
      SettingsSection.appearance,
      reason: '保存前所有设置页默认值都应通过校验',
    );
    expect(appearanceDriver.applied, hasLength(1), reason: '选择磨砂样式后应先应用窗口效果');
    final saved = configStore.current.appearance;
    expect(saved.style, InterfaceStyle.glass);
    expect(saved.material, WindowMaterialPreference.mica);
    expect(saved.glassOpacity, closeTo(0.70, 0.001));
    expect(appearanceController.glassActive, isTrue);
    expect(find.text('全部配置已保存'), findsOneWidget);
    expect(
      tester
          .getRect(find.byType(SnackBar))
          .overlaps(
            tester.getRect(find.byKey(const Key('save-settings-button'))),
          ),
      isFalse,
      reason: '保存提示不能覆盖顶部保存按钮',
    );
    expect(
      find.byKey(const Key('save-settings-button')).hitTestable(),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('save-settings-button')))
          .onPressed,
      isNotNull,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗口下材质选择器保持可用且不溢出', (tester) async {
    tester.view.physicalSize = const Size(520, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('settings-section-appearance')),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('settings-section-appearance')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('window-material-selector')),
    );
    await tester.pump();

    expect(find.byKey(const Key('window-material-selector')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('隐藏后缀开关关闭后保留英文逗号格式内容', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('hidden-extensions-field')),
      '.ass, .mkv',
    );
    final field = tester.widget<TextFormField>(
      find.byKey(const Key('hidden-extensions-field')),
    );
    expect(field.controller?.text, '.ass, .mkv');

    await tester.tap(find.byKey(const Key('hidden-extensions-enabled-switch')));
    await tester.pump();
    expect(field.controller?.text, '.ass, .mkv');
  });

  testWidgets('基础设置保存语言后同步持久化并更新全局状态', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();

    final languageField = find.byKey(const Key('app-language-field'));
    expect(languageField, findsOneWidget);
    await tester.ensureVisible(languageField);
    final dropdown = tester.widget<SPDropdownButtonFormField<AppLanguage>>(
      languageField,
    );
    dropdown.onChanged!(AppLanguage.english);
    await tester.pump();

    final saveButton = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(() async {
      saveButton.onPressed!();
      for (var i = 0; i < 200; i++) {
        if (configStore.current.language == AppLanguage.english) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump(const Duration(milliseconds: 300));

    expect(configStore.current.language, AppLanguage.english);
    expect(appState.language, AppLanguage.english);
    final persisted = await tester.runAsync(
      () async =>
          jsonDecode(
                await File(
                  '${tempDir.path}${Platform.pathSeparator}stream_path_config.json',
                ).readAsString(),
              )
              as Map<String, dynamic>,
    );
    expect(persisted!['language'], 'en');
    expect(tester.takeException(), isNull);
  });

  testWidgets('MCP 权限草稿冲突时采用最新值，用户重新选择后可保存', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('mcp-autonomy-level-field'));
    await tester.ensureVisible(field);
    SPDropdownButtonFormField<McpAutonomyLevel> dropdown() =>
        tester.widget(field);
    expect(dropdown().initialValue, McpAutonomyLevel.balanced);
    dropdown().onChanged!(McpAutonomyLevel.high);
    await tester.pump();
    await tester.runAsync(() async {
      final current = configStore.current;
      await configStore.save(
        current.copyWithGlobalSettings(
          player: current.toPlayerConfig(),
          appearance: current.appearance,
          mediaLibrary: current.mediaLibrary,
          mcpAutonomyLevel: McpAutonomyLevel.confirmAllWrites,
        ),
      );
    });
    FilledButton save() =>
        tester.widget(find.byKey(const Key('save-settings-button')));
    save().onPressed!();
    await tester.pump();
    expect(dropdown().initialValue, McpAutonomyLevel.confirmAllWrites);
    expect(
      configStore.current.mcpAutonomyLevel,
      McpAutonomyLevel.confirmAllWrites,
    );
    dropdown().onChanged!(McpAutonomyLevel.high);
    await tester.pump();
    await tester.runAsync(() async {
      save().onPressed!();
      for (
        var i = 0;
        i < 200 &&
            configStore.current.mcpAutonomyLevel != McpAutonomyLevel.high;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump(const Duration(milliseconds: 300));
    expect(configStore.current.mcpAutonomyLevel, McpAutonomyLevel.high);
  }, skip: !Platform.isWindows);

  testWidgets('内嵌播放器默认关闭，设置入口可开启、保存并重新关闭', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final toggle = find.byKey(const Key('embedded-mpv-enabled'));
    expect(tester.widget<SwitchListTile>(toggle).value, false);
    for (final enabled in [true, false]) {
      tester.widget<SwitchListTile>(toggle).onChanged!(enabled);
      await tester.pump();
      final save = tester.widget<FilledButton>(
        find.byKey(const Key('save-settings-button')),
      );
      await tester.runAsync(() async {
        await (save.onPressed! as Future<void> Function())();
      });
      await tester.pumpAndSettle();
      expect(
        configStore.current.videoWindowMode,
        enabled ? VideoWindowMode.embedded : VideoWindowMode.external,
      );
      expect(tester.widget<SwitchListTile>(toggle).value, enabled);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('内嵌菜单五个快捷键可配置、校验并持久化', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-playback')));
    await tester.pumpAndSettle();
    final keys = ['Ctrl+Alt+u', 'w', 's', 'd', 'q'];
    for (var i = 0; i < keys.length; i++) {
      final field = find.byKey(Key('mpv-menu-shortcut-$i'));
      await tester.ensureVisible(field);
      await tester.enterText(field, keys[i]);
    }
    await tester.enterText(
      find.byKey(const Key('mpv-menu-shortcut-4')),
      'Ctrl++x',
    );
    var save = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(
      () async => await (save.onPressed! as Future<void> Function())(),
    );
    await tester.pump();
    expect(find.text('请输入有效的 MPV 快捷键'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('mpv-menu-shortcut-4')), 'd');
    save = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(
      () async => await (save.onPressed! as Future<void> Function())(),
    );
    await tester.pump();
    expect(find.text('菜单快捷键不能重复'), findsWidgets);
    expect(configStore.current.mpvMenuShortcuts, isNull);
    await tester.enterText(find.byKey(const Key('mpv-menu-shortcut-4')), 'q');
    save = tester.widget<FilledButton>(
      find.byKey(const Key('save-settings-button')),
    );
    await tester.runAsync(
      () async => await (save.onPressed! as Future<void> Function())(),
    );
    await tester.pumpAndSettle();
    expect(configStore.current.mpvMenuShortcuts!.values, keys);
    final persisted = await tester.runAsync(
      () async =>
          jsonDecode(
                await File(
                  '${tempDir.path}${Platform.pathSeparator}stream_path_config.json',
                ).readAsString(),
              )
              as Map<String, dynamic>,
    );
    expect(persisted!['mpvMenuShortcuts'], {
      'open': keys[0],
      'up': keys[1],
      'down': keys[2],
      'confirm': keys[3],
      'close': keys[4],
    });
    final restored = SettingsConfigDraft()
      ..loadFrom(
        fullConfig: StreamPathConfig.fromJson(persisted),
        appearance: const AppearanceConfig(),
        cacheConfig: const CachePolicyConfig(),
        intelligenceConfig: const CacheIntelligenceConfig(),
        expirationConfig: const CacheExpirationConfig(),
      );
    expect(
      restored.menuShortcutControllers.map((item) => item.text).toList(),
      keys,
    );
    restored.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('全部设置重置需要确认且不会清理缓存', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const customAppearance = AppearanceConfig(
      trayModeEnabled: true,
      style: InterfaceStyle.glass,
      material: WindowMaterialPreference.mica,
      glassOpacity: 0.70,
      fontWeightOffset: 2,
      directoryMemoryMode: DirectoryMemoryMode.persistent,
    );
    await tester.runAsync(() async {
      await appearanceController.apply(
        const AppearanceConfig(fontWeightOffset: 2),
      );
      await configStore.save(
        const StreamPathConfig(
          serverUrl: 'https://example.com/dav',
          username: 'user',
          password: 'secret',
          playerExecutable: 'custom-player.exe',
          hiddenExtensionsEnabled: false,
          appearance: customAppearance,
        ),
      );
      await appState.applyDirectoryMemoryMode();
      await appState.navigationLocations.remember(
        sourceId: 'fixture',
        kind: 'local',
        path: 'before-reset',
      );
    });

    await tester.pumpWidget(buildSettings());
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('settings-section-general')), findsOneWidget);

    await tester.runAsync(() async {
      expect(
        await cachePolicyStore.save(
          const CachePolicyConfig(
            enabled: false,
            mode: CachePolicyMode.performance,
            memoryBudgetRatio: 0.40,
          ),
        ),
        isTrue,
      );
      expect(
        await intelligenceStore.save(
          const CacheIntelligenceConfig(enabled: false, minSamples: 12),
        ),
        isTrue,
      );
      expect(
        await expirationStore.save(
          const CacheExpirationConfig(
            directoryFreshnessMinutes: 77,
            playbackRetentionDays: 99,
          ),
        ),
        isTrue,
      );
    });
    await tester.tap(find.byKey(const Key('settings-section-general')));
    await tester.pumpAndSettle();

    final resetButton = find.byKey(const Key('reset-settings-button'));
    await tester.ensureVisible(resetButton);
    await tester.tap(resetButton);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('重置全部设置？'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('cancel-reset-settings-button')),
        matching: find.byType(Icon),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('confirm-reset-settings-button')),
        matching: find.byType(Icon),
      ),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('cancel-reset-settings-button')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(configStore.current.serverUrl, 'https://example.com/dav');
    expect(configStore.current.appearance.trayModeEnabled, isTrue);
    expect(appState.navigationLocations.mode, DirectoryMemoryMode.persistent);
    expect(appState.navigationLocations.file.existsSync(), isTrue);
    expect(cachePolicyStore.current.enabled, isFalse);
    expect(cacheCleaner.clearCalls, 0);
    expect(learningDataCleaner.clearCalls, 0);

    await tester.tap(resetButton);
    await tester.pump(const Duration(milliseconds: 500));
    final confirmButton = tester.widget<FilledButton>(
      find.byKey(const Key('confirm-reset-settings-button')),
    );
    await tester.runAsync(() async {
      confirmButton.onPressed!();
      for (var i = 0; i < 200; i++) {
        final resetFinished =
            configStore.current.serverUrl.isEmpty &&
            cachePolicyStore.current.enabled &&
            intelligenceStore.current.enabled &&
            expirationStore.current.directoryFreshnessMinutes ==
                CacheExpirationConfig.defaultDirectoryFreshnessMinutes;
        if (resetFinished) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump(const Duration(milliseconds: 500));

    expect(configStore.current.toJson(), StreamPathConfig.defaults().toJson());
    expect(configStore.current.appearance.trayModeEnabled, isFalse);
    expect(appState.navigationLocations.mode, DirectoryMemoryMode.temporary);
    expect(appState.navigationLocations.file.existsSync(), isFalse);
    await tester.runAsync(
      () => appState.navigationLocations.remember(
        sourceId: 'fixture',
        kind: 'local',
        path: 'after-reset',
      ),
    );
    expect(appState.navigationLocations.pathFor('fixture'), 'after-reset');
    expect(appState.navigationLocations.file.existsSync(), isFalse);
    expect(
      cachePolicyStore.current.toJson(),
      CachePolicyConfig.defaults().toJson(),
    );
    expect(
      intelligenceStore.current.toJson(),
      CacheIntelligenceConfig.defaults().toJson(),
    );
    expect(
      expirationStore.current.toJson(),
      CacheExpirationConfig.defaults().toJson(),
    );
    expect(
      appearanceController.config.toJson(),
      AppearanceConfig.defaults().toJson(),
    );
    expect(cacheCleaner.clearCalls, 0);
    expect(learningDataCleaner.clearCalls, 0);
    expect(find.text('全部设置已恢复默认值'), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-section-server')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    final serverField = tester.widget<TextFormField>(
      find.byKey(const Key('openlist-recovery-base-url')),
    );
    expect(serverField.controller?.text, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类清理按钮分别提交对应范围', (tester) async {
    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();
    for (final scope in CacheCleanupScope.values.where(
      (s) => s != CacheCleanupScope.all,
    )) {
      final button = find.byKey(Key('clear-${scope.name}-cache-button'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-clear-cache-button')));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (tester.widget<OutlinedButton>(button).onPressed != null) break;
      }
      expect(cacheCleaner.scopes.last, scope);
    }
    expect(cacheCleaner.scopes, CacheCleanupScope.values.skip(1));
    expect(learningDataCleaner.clearCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('缓存清理必须确认，取消不执行、确认后执行', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();

    await tester.runAsync(
      () => appState.filmPlaybackHistoryStore.upsert(
        PlaybackHistory(
          sessionId: 'film-cache-test',
          sourceId: 'local:test',
          kind: PlaybackHistoryKind.video,
          dirCrumbs: const [],
          fileName: 'Movie.mkv',
          videoIndex: 0,
          updatedAt: DateTime.now(),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();

    final clearButton = find.byKey(const Key('clear-cache-button'));
    await tester.ensureVisible(clearButton);
    await tester.tap(clearButton);
    await tester.pumpAndSettle();
    expect(find.text('清理缓存？'), findsOneWidget);

    await tester.tap(find.byKey(const Key('cancel-clear-cache-button')));
    await tester.pumpAndSettle();
    expect(cacheCleaner.clearCalls, 0);
    expect(
      await tester.runAsync(appState.filmPlaybackHistoryStore.loadAll),
      hasLength(1),
    );

    await tester.tap(clearButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-clear-cache-button')));
    await tester.pump();
    for (var i = 0; i < 50 && find.text('缓存已清理').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(milliseconds: 500));

    expect(cacheCleaner.clearCalls, 1);
    expect(cacheCleaner.scopes, [CacheCleanupScope.all]);
    expect(learningDataCleaner.clearCalls, 0);
    expect(find.text('缓存已清理'), findsOneWidget);
    expect(
      await tester.runAsync(appState.filmPlaybackHistoryStore.loadAll),
      isEmpty,
    );

    final learningButton = find.byKey(const Key('clear-learning-data-button'));
    await tester.ensureVisible(learningButton);
    await tester.tap(learningButton);
    await tester.pumpAndSettle();
    expect(find.text('清理学习数据？'), findsOneWidget);

    await tester.tap(
      find.byKey(const Key('cancel-clear-learning-data-button')),
    );
    await tester.pumpAndSettle();
    expect(learningDataCleaner.clearCalls, 0);

    await tester.tap(learningButton);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('confirm-clear-learning-data-button')),
    );
    await tester.pump();
    for (var i = 0; i < 50 && find.text('学习数据已清理').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(milliseconds: 500));

    expect(cacheCleaner.clearCalls, 1);
    expect(learningDataCleaner.clearCalls, 1);
    expect(find.text('学习数据已清理'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('缓存过期时间在缓存页显示且可编辑', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildSettings());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-section-cache')));
    await tester.pumpAndSettle();

    final playbackField = find.byKey(
      const Key('playback-retention-days-field'),
    );
    await tester.ensureVisible(playbackField);
    expect(playbackField, findsOneWidget);
    expect(
      find.byKey(const Key('directory-freshness-minutes-field')),
      findsOneWidget,
    );
    expect(find.text('缓存学习数据不自动过期，只能通过下方独立按钮主动清理。'), findsNothing);
    expect(find.byKey(const Key('clear-learning-data-button')), findsOneWidget);

    await tester.enterText(playbackField, '45');
    expect(tester.widget<TextFormField>(playbackField).controller?.text, '45');
    expect(tester.takeException(), isNull);
  });
}

class _NoFilmCredentials extends TmdbCredentialStore {
  @override
  Future<String?> read() async => null;
}

class _SettingsFilmApp extends AppState {
  _SettingsFilmApp(
    this.catalog, {
    required super.configStore,
    required super.playbackHistoryStore,
    required super.progressService,
    super.cachePolicyConfigStore,
    super.cacheIntelligenceConfigStore,
    super.cacheExpirationConfigStore,
    super.cacheCleaner,
    super.learningDataCleaner,
  });

  final FilmCatalogController catalog;

  @override
  Future<FilmCatalogStore> getFilmCatalogStore() async =>
      (await getFilmCatalog()).store;
  @override
  Future<FilmCatalogController> getFilmCatalog() async => catalog;
}

class _RecordingCacheCleaner implements CacheCleaner {
  final scopes = <CacheCleanupScope>[];
  int clearCalls = 0;

  @override
  Future<CacheCleanupResult> clear({
    CacheCleanupScope scope = CacheCleanupScope.all,
  }) async {
    scopes.add(scope);
    clearCalls++;
    return const CacheCleanupResult(
      cacheDirectory: 'test-cache',
      deletedEntries: 0,
      clearedStores: 0,
    );
  }
}

class _RecordingWindowAppearanceDriver implements WindowAppearanceDriver {
  final List<AppearanceConfig> applied = [];
  int queryCount = 0;

  static const capabilities = WindowAppearanceCapabilities(
    isDetected: true,
    platformSupported: true,
    versionMajor: 10,
    versionMinor: 0,
    buildNumber: 26100,
    compositionEnabled: true,
    transparencyEnabled: true,
    highContrast: false,
    remoteSession: false,
    supportsLegacyAcrylic: true,
    supportsMica: true,
    supportsSystemBackdrop: true,
    systemBackdropType: WindowBackdropType.systemAcrylic,
  );

  @override
  Future<WindowAppearanceCapabilities> queryCapabilities() async {
    queryCount++;
    return capabilities;
  }

  @override
  Future<WindowAppearanceResult> apply(
    AppearanceConfig config,
    Brightness brightness,
  ) async {
    applied.add(config);
    return config.isGlass
        ? WindowAppearanceResult(
            requestedStyle: InterfaceStyle.glass,
            requestedMaterial: config.material,
            actualBackdrop: config.material == WindowMaterialPreference.acrylic
                ? WindowBackdropType.systemAcrylic
                : WindowBackdropType.mica,
            capabilities: capabilities,
          )
        : WindowAppearanceResult.classic(capabilities);
  }
}
