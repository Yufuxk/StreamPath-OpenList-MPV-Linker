import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/core/utils/app_paths.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/local_root_config.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/pages/film_detail_page.dart';
import 'package:streampath/presentation/pages/film_relation_graph_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_graph_cover.dart';
import '../tools/film_graph_render_probe.dart';
import 'helpers/shell_test_app_state.dart';

final boundaryKey = GlobalKey();
final navigation = GlobalKey<NavigatorState>();

class GraphProbeApp extends ShellTestAppState {
  GraphProbeApp({
    required super.configStore,
    required super.playbackHistoryStore,
    required super.progressService,
    required this.catalog,
  });
  final FilmCatalogController catalog;

  @override
  Future<FilmCatalogController> getFilmCatalog() async => catalog;

  @override
  Future<FilmCatalogStore> getFilmCatalogStore() async => catalog.store;
}

List<Element> find(bool Function(Widget) match, [Element? subtree]) {
  final matches = <Element>[];
  void visit(Element current) {
    if (match(current.widget)) matches.add(current);
    current.visitChildElements(visit);
  }

  final root = subtree ?? WidgetsBinding.instance.rootElement;
  if (root != null) visit(root);
  return matches;
}

Future<void> delay([int ms = 16]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Future<void> playTrajectory(
  Duration span,
  void Function(Duration) sample,
) async {
  final done = Completer<void>();
  final ticker = Ticker((elapsed) {
    if (elapsed < span) {
      sample(elapsed);
    } else {
      done.complete();
    }
  })..start();
  await done.future;
  ticker.dispose();
}

Future<void> until(bool Function() done) async {
  for (var i = 0; i < 300; i++) {
    if (done()) return;
    await delay(20);
  }
  throw StateError('Graph probe timed out');
}

void send(PointerEvent event) =>
    GestureBinding.instance.handlePointerEvent(event);

Duration stamp() => Duration(microseconds: Timeline.now);

Future<void> drag(
  Offset start,
  List<Offset> points,
  int pointer, {
  int buttons = kPrimaryMouseButton,
}) async {
  send(
    PointerDownEvent(
      kind: ui.PointerDeviceKind.mouse,
      buttons: buttons,
      position: start,
      pointer: pointer,
      device: 1,
      timeStamp: stamp(),
    ),
  );
  var previous = start;
  for (final point in points) {
    await delay();
    send(
      PointerMoveEvent(
        kind: ui.PointerDeviceKind.mouse,
        buttons: buttons,
        position: point,
        delta: point - previous,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
    previous = point;
  }
  send(
    PointerUpEvent(
      kind: ui.PointerDeviceKind.mouse,
      position: previous,
      pointer: pointer,
      device: 1,
      timeStamp: stamp(),
    ),
  );
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = p.dirname(Platform.resolvedExecutable);
  if (!p.basename(root).startsWith('graph-profile-lab-') ||
      !p.equals(root, AppPaths.projectRoot())) {
    throw StateError('Use an isolated graph-profile-lab bundle');
  }
  if (args.first == 'render') {
    try {
      await runRenderProbe(root, args.skip(1).toList());
      exit(0);
    } catch (error, stack) {
      await File(
        p.join(root, 'failure-render.log'),
      ).writeAsString('$error\n$stack');
      exit(1);
    }
  }
  if (args.first == 'phase') {
    final phaseCount = int.parse(args[1]);
    final phaseRun = args[2];
    try {
      await measure(root, phaseCount, phaseRun, 4, 0, sweep: true);
      exit(0);
    } catch (error, stack) {
      await File(
        p.join(root, 'failure-$phaseCount-$phaseRun.log'),
      ).writeAsString('$error\n$stack');
      exit(1);
    }
  }
  if (args.first == 'wall') {
    final count = int.parse(args[1]);
    final run = args[2];
    final seconds = args.length > 3 ? int.parse(args[3]) : 20;
    if (count < 12 || count > 2000 || seconds < 1 || seconds > 30) {
      throw ArgumentError('Expected wall count 12–2000, seconds 1–30');
    }
    try {
      await measure(root, count, run, seconds, 0, wall: true);
      exit(0);
    } catch (error, stack) {
      await File(
        p.join(root, 'failure-$count-$run.log'),
      ).writeAsString('$error\n$stack');
      exit(1);
    }
  }
  final count = int.parse(args.first);
  final run = args.elementAt(1);
  final seconds = args.length > 2 ? int.parse(args[2]) : 4;
  final cycles = args.length > 3 ? int.parse(args[3]) : 0;
  if (count < 12 ||
      count > 2000 ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(run) ||
      seconds < 1 ||
      seconds > 30 ||
      cycles < 0 ||
      cycles > 30) {
    throw ArgumentError(
      'Expected count 12–2000, run label, seconds 1–30, cycles 0–30',
    );
  }
  try {
    await measure(root, count, run, seconds, cycles);
    exit(0);
  } catch (error, stack) {
    await File(
      p.join(root, 'failure-$count-$run.log'),
    ).writeAsString('$error\n$stack');
    exit(1);
  }
}

Future<void> measure(
  String root,
  int count,
  String run,
  int seconds,
  int cycles, {
  bool sweep = false,
  bool wall = false,
}) async {
  final fixture = await Directory(root).createTemp('fixture-$count-$run-');
  final dbPath = p.join(fixture.path, 'catalog.db');
  sqfliteFfiInit();
  final store = await FilmCatalogStore.open(dbPath);
  await store.waitForExtraBackfill();
  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await db.transaction((txn) async {
    await txn.execute(
      "INSERT INTO catalog_roots(id,source_id,source_kind,root_path,root_path_key,media_type,display_name,created_at) VALUES(1,'local:graph','local','fixtures','fixtures','movie','Fixture',0)",
    );
    await txn.execute(
      '''
      WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<?)
      INSERT INTO works(id,media_type,tmdb_id,identity_key,title,original_title,overview,
        poster_path,metadata_json,metadata_language,metadata_fetched_at)
      SELECT n,CASE WHEN n%4=0 THEN 'tv' ELSE 'movie' END,n,'tmdb:'||(CASE WHEN n%4=0 THEN 'tv:' ELSE 'movie:' END)||n,'Fixture title '||n,'Original title '||n,
        'Synthetic graph record.','/graph'||n||'.png',
        '{"presentation_version":5,"certification_version":1}','en',0 FROM seq
    ''',
      [count],
    );
    await txn.execute('''
      INSERT INTO resources(root_id,relative_path,path_key,parent_path,name,media_kind,
        last_seen_generation,work_id,binding_origin,created_at)
      SELECT 1,id||'.mkv',id||'.mkv','','Fixture '||id,'video',1,id,'manual',0 FROM works
    ''');
    if (!wall) {
      await txn.execute(
        "INSERT INTO film_series VALUES('custom:graph','Fixture series')",
      );
      await txn.execute(
        "INSERT INTO film_series_members SELECT 'custom:graph',identity_key,0 FROM works WHERE id%3<>0",
      );
    }
    await txn.execute(
      '''
      WITH pairs(a,b) AS (
        SELECT a.identity_key,b.identity_key FROM works a JOIN works b ON b.id=a.id+1 WHERE a.id%3=1 AND a.id<?
      )
      INSERT INTO film_relation_edges(first_identity,second_identity,type)
      SELECT min(a,b),max(a,b),CASE WHEN a<b THEN 'sideStory' ELSE 'mainStory' END FROM pairs
    ''',
      [count],
    );
  });
  await db.close();
  final cacheDir = await Directory(p.join(fixture.path, 'images')).create();
  final tmdb = TmdbMetadataService();
  final images = FilmCatalogImageCache(cacheDir, tmdb);
  final recorder = ui.PictureRecorder();
  final art = Canvas(recorder);
  for (final (index, color) in Colors.primaries.indexed) {
    art.drawRect(
      Rect.fromLTWH(0, index * 30, 342, 30),
      Paint()..color = color.shade700,
    );
  }
  final picture = recorder.endRecording();
  final frame = await picture.toImage(342, 513);
  final png = (await frame.toByteData(
    format: ui.ImageByteFormat.png,
  ))!.buffer.asUint8List();
  for (var index = 1; index <= count; index++) {
    for (final target in ['w342', 'w500']) {
      await File(
        p.join(
          cacheDir.path,
          '${FilmCatalogImageCache.cacheKey('/graph$index.png', target)}.img',
        ),
      ).writeAsBytes(png);
    }
  }
  frame.dispose();
  picture.dispose();
  final catalog = FilmCatalogController(
    store: store,
    tmdb: tmdb,
    images: images,
    sourceFor: (_) => throw const FilmCatalogException('sourceUnavailable'),
  );
  final progress = await PlaybackProgressService.open(
    p.join(fixture.path, 'progress.db'),
  );
  final config = StreamPathConfigStore.forPath(
    p.join(fixture.path, 'config.json'),
  );
  await config.save(
    StreamPathConfig(
      localRoots: [
        LocalRootConfig(
          rootId: 'graph',
          displayName: 'Fixture',
          path: fixture.path,
        ),
      ],
    ),
  );
  final app = GraphProbeApp(
    configStore: config,
    progressService: progress,
    playbackHistoryStore: PlaybackHistoryStore.forPath(
      p.join(fixture.path, 'history.json'),
    ),
    catalog: catalog,
  );
  final anchor = (await store.work(1))!;
  final frames = <Map<String, int>>[];
  final phases = <Map<String, Object>>[];
  final marks = <String, int>{};
  var overflow = false;
  void record(List<ui.FrameTiming> batch) {
    for (final f in batch) {
      if (frames.length == 64000) {
        overflow = true;
        break;
      }
      frames.add({
        'start': f.timestampInMicroseconds(ui.FramePhase.vsyncStart),
        'build': f.buildDuration.inMicroseconds,
        'raster': f.rasterDuration.inMicroseconds,
        'total': f.totalSpan.inMicroseconds,
      });
    }
  }

  WidgetsBinding.instance.addTimingsCallback(record);
  Future<void> phase(String name, Future<void> Function() action) async {
    final begin = Timeline.now;
    await action();
    phases.add({
      'name': name,
      'begin': begin,
      'end': Timeline.now,
      'liveImages': PaintingBinding.instance.imageCache.liveImageCount,
      'cacheBytes': PaintingBinding.instance.imageCache.currentSizeBytes,
      'rss': ProcessInfo.currentRss,
      'mountedCards': find((w) => w is FilmGraphCover).length,
    });
    await delay(300);
  }

  RenderBox poster(String id) {
    final element = find((w) => w is Positioned && w.key == ValueKey(id)).first;
    return find((w) => w is FilmGraphCover, element).first.findRenderObject()!
        as RenderBox;
  }

  Offset center(RenderBox box) =>
      box.localToGlobal(box.size.center(Offset.zero));
  Future<void> screenshot(String name) async {
    if (!run.endsWith('visual')) return;
    final boundary =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final picture = await boundary.toImage(pixelRatio: 1);
    final bytes = await picture.toByteData(format: ui.ImageByteFormat.png);
    picture.dispose();
    await File(
      p.join(root, '$count-$run-$name.png'),
    ).writeAsBytes(bytes!.buffer.asUint8List());
  }

  final open = ValueNotifier(true);
  Widget graph() => FilmRelationGraphPage(
    catalog: catalog,
    anchor: wall ? null : anchor,
    initialSeries: wall ? null : (id: 'custom:graph', name: 'Fixture series'),
    onOpenItem: (_) async {},
  );
  bool hasAnchor() => find(
    (w) => w is Positioned && w.key == const ValueKey('tmdb:movie:1'),
  ).isNotEmpty;
  await phase('cold', () async {
    runApp(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          navigatorKey: navigation,
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(padding: const EdgeInsets.only(top: 32)),
            child: RepaintBoundary(key: boundaryKey, child: child),
          ),
          home: cycles == 0
              ? graph()
              : ValueListenableBuilder(
                  valueListenable: open,
                  builder: (_, shown, _) =>
                      shown ? graph() : const SizedBox.expand(),
                ),
        ),
      ),
    );
    await until(hasAnchor);
  });

  await screenshot('initial');
  if (wall) {
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final dpr = view.devicePixelRatio;
    final logical = view.physicalSize / dpr;
    final origin = logical.center(Offset.zero);

    Future<void> panOnce(Offset delta, int pointer) =>
        drag(origin, [origin + delta], pointer, buttons: kMiddleMouseButton);

    Future<void> traverse() async {
      var pointer = 200;
      Future<void> repeat(Offset delta, int times) async {
        for (var i = 0; i < times; i++) {
          await panOnce(delta, pointer++);
          await delay(140);
        }
      }

      await repeat(const Offset(-900, 0), 4);
      await repeat(const Offset(0, -650), 3);
      await repeat(const Offset(900, 0), 8);
      await repeat(const Offset(0, 650), 6);
      await repeat(const Offset(-900, 0), 8);
      await repeat(const Offset(0, -650), 3);
      await repeat(const Offset(900, 0), 4);
      await repeat(const Offset(0, 650), 3);
    }

    Future<void> slowPan(int pointer) async {
      send(
        PointerDownEvent(
          kind: ui.PointerDeviceKind.mouse,
          buttons: kMiddleMouseButton,
          position: origin,
          pointer: pointer,
          device: 1,
          timeStamp: stamp(),
        ),
      );
      var prior = origin;
      await playTrajectory(Duration(seconds: seconds), (elapsed) {
        final time = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
        final distance = time < seconds / 2 ? time : seconds - time;
        final point = origin + Offset(6 + distance * 15 / dpr, time * 6 / dpr);
        send(
          PointerMoveEvent(
            kind: ui.PointerDeviceKind.mouse,
            buttons: kMiddleMouseButton,
            position: point,
            delta: point - prior,
            pointer: pointer,
            device: 1,
            timeStamp: stamp(),
          ),
        );
        prior = point;
      });
      send(
        PointerUpEvent(
          kind: ui.PointerDeviceKind.mouse,
          position: prior,
          pointer: pointer,
          device: 1,
          timeStamp: stamp(),
        ),
      );
    }

    await delay(400);
    await phase('warm-traverse', traverse);
    await screenshot('wall-fixed');
    await phase('steady-fixed', () => slowPan(300));
    await phase('fling-fixed', () async {
      for (var i = 0; i < 3; i++) {
        await drag(
          origin,
          [origin + Offset(i.isEven ? -520 : 520, 0)],
          800 + i,
          buttons: kPrimaryMouseButton,
        );
        await delay(1100);
      }
    });
    await phase('boundary-fixed', () async {
      for (var i = 0; i < 10; i++) {
        await panOnce(const Offset(420, 0), 400 + i);
        await delay(100);
        await panOnce(const Offset(-420, 0), 500 + i);
        await delay(100);
      }
    });
    await phase('wheel-pan', () async {
      var next = 0;
      await playTrajectory(const Duration(seconds: 6), (elapsed) {
        while (next * 32 <= elapsed.inMilliseconds) {
          send(
            PointerScrollEvent(
              kind: ui.PointerDeviceKind.mouse,
              device: 1,
              position: origin,
              scrollDelta: Offset(0, next % 30 < 15 ? 30 : -30),
              timeStamp: stamp(),
            ),
          );
          next++;
        }
      });
    });
    await delay(1200);
    WidgetsBinding.instance.removeTimingsCallback(record);
    await File(p.join(root, '$count-$run.json')).writeAsString(
      jsonEncode({
        'count': count,
        'run': run,
        'mode': 'wall',
        'size': [view.physicalSize.width, view.physicalSize.height],
        'dpr': view.devicePixelRatio,
        'seconds': seconds,
        'phases': phases,
        'frames': frames,
        'overflow': overflow,
        'marks': marks,
        'lifecycle': const <Object>[],
        'lifecycleMicros': 0,
      }),
    );
    runApp(const SizedBox.shrink());
    await SchedulerBinding.instance.endOfFrame;
    open.dispose();
    images.close();
    await store.close();
    await progress.close();
    return;
  }
  if (sweep) {
    await sweepPhases(root, count, run);
    runApp(const SizedBox.shrink());
    await SchedulerBinding.instance.endOfFrame;
    open.dispose();
    images.close();
    await store.close();
    await progress.close();
    return;
  }
  final start = center(poster('tmdb:movie:1'));
  await delay(700);
  await phase(
    'drag',
    () => drag(start, [
      for (var i = 0; i < 18; i++) start + Offset(i * 7, i * 4),
      for (var i = 16; i > 1; i--) start + Offset(i * 3, i * 9),
    ], 4),
  );
  await screenshot('dragged');
  final span = Duration(seconds: seconds);
  await phase('slow-pan', () async {
    final origin = center(poster('tmdb:movie:1'));
    final dpr =
        WidgetsBinding.instance.platformDispatcher.views.first.devicePixelRatio;
    const pointer = 7;
    const buttons = kMiddleMouseButton;
    const kind = ui.PointerDeviceKind.mouse;
    send(
      PointerDownEvent(
        kind: kind,
        buttons: buttons,
        position: origin,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
    var prior = origin;
    await playTrajectory(span, (elapsed) {
      final time = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
      final distance = time < seconds / 2 ? time : seconds - time;
      // 60 Hz 时约为每帧 .25 和 .1 物理像素。轨迹不依赖系统定时器粒度。
      final point = origin + Offset(6 + distance * 15 / dpr, time * 6 / dpr);
      send(
        PointerMoveEvent(
          kind: kind,
          buttons: buttons,
          position: point,
          delta: point - prior,
          pointer: pointer,
          device: 1,
          timeStamp: stamp(),
        ),
      );
      prior = point;
    });
    send(
      PointerUpEvent(
        kind: kind,
        position: prior,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
  });
  await phase('zoom', () async {
    var next = 0;
    await playTrajectory(span, (elapsed) {
      while (next * 32 <= elapsed.inMilliseconds) {
        send(
          PointerScrollEvent(
            kind: ui.PointerDeviceKind.mouse,
            device: 1,
            position: start,
            scrollDelta: Offset(0, next % 30 < 15 ? 30 : -30),
            timeStamp: stamp(),
          ),
        );
        next++;
      }
    });
  });
  await phase('camera', () async {
    final origin = center(poster('tmdb:movie:1'));
    await drag(
      origin,
      [for (var i = 1; i <= 18; i++) origin + Offset(0, i * 34)],
      8,
      buttons: kMiddleMouseButton,
    );
    await delay(400);
    await drag(
      origin + const Offset(0, 70),
      [for (var i = 1; i <= 18; i++) origin + Offset(0, 70 - i * 30)],
      9,
      buttons: kMiddleMouseButton,
    );
    await delay(400);
  });
  void viewCommand(String label) {
    final tooltip = find((w) => w is Tooltip && w.message == label).last;
    final button =
        find((w) => w is IconButton, tooltip).single.widget as IconButton;
    button.onPressed!();
  }

  await screenshot('wall');
  viewCommand('定位所选作品');
  await delay(120);
  final selected = center(poster('tmdb:movie:1'));
  await phase('detail', () async {
    for (var i = 0; i < 2; i++) {
      await drag(selected, const [], 11 + i);
      await delay(45);
    }
    await until(() => find((w) => w is FilmDetailPage).isNotEmpty);
    await delay(350);
  });
  await screenshot('detail');
  await phase('return', () async {
    unawaited(navigation.currentState!.maybePop());
    bool has(String key) => find((w) => w.key == Key(key)).isNotEmpty;
    await until(() => has('film-graph-landing'));
    marks['landing'] = Timeline.now;
    await until(() => has('film-graph-landing-black'));
    marks['black'] = Timeline.now;
    await until(() => find((w) => w is FilmDetailPage).isEmpty);
    marks['graph'] = Timeline.now;
    await until(() => has('film-graph-landing-motion'));
    marks['motion'] = Timeline.now;
    await until(() => !has('film-graph-landing'));
    marks['end'] = Timeline.now;
  });
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final logicalSize = view.physicalSize / view.devicePixelRatio;
  await phase('hover', () async {
    await playTrajectory(const Duration(seconds: 2), (elapsed) {
      final time = elapsed.inMicroseconds / Duration.microsecondsPerSecond;
      final travel = time < 1 ? time : 2 - time;
      send(
        PointerHoverEvent(
          kind: ui.PointerDeviceKind.mouse,
          device: 1,
          position: Offset(
            (0.1 + travel * .8) * logicalSize.width,
            logicalSize.height * .5,
          ),
          timeStamp: stamp(),
        ),
      );
    });
  });
  // Profile 的计时回调按批到达，等待最后一批后统一写出。
  await delay(1200);
  WidgetsBinding.instance.removeTimingsCallback(record);
  final lifecycle = <Map<String, int>>[];
  final lifecycleStart = Timeline.now;
  for (var cycle = 0; cycle < cycles; cycle++) {
    open.value = false;
    await until(() => !hasAnchor());
    await delay(250);
    final cache = PaintingBinding.instance.imageCache;
    lifecycle.add({
      'cycle': cycle,
      'elapsedMicros': Timeline.now - lifecycleStart,
      'closedRss': ProcessInfo.currentRss,
      'closedImageBytes': cache.currentSizeBytes,
      'closedLiveImages': cache.liveImageCount,
    });
    open.value = true;
    await until(hasAnchor);
    await delay(400);
    final point = center(poster('tmdb:movie:1'));
    await drag(
      point,
      [
        for (var step = 1; step <= 16; step++)
          point + Offset(step * 5, step * 6),
      ],
      100 + cycle,
      buttons: kMiddleMouseButton,
    );
    var next = 0;
    await playTrajectory(span, (elapsed) {
      while (next * 120 <= elapsed.inMilliseconds) {
        send(
          PointerScrollEvent(
            kind: ui.PointerDeviceKind.mouse,
            device: 1,
            position: point,
            scrollDelta: Offset(0, next % 8 < 4 ? 30 : -30),
            timeStamp: stamp(),
          ),
        );
        next++;
      }
    });
    lifecycle.last['openRss'] = ProcessInfo.currentRss;
  }
  await File(p.join(root, '$count-$run.json')).writeAsString(
    jsonEncode({
      'count': count,
      'run': run,
      'size': [view.physicalSize.width, view.physicalSize.height],
      'dpr': view.devicePixelRatio,
      'seconds': seconds,
      'phases': phases,
      'frames': frames,
      'overflow': overflow,
      'marks': marks,
      'lifecycle': lifecycle,
      'lifecycleMicros': cycles == 0 ? 0 : Timeline.now - lifecycleStart,
    }),
  );
  runApp(const SizedBox.shrink());
  await SchedulerBinding.instance.endOfFrame;
  open.dispose();
  images.close();
  await store.close();
  await progress.close();
}

/// 逐 1/8 物理像素平移镜头并抓取标题区帧，用于比较字形栅格化是否稳定。
Future<void> sweepPhases(String root, int count, String run) async {
  final binding = WidgetsBinding.instance;
  final view = binding.platformDispatcher.views.first;
  final dpr = view.devicePixelRatio;
  final step = 1 / (8 * dpr);
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;

  // 定位到入口作品：测点位于视口中央、保持全不透明，并避开左上角工具条。
  final locate = find(
    (widget) => widget is Tooltip && widget.message == '定位所选作品',
  ).last;
  final button =
      find((widget) => widget is IconButton, locate).single.widget
          as IconButton;
  button.onPressed!();
  await delay(500);
  await delay(1200);

  final target = find(
    (widget) =>
        widget is Positioned && widget.key == const ValueKey('tmdb:movie:1'),
  ).first;
  RenderBox card() => target.findRenderObject()! as RenderBox;
  Map<String, double> rectOf() {
    final box = card();
    final rect = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    return {
      'left': rect.left,
      'top': rect.top,
      'width': rect.width,
      'height': rect.height,
    };
  }

  final shots = <Map<String, Object?>>[];
  Future<void> shoot(String name) async {
    await delay(30);
    await binding.endOfFrame;
    final image = await boundary.toImage(pixelRatio: 1);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final file = '$count-$run-$name.png';
    await File(p.join(root, file)).writeAsBytes(png!.buffer.asUint8List());
    shots.add({'name': name, 'png': file, 'card': rectOf()});
  }

  Future<void> sweep(String axis, int pointer) async {
    final box = card();
    var position = box.localToGlobal(box.size.center(Offset.zero));
    const kind = ui.PointerDeviceKind.mouse;
    const buttons = kMiddleMouseButton;
    send(
      PointerDownEvent(
        kind: kind,
        buttons: buttons,
        position: position,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
    await delay(80);
    // 从墙面边界移回内部，避免 1/8 像素步进被回弹边界衰减。
    final warmup = axis == 'x' ? const Offset(-40, 0) : const Offset(0, -40);
    position += warmup;
    send(
      PointerMoveEvent(
        kind: kind,
        buttons: buttons,
        position: position,
        delta: warmup,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
    await delay(320);
    await shoot('${axis}0');
    for (var index = 1; index < 8; index++) {
      final delta = axis == 'x' ? Offset(step, 0) : Offset(0, step);
      position += delta;
      send(
        PointerMoveEvent(
          kind: kind,
          buttons: buttons,
          position: position,
          delta: delta,
          pointer: pointer,
          device: 1,
          timeStamp: stamp(),
        ),
      );
      await delay(24);
      await shoot('$axis$index');
    }
    send(
      PointerUpEvent(
        kind: kind,
        position: position,
        pointer: pointer,
        device: 1,
        timeStamp: stamp(),
      ),
    );
    await delay(900);
  }

  await sweep('x', 31);
  await sweep('y', 32);
  await File(p.join(root, '$count-$run.json')).writeAsString(
    jsonEncode({
      'mode': 'phase',
      'count': count,
      'run': run,
      'dpr': dpr,
      'size': [view.physicalSize.width, view.physicalSize.height],
      'stepLogical': step,
      'shots': shots,
    }),
  );
}
