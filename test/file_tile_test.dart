import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/data/models/web_dav_file.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/file_tile.dart';
import 'package:streampath/presentation/widgets/glass_surface.dart';
import 'package:streampath/presentation/widgets/sp_icons.dart';

void main() {
  for (final dark in [false, true]) {
    for (final glass in [false, true]) {
      testWidgets('目录正文与侧栏留白使用相同背景 dark=$dark glass=$glass', (tester) async {
        const frameKey = Key('directory-surface-frame');
        await tester.pumpWidget(
          MaterialApp(
            theme: dark
                ? AppTheme.dark(glass: glass)
                : AppTheme.light(glass: glass),
            builder: (_, child) => RepaintBoundary(
              key: frameKey,
              child: ColoredBox(color: const Color(0xFF6080A0), child: child!),
            ),
            home: const Scaffold(
              body: Row(
                children: [
                  SizedBox(width: 64),
                  Expanded(child: FileListSurface(child: SizedBox.expand())),
                ],
              ),
            ),
          ),
        );
        await tester.runAsync(() async {
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(frameKey),
          );
          final image = await boundary.toImage();
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!.buffer.asUint8List();
          for (final y in [16, 100, 200]) {
            final left = (y * image.width + 24) * 4;
            final right = (y * image.width + 500) * 4;
            expect(
              bytes.sublist(left, left + 4),
              bytes.sublist(right, right + 4),
            );
          }
          image.dispose();
        });
      });
    }
  }

  testWidgets('音频使用独立图标而非视频图标', (tester) async {
    const audio = WebDavFile(
      name: 'song.flac',
      href: '/song.flac',
      isDirectory: false,
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: FileTile(file: audio)),
      ),
    );

    expect(find.byIcon(SPIcons.music), findsOneWidget);
    expect(find.byIcon(SPIcons.video), findsNothing);
  });

  testWidgets('文件类型图标沿用原有主题配色', (tester) async {
    final scheme = AppTheme.dark().colorScheme;
    final cases = <({String name, bool directory, IconData icon, Color color})>[
      (
        name: 'folder',
        directory: true,
        icon: SPIcons.folder,
        color: AppTheme.accentForeground(scheme),
      ),
      (
        name: 'movie.mkv',
        directory: false,
        icon: SPIcons.video,
        color: scheme.tertiary,
      ),
      (
        name: 'song.flac',
        directory: false,
        icon: SPIcons.music,
        color: scheme.secondary,
      ),
      (
        name: 'disc.iso',
        directory: false,
        icon: SPIcons.disc,
        color: scheme.tertiary,
      ),
      (
        name: 'song.lrc',
        directory: false,
        icon: SPIcons.lyrics,
        color: scheme.secondary,
      ),
      (
        name: 'movie.ass',
        directory: false,
        icon: SPIcons.subtitles,
        color: AppTheme.accentForeground(scheme),
      ),
      (
        name: 'notes.txt',
        directory: false,
        icon: SPIcons.document,
        color: scheme.outline,
      ),
    ];

    for (final entry in cases) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 500,
              child: FileTile(
                file: WebDavFile(
                  name: entry.name,
                  href: '/${entry.name}',
                  isDirectory: entry.directory,
                ),
              ),
            ),
          ),
        ),
      );
      final icon = tester.widget<Icon>(find.byIcon(entry.icon));
      expect(icon.color, entry.color, reason: entry.name);
      expect(icon.size, 32, reason: entry.name);
    }
  });

  Widget wrap(Widget child) => MaterialApp(
    home: Scaffold(body: ListView(children: [child])),
  );

  group('FileTile 元数据显示', () {
    testWidgets('宽布局悬浮反馈使用未被纯色层遮挡的 Material', (tester) async {
      tester.view.physicalSize = const Size(900, 300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const directory = WebDavFile(
        name: 'Media',
        href: '/dav/Media/',
        isDirectory: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: const FileListSurface(
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(width: 800, child: FileTile(file: directory)),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final inkFinder = find.byType(InkWell);
      final ink = tester.widget<InkWell>(inkFinder);
      expect(ink.hoverColor, AppTheme.dark().hoverColor);

      var foundMaterial = false;
      var opaqueLayerBeforeMaterial = false;
      tester.element(inkFinder).visitAncestorElements((ancestor) {
        if (ancestor.widget is Material) {
          foundMaterial = true;
          return false;
        }
        if (ancestor.widget is ColoredBox) opaqueLayerBeforeMaterial = true;
        return true;
      });

      expect(foundMaterial, isTrue);
      expect(opaqueLayerBeforeMaterial, isFalse);
      expect(
        find.descendant(
          of: find.byType(FileListSurface),
          matching: find.byType(GlassSurface),
        ),
        findsNothing,
      );
      final material = tester.widget<Material>(
        find.descendant(
          of: find.byType(FileListSurface),
          matching: find.byType(Material),
        ),
      );
      expect(material.type, MaterialType.transparency);
      expect(tester.takeException(), isNull);
    });

    testWidgets('宽窗口显示文件大小和修改时间', (tester) async {
      final file = WebDavFile(
        name: 'movie.mkv',
        href: '/dav/movie.mkv',
        isDirectory: false,
        size: 1073741824,
        modified: DateTime(2024, 1, 2, 3, 4, 5),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const FileListHeader(),
                FileTile(file: file),
              ],
            ),
          ),
        ),
      );

      expect(find.text('名称'), findsOneWidget);
      expect(find.text('修改时间'), findsOneWidget);
      expect(find.text('大小'), findsOneWidget);
      final header = tester.widget<Container>(
        find.byKey(const Key('file-list-header')),
      );
      expect(header.color, isNull);
      expect(header.decoration, isNull);
      expect(find.text('1.0 GB'), findsOneWidget);
      expect(find.text('2024-01-02 03:04:05'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('名称')).dx,
        tester.getTopLeft(find.byIcon(SPIcons.video)).dx,
      );
      expect(
        tester.getTopRight(find.text('修改时间')).dx,
        tester.getTopRight(find.text('2024-01-02 03:04:05')).dx,
      );
      final tile = find.byKey(
        const ValueKey<String>('wide-file-tile-/dav/movie.mkv'),
      );
      expect(tester.getSize(tile).height, 56);
      expect(
        tester.getCenter(find.text('movie.mkv')).dy,
        tester.getCenter(tile).dy,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('索引结果用所在文件夹替代协议未提供的修改时间', (tester) async {
      const file = WebDavFile(
        name: 'movie.mkv',
        href: '影视/movie.mkv',
        isDirectory: false,
        size: 1024,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                FileListHeader(metadataColumnLabel: '所在文件夹'),
                FileTile(
                  file: file,
                  subtitle: '影视/电影',
                  metadataColumnText: '电影',
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.text('所在文件夹'), findsOneWidget);
      expect(find.text('影视/电影'), findsOneWidget);
      expect(find.text('电影'), findsOneWidget);
      expect(find.text('修改时间'), findsNothing);
      expect(
        tester.getTopLeft(find.text('影视/电影')).dx,
        tester.getTopLeft(find.text('movie.mkv')).dx,
      );
      expect(
        tester.getCenter(find.text('影视/电影')).dy,
        greaterThan(tester.getCenter(find.text('movie.mkv')).dy),
      );
      expect(
        tester.getCenter(find.text('电影')).dx,
        greaterThan(tester.getCenter(find.text('影视/电影')).dx),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('宽窗口中的目录以短杠表示大小并显示修改时间', (tester) async {
      final directory = WebDavFile(
        name: 'Season 1',
        href: '/dav/Season%201/',
        isDirectory: true,
        modified: DateTime(2024, 5, 6, 7, 8, 9),
      );

      await tester.pumpWidget(wrap(FileTile(file: directory)));

      expect(find.text('-'), findsOneWidget);
      expect(find.text('0 B'), findsNothing);
      expect(find.text('2024-05-06 07:08:09'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄窗口中的目录只把时间放入副标题', (tester) async {
      final directory = WebDavFile(
        name: 'Season 1',
        href: '/dav/Season%201/',
        isDirectory: true,
        modified: DateTime(2024, 5, 6, 7, 8, 9),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 500, child: FileTile(file: directory)),
          ),
        ),
      );

      expect(find.text('2024-05-06 07:08:09'), findsOneWidget);
      expect(find.textContaining('目录'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄窗口中的普通文件显示大小和时间', (tester) async {
      final file = WebDavFile(
        name: 'movie.mkv',
        href: '/dav/movie.mkv',
        isDirectory: false,
        size: 1048576,
        modified: DateTime(2024, 5, 6, 7, 8, 9),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 500, child: FileTile(file: file)),
          ),
        ),
      );

      expect(find.text('1.0 MB · 2024-05-06 07:08:09'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('FileTile 单击行为', () {
    testWidgets('视频文件：单击触发播放回调', (tester) async {
      var taps = 0;
      final video = WebDavFile(
        name: '01.mp4',
        href: '/dav/01.mp4',
        isDirectory: false,
      );
      await tester.pumpWidget(wrap(FileTile(file: video, onTap: () => taps++)));

      await tester.tap(find.text('01.mp4'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(taps, 1, reason: '视频单击直接触发播放');
    });

    testWidgets('目录文件：单击正常触发 onTap', (tester) async {
      var taps = 0;
      final dir = WebDavFile(
        name: 'Season 1',
        href: '/dav/Season%201',
        isDirectory: true,
      );
      await tester.pumpWidget(wrap(FileTile(file: dir, onTap: () => taps++)));

      await tester.tap(find.text('Season 1'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(taps, 1, reason: '目录单击进入');
    });

    testWidgets('「返回上级」条目：单击正常触发', (tester) async {
      var taps = 0;
      final self = WebDavFile(
        name: '.',
        href: '/dav/',
        isDirectory: true,
        isSelfEntry: true,
      );
      await tester.pumpWidget(wrap(FileTile(file: self, onTap: () => taps++)));

      await tester.tap(find.text('.'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(taps, 1);
    });
  });
}
