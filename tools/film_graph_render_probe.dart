import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;

const _card = Size(144, 216);
const _radius = Radius.circular(8);
const _titleStyle = TextStyle(
  color: Color(0xEBFFFFFF),
  fontSize: 14,
  fontWeight: FontWeight.w600,
);
const _yearStyle = TextStyle(color: Color(0xA6FFFFFF), fontSize: 11);
const _shade = LinearGradient(
  begin: Alignment.topCenter,
  end: Alignment.bottomCenter,
  colors: [Colors.transparent, Color(0xEB080A0F)],
  stops: [.55, .98],
);

enum _Mode { widget, picture, texture, image, rect, clip }

const _titles = ['春天的电影', '星の物語', 'The last winter'];
String _title(int index) => '${_titles[index % _titles.length]} $index';

Future<ui.Image> _artwork() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const bounds = Rect.fromLTWH(0, 0, 342, 513);
  canvas.drawRect(
    bounds,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFFFFC569), Color(0xFF763C56), Color(0xFF2F4A78)],
      ).createShader(bounds),
  );
  for (var index = 0; index < 18; index++) {
    canvas.drawCircle(
      Offset(index * 31 % 342, index * 73 % 513),
      17 + (index % 4) * 16.0,
      Paint()..color = Colors.white.withValues(alpha: .12),
    );
  }
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(342, 513);
  } finally {
    picture.dispose();
  }
}

ui.Picture _recordCard(int index, _Mode mode, ui.Image image, double scale) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(scale);
  final bounds = Offset.zero & _card;
  final rounded = RRect.fromRectAndRadius(bounds, _radius);
  if (mode == _Mode.rect) {
    canvas.drawRRect(rounded, Paint()..color = const Color(0xFF386080));
    return recorder.endRecording();
  }
  canvas.clipRRect(rounded);
  canvas.saveLayer(bounds, Paint());
  paintImage(canvas: canvas, rect: bounds, image: image, fit: BoxFit.cover);
  canvas.drawRect(
    bounds.inflate(2),
    Paint()..shader = _shade.createShader(bounds),
  );
  if (mode != _Mode.image) {
    final title = TextPainter(
      text: TextSpan(text: _title(index), style: _titleStyle),
      textDirection: TextDirection.ltr,
      maxLines: 2,
      ellipsis: '…',
    )..layout(maxWidth: _card.width - 18);
    final year = TextPainter(
      text: const TextSpan(text: '2026', style: _yearStyle),
      textDirection: TextDirection.ltr,
    )..layout();
    final bottom = _card.height - 12;
    title.paint(canvas, Offset(9, bottom - year.height - title.height));
    year.paint(canvas, Offset(9, bottom - year.height));
    title.dispose();
    year.dispose();
  }
  canvas.drawRect(
    const Rect.fromLTWH(5, 4, 24, 3),
    Paint()..color = const Color(0xFFACD6FF),
  );
  canvas.restore();
  return recorder.endRecording();
}

Offset _position(int index, int columns) =>
    Offset((index % columns) * 162.0, (index ~/ columns) * 234.0);

class _Cards extends CustomPainter {
  _Cards(this.progress, this.columns, this.pictures, this.textures)
    : super(repaint: progress);

  final ValueNotifier<double> progress;
  final int columns;
  final List<ui.Picture> pictures;
  final List<ui.Image> textures;

  @override
  void paint(Canvas canvas, Size size) {
    final (offset, scale) = _camera(progress.value);
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(scale);
    final sampler = Paint()..filterQuality = FilterQuality.low;
    final count = textures.isEmpty ? pictures.length : textures.length;
    for (var index = 0; index < count; index++) {
      final position = _position(index, columns);
      if (textures.isEmpty) {
        canvas.save();
        canvas.translate(position.dx, position.dy);
        canvas.drawPicture(pictures[index]);
        canvas.restore();
      } else {
        final image = textures[index];
        canvas.drawImageRect(
          image,
          Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
          position & _card,
          sampler,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_Cards oldDelegate) => false;
}

(Offset, double) _camera(double time) {
  final step = time % 4;
  if (step < 2) return (Offset(26 + step * 15, 18 + step * 6), 1.03);
  final wave = math.sin((step - 2) * math.pi).abs();
  return (Offset(56 - wave * 30, 30 - wave * 12), 1.03 + wave * .17);
}

Widget _widgetCard(int index, ui.Image image, Clip clip) => ClipRRect(
  borderRadius: const BorderRadius.all(_radius),
  clipBehavior: clip,
  child: Stack(
    fit: StackFit.expand,
    children: [
      RawImage(image: image, fit: BoxFit.cover),
      const Positioned(
        left: -2,
        right: -2,
        top: 0,
        bottom: -2,
        child: DecoratedBox(decoration: BoxDecoration(gradient: _shade)),
      ),
      const Positioned(
        left: 5,
        top: 4,
        width: 24,
        height: 3,
        child: ColoredBox(color: Color(0xFFACD6FF)),
      ),
      Positioned(
        left: 9,
        right: 9,
        bottom: 12,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _title(index),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: _titleStyle,
            ),
            const Text('2026', style: _yearStyle),
          ],
        ),
      ),
    ],
  ),
);

Future<void> runRenderProbe(String root, List<String> args) async {
  final mode = _Mode.values.byName(args[0]);
  final count = int.parse(args[1]);
  final seconds = int.parse(args[2]);
  final run = args[3];
  if (![12, 24, 48, 96].contains(count) ||
      seconds < 1 ||
      seconds > 30 ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(run)) {
    throw ArgumentError(
      'Expected 12/24/48/96 cards, 1–30 seconds and run label',
    );
  }
  final columns = math.sqrt(count * 1.7).ceil();
  final progress = ValueNotifier(0.0);
  final art = await _artwork();
  final pictures = <ui.Picture>[];
  final textures = <ui.Image>[];
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final textureScale = (view.devicePixelRatio * 1.25 * 2).ceil() / 2;
  final generationStart = Timeline.now;
  if (mode == _Mode.texture) {
    for (var index = 0; index < count; index++) {
      final picture = _recordCard(index, mode, art, textureScale);
      try {
        textures.add(
          await picture.toImage(
            (_card.width * textureScale).ceil(),
            (_card.height * textureScale).ceil(),
          ),
        );
      } finally {
        picture.dispose();
      }
    }
  } else if (mode != _Mode.widget && mode != _Mode.clip) {
    for (var index = 0; index < count; index++) {
      pictures.add(_recordCard(index, mode, art, 1));
    }
  }
  final generationMicros = Timeline.now - generationStart;
  final boundary = GlobalKey();
  final widget = mode == _Mode.widget || mode == _Mode.clip;
  runApp(
    Directionality(
      textDirection: TextDirection.ltr,
      child: RepaintBoundary(
        key: boundary,
        child: ColoredBox(
          color: const Color(0xFF171922),
          child: ClipRect(
            child: widget
                ? ValueListenableBuilder(
                    valueListenable: progress,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        for (var index = 0; index < count; index++)
                          Positioned.fromRect(
                            rect: _position(index, columns) & _card,
                            child: _widgetCard(
                              index,
                              art,
                              mode == _Mode.clip
                                  ? Clip.antiAlias
                                  : Clip.antiAliasWithSaveLayer,
                            ),
                          ),
                      ],
                    ),
                    builder: (_, time, child) {
                      final (offset, scale) = _camera(time);
                      return Transform(
                        transform: Matrix4.translationValues(
                          offset.dx,
                          offset.dy,
                          0,
                        )..scaleByDouble(scale, scale, 1, 1),
                        child: child,
                      );
                    },
                  )
                : CustomPaint(
                    painter: _Cards(progress, columns, pictures, textures),
                  ),
          ),
        ),
      ),
    ),
  );
  await SchedulerBinding.instance.endOfFrame;
  final frames = <Map<String, int>>[];
  var overflow = false;
  void record(List<ui.FrameTiming> batch) {
    for (final frame in batch) {
      if (frames.length == 16000) {
        overflow = true;
        break;
      }
      frames.add({
        'start': frame.timestampInMicroseconds(ui.FramePhase.vsyncStart),
        'build': frame.buildDuration.inMicroseconds,
        'raster': frame.rasterDuration.inMicroseconds,
        'total': frame.totalSpan.inMicroseconds,
      });
    }
  }

  final binding = SchedulerBinding.instance;
  binding.addTimingsCallback(record);
  final ticker = Ticker((time) {
    progress.value = time.inMicroseconds / Duration.microsecondsPerSecond;
  })..start();
  await Future<void>.delayed(const Duration(seconds: 2));
  final begin = Timeline.now;
  await Future<void>.delayed(Duration(seconds: seconds));
  final end = Timeline.now;
  ticker.dispose();
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  binding.removeTimingsCallback(record);
  if (run.endsWith('visual')) {
    for (final (index, time) in [0.0, 1 / 60, 2 / 60].indexed) {
      progress.value = time;
      await binding.endOfFrame;
      final box =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await box.toImage(pixelRatio: view.devicePixelRatio);
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File(
        p.join(root, 'render-${mode.name}-$count-$run-$index.png'),
      ).writeAsBytes(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      image.dispose();
    }
  }
  await File(
    p.join(root, 'render-${mode.name}-$count-$run.json'),
  ).writeAsString(
    jsonEncode({
      'mode': mode.name,
      'count': count,
      'run': run,
      'size': [view.physicalSize.width, view.physicalSize.height],
      'dpr': view.devicePixelRatio,
      'generationMicros': generationMicros,
      'textureBytes': textures.fold(
        0,
        (sum, image) => sum + image.width * image.height * 4,
      ),
      'overflow': overflow,
      'phases': [
        {'name': 'motion', 'begin': begin, 'end': end},
      ],
      'frames': frames,
    }),
  );
  runApp(const SizedBox.shrink());
  await binding.endOfFrame;
  progress.dispose();
  art.dispose();
  for (final picture in pictures) {
    picture.dispose();
  }
  for (final texture in textures) {
    texture.dispose();
  }
}
