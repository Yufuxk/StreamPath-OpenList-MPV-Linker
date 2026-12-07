import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../domain/services/film_catalog_image_cache.dart';
import '../widgets/film_artwork.dart';

/// 图谱封面的静态纹理：封面、底部渐变和圆角一次性合成，移动时不再逐帧裁切。
class FilmGraphCoverStore {
  FilmGraphCoverStore(this.cache);

  final FilmCatalogImageCache cache;
  final _slots = <String, _FilmGraphCoverSlot>{};
  static const _maxSlots = 160;
  static const _maxSelected = 64;
  final _selectedOrder = <String>[];
  static final _emptySelected = ValueNotifier<ui.Image?>(null);

  ValueListenable<ui.Image?> ensure(
    String id,
    String? path,
    int sourceWidth,
    int textureWidth,
  ) {
    var slot = _slots[id];
    if (slot != null &&
        slot.path == path &&
        slot.sourceWidth == sourceWidth &&
        slot.textureWidth == textureWidth) {
      _slots.remove(id);
      _slots[id] = slot;
      return slot.texture;
    }
    slot?.dispose();
    slot = _FilmGraphCoverSlot(path, sourceWidth, textureWidth);
    _slots[id] = slot;
    slot.load(cache);
    return slot.texture;
  }

  ValueListenable<ui.Image?> selectedTexture(String id) =>
      _slots[id]?.selectedTexture ?? _emptySelected;

  ui.Image? image(String id) => _slots[id]?.texture.value;

  ui.Image? selectedImage(String id) => _slots[id]?.selectedTexture.value;

  ValueListenable<ui.Image?> ensureSelected(String id) {
    final slot = _slots[id];
    if (slot == null) return _emptySelected;
    slot.requestSelected();
    _selectedOrder
      ..remove(id)
      ..add(id);
    while (_selectedOrder.length > _maxSelected) {
      final victim = _selectedOrder.removeAt(0);
      _slots[victim]?.dropSelected();
    }
    return slot.selectedTexture;
  }

  /// 保留最近用过的纹理，离开画面后仍可复用，避免回拖时重新合成。
  void retain(Set<String> ids) {
    if (_slots.length <= _maxSlots) return;
    for (final id in _slots.keys.toList()) {
      if (_slots.length <= _maxSlots) break;
      if (ids.contains(id)) continue;
      _slots.remove(id)!.dispose();
    }
  }

  void dispose() {
    for (final slot in _slots.values) {
      slot.dispose();
    }
    _slots.clear();
  }
}

class _FilmGraphCoverSlot {
  _FilmGraphCoverSlot(this.path, this.sourceWidth, this.textureWidth);

  final String? path;
  final int sourceWidth;
  final int textureWidth;
  final texture = ValueNotifier<ui.Image?>(null);
  final selectedTexture = ValueNotifier<ui.Image?>(null);
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ui.Image? _source;
  ui.Image? _selected;
  bool _selectedRequested = false;
  int _generation = 0;
  bool _disposed = false;

  Future<void> load(FilmCatalogImageCache cache) async {
    final source = path;
    if (source == null || source.isEmpty) return;
    final generation = ++_generation;
    try {
      final file = await cache.get(source, target: 'w342');
      if (_disposed || generation != _generation) return;
      final provider = filmArtworkProvider(
        file,
        target: 'w342',
        decodeWidth: sourceWidth,
      );
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener(
        (info, _) {
          if (_disposed || generation != _generation) return;
          _setSource(info.image.clone());
        },
        onError: (error, _) {
          if (_disposed || generation != _generation) return;
          debugPrint('Film graph cover failed: ${error.runtimeType}');
        },
      );
      _stream?.removeListener(_listener!);
      _stream = stream;
      _listener = listener;
      stream.addListener(listener);
    } on Exception catch (error) {
      if (!_disposed) {
        debugPrint('Film graph cover load failed: ${error.runtimeType}');
      }
    }
  }

  void _setSource(ui.Image image) {
    final previous = _source;
    _source = image;
    final baked = _bake(image, textureWidth);
    previous?.dispose();
    final old = texture.value;
    texture.value = baked;
    old?.dispose();
    final oldSelected = _selected;
    _selected = null;
    selectedTexture.value = null;
    oldSelected?.dispose();
    if (_selectedRequested) _ensureSelected();
  }

  void requestSelected() {
    _selectedRequested = true;
    _ensureSelected();
  }

  void _ensureSelected() {
    if (_selected != null || _source == null || _disposed) return;
    final image = _bakeSelected(_source!, textureWidth);
    _selected = image;
    selectedTexture.value = image;
  }

  void dropSelected() {
    final image = _selected;
    _selected = null;
    selectedTexture.value = null;
    if (image != null) Timer.run(image.dispose);
  }

  ui.Image _bake(ui.Image source, int width) {
    final outputWidth = width;
    final outputHeight = (width * 1.5).round();
    final sourceSize = Size(source.width.toDouble(), source.height.toDouble());
    final destination =
        Offset.zero & Size(outputWidth.toDouble(), outputHeight.toDouble());
    final fitted = applyBoxFit(BoxFit.cover, sourceSize, destination.size);
    final sourceRect = Alignment.center.inscribe(
      fitted.source,
      Offset.zero & sourceSize,
    );
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final shape = RRect.fromRectAndRadius(
      destination,
      Radius.circular(8 * outputWidth / 144),
    );
    canvas.save();
    canvas.clipRRect(shape);
    canvas.drawImageRect(
      source,
      sourceRect,
      destination,
      Paint()..filterQuality = FilterQuality.medium,
    );
    canvas.drawRect(
      destination,
      Paint()
        ..shader = ui.Gradient.linear(
          destination.topCenter,
          destination.bottomCenter,
          const [Colors.transparent, Color(0xEB080A0F)],
          const [.55, .98],
        ),
    );
    canvas.restore();
    final picture = recorder.endRecording();
    final image = picture.toImageSync(outputWidth, outputHeight);
    picture.dispose();
    return image;
  }

  ui.Image _bakeSelected(ui.Image source, int width) {
    final outputWidth = width;
    final outputHeight = (width * 1.5).round();
    final sourceSize = Size(source.width.toDouble(), source.height.toDouble());
    final destination =
        Offset.zero & Size(outputWidth.toDouble(), outputHeight.toDouble());
    final zoomed = Rect.fromCenter(
      center: destination.center,
      width: outputWidth * 1.05,
      height: outputHeight * 1.05,
    );
    final fitted = applyBoxFit(BoxFit.cover, sourceSize, zoomed.size);
    final sourceRect = Alignment.center.inscribe(
      fitted.source,
      Offset.zero & sourceSize,
    );
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final shape = RRect.fromRectAndRadius(
      destination,
      Radius.circular(8 * outputWidth / 144),
    );
    canvas.save();
    canvas.clipRRect(shape);
    canvas.drawImageRect(
      source,
      sourceRect,
      zoomed,
      Paint()..filterQuality = FilterQuality.medium,
    );
    canvas.drawRect(
      destination,
      Paint()
        ..shader = ui.Gradient.linear(
          zoomed.topCenter,
          zoomed.bottomCenter,
          const [Colors.transparent, Color(0xEB080A0F)],
          const [.55, .98],
        ),
    );
    canvas.restore();
    final picture = recorder.endRecording();
    final image = picture.toImageSync(outputWidth, outputHeight);
    picture.dispose();
    return image;
  }

  void dispose() {
    _disposed = true;
    _generation++;
    _stream?.removeListener(_listener!);
    _stream = null;
    _listener = null;
    _source?.dispose();
    _source = null;
    _selected?.dispose();
    _selected = null;
    selectedTexture.value = null;
    selectedTexture.dispose();
    texture.value?.dispose();
    texture.dispose();
  }
}

/// 直接绘制已经合成好的封面纹理；没有裁切、离屏层或缓存位图。
class FilmGraphCover extends StatelessWidget {
  const FilmGraphCover({
    super.key,
    required this.texture,
    this.selectedTexture,
    this.path,
    this.dim = 0,
    this.blend = 0,
    this.overlayOnly = false,
  });

  final ValueListenable<ui.Image?> texture;
  final ValueListenable<ui.Image?>? selectedTexture;
  final String? path;
  final double dim;
  final double blend;
  final bool overlayOnly;

  Widget _image(ui.Image image) {
    final factor = (255 * (1 - dim)).round().clamp(0, 255);
    return RawImage(
      image: image,
      fit: BoxFit.fill,
      filterQuality: FilterQuality.low,
      color: dim > 0 ? Color.fromRGBO(factor, factor, factor, 1) : null,
      colorBlendMode: BlendMode.modulate,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (overlayOnly) {
      final selected = selectedTexture;
      if (selected == null || blend <= .001) {
        return const SizedBox.expand();
      }
      return ValueListenableBuilder<ui.Image?>(
        valueListenable: selected,
        builder: (_, selectedImage, _) {
          if (selectedImage == null) return const SizedBox.expand();
          if (blend >= .999) return _image(selectedImage);
          return SizedBox.expand(
            child: CustomPaint(
              painter: _SelectedCoverPainter(selectedImage, blend),
            ),
          );
        },
      );
    }
    return ValueListenableBuilder<ui.Image?>(
      valueListenable: texture,
      builder: (_, image, _) {
        if (image == null) {
          return const DecoratedBox(
            decoration: BoxDecoration(
              color: Color(0xFF16161B),
              borderRadius: BorderRadius.all(Radius.circular(8)),
            ),
          );
        }
        final selected = selectedTexture;
        if (selected == null || blend <= .001) return _image(image);
        return ValueListenableBuilder<ui.Image?>(
          valueListenable: selected,
          builder: (_, selectedImage, _) {
            if (selectedImage == null || blend >= .999) {
              return _image(selectedImage ?? image);
            }
            return SizedBox.expand(
              child: CustomPaint(
                painter: _CoverBlendPainter(
                  base: image,
                  selected: selectedImage,
                  blend: blend,
                  dim: dim,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 正常/选中封面在单次 Canvas 中交叉淡入，不创建 Opacity 合成层。
class _CoverBlendPainter extends CustomPainter {
  _CoverBlendPainter({
    required this.base,
    required this.selected,
    required this.blend,
    required this.dim,
  });

  final ui.Image base;
  final ui.Image selected;
  final double blend;
  final double dim;

  ColorFilter _filter(double alpha) {
    final value = (255 * (1 - dim)).round().clamp(0, 255).toDouble() / 255;
    return ColorFilter.matrix([
      value,
      0,
      0,
      0,
      0,
      0,
      value,
      0,
      0,
      0,
      0,
      0,
      value,
      0,
      0,
      0,
      0,
      0,
      alpha,
      0,
    ]);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final quality = FilterQuality.low;
    canvas.drawImageRect(
      base,
      Rect.fromLTWH(0, 0, base.width.toDouble(), base.height.toDouble()),
      rect,
      Paint()
        ..filterQuality = quality
        ..colorFilter = _filter(1),
    );
    canvas.drawImageRect(
      selected,
      Rect.fromLTWH(
        0,
        0,
        selected.width.toDouble(),
        selected.height.toDouble(),
      ),
      rect,
      Paint()
        ..filterQuality = quality
        ..colorFilter = _filter(blend.clamp(0.0, 1.0)),
    );
  }

  @override
  bool shouldRepaint(_CoverBlendPainter old) =>
      old.base != base ||
      old.selected != selected ||
      old.blend != blend ||
      old.dim != dim;
}

/// 只画选中态覆盖纹理，底色由墙面单画布负责。
class _SelectedCoverPainter extends CustomPainter {
  _SelectedCoverPainter(this.image, this.blend);

  final ui.Image image;
  final double blend;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()
        ..filterQuality = FilterQuality.low
        ..colorFilter = ColorFilter.matrix([
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          blend.clamp(0.0, 1.0),
          0,
        ]),
    );
  }

  @override
  bool shouldRepaint(_SelectedCoverPainter old) =>
      old.image != image || old.blend != blend;
}
