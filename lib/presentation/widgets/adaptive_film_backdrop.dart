import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../domain/services/film_catalog_image_cache.dart';
import 'adaptive_backdrop_layout.dart';
import 'film_artwork.dart';
import 'film_watch_overlay.dart';
import 'film_adaptive_foreground.dart';
import 'transition_content.dart';

enum FilmBackdropStyle { detail, library, showcase, graph }

/// 导航期间持有一份已解码背景引用，页面分别持有绘制用引用。
class FilmBackdropSnapshot {
  FilmBackdropSnapshot._(this._cache, this._path, this._dpr, this._frame);

  final FilmCatalogImageCache _cache;
  final String _path;
  final double _dpr;
  final _BackdropFrame _frame;

  void dispose() => _frame.info.dispose();
}

/// 全窗口背景共用原图像素上限、预模糊补边与有界切图动画。
class AdaptiveFilmBackdrop extends StatefulWidget {
  const AdaptiveFilmBackdrop({
    super.key,
    required this.cache,
    this.path,
    this.file,
    this.style = FilmBackdropStyle.detail,
    this.onReady,
    this.onError,
    this.onImageReady,
    this.watchStore,
    this.workId,
    this.textColors,
    this.fadeFirstFrame = false,
    this.initialFrame,
    this.revision = 0,
  }) : assert(path == null || file == null);

  final FilmCatalogImageCache cache;
  final String? path;
  final File? file;
  final FilmBackdropStyle style;
  final VoidCallback? onReady;
  final VoidCallback? onError;
  final VoidCallback? onImageReady;
  final FilmCatalogStore? watchStore;
  final int? workId;
  final FilmBackdropTextController? textColors;
  final bool fadeFirstFrame;
  final FilmBackdropSnapshot? initialFrame;
  final int revision;

  @override
  AdaptiveFilmBackdropState createState() => AdaptiveFilmBackdropState();
}

class AdaptiveFilmBackdropState extends State<AdaptiveFilmBackdrop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _transition;
  late final Animation<double> _opacity;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  _BackdropFrame? _current, _previous;
  int _generation = 0;
  double? _dpr;
  AdaptiveBackdropLayout? _layout;
  (Size, Size, double)? _layoutInputs;
  bool _moving = false, _loadPending = false;
  bool _reloadFile = false;
  (ImageProvider<Object>, int)? _pendingCommit;
  Object? _samplingInputs;

  FilmBackdropSnapshot? capture() {
    final frame = _current;
    final path = widget.path;
    if (frame == null || path == null || frame.thumbnailPath != path) {
      return null;
    }
    return FilmBackdropSnapshot._(widget.cache, path, _dpr!, frame.clone());
  }

  bool _restoreInitialFrame(double dpr) {
    final seed = widget.initialFrame;
    if (_dpr != null ||
        seed == null ||
        seed._cache != widget.cache ||
        seed._path != widget.path ||
        seed._dpr != dpr) {
      return false;
    }
    final frame = _current = seed._frame.clone();
    _loadPending = !frame.isOriginal;
    if (widget.onReady != null || widget.onImageReady != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _current != frame) return;
        widget.onReady?.call();
        widget.onImageReady?.call();
      });
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    _transition =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 220),
          value: 1,
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed && _previous != null) {
            setState(() {
              _previous!.info.dispose();
              _previous = null;
            });
          }
        });
    _opacity = _transition.drive(CurveTween(curve: Curves.easeOutSine));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _samplingInputs = null;
    final moving = StreamPathTransitionScope.of(context);
    if (moving != _moving) {
      _moving = moving;
      if (moving) {
        _transition.stop();
        if (_stream != null || _current == null) {
          _generation++;
          _stopStream();
          _loadPending = true;
        }
      } else {
        if (_loadPending) _load();
        if (_previous != null) _transition.forward();
      }
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (_dpr != dpr) {
      final restored = _restoreInitialFrame(dpr);
      _dpr = dpr;
      if (!restored || (_loadPending && !_moving)) _load();
    }
  }

  @override
  void didUpdateWidget(AdaptiveFilmBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cache != widget.cache ||
        oldWidget.path != widget.path ||
        oldWidget.file?.path != widget.file?.path ||
        oldWidget.revision != widget.revision) {
      if (oldWidget.revision != widget.revision) _reloadFile = true;
      if (oldWidget.cache != widget.cache) _clearFrames();
      _load();
    }
  }

  void _stopStream() {
    if (_listener != null) _stream?.removeListener(_listener!);
    _stream = null;
    _listener = null;
  }

  void _clearFrames() {
    _transition.stop();
    _current?.info.dispose();
    _previous?.info.dispose();
    _current = _previous = null;
    _layout = null;
    _layoutInputs = null;
  }

  void _load() {
    if (_moving) {
      _generation++;
      _stopStream();
      _loadPending = true;
      return;
    }
    _loadPending = false;
    final generation = ++_generation;
    _stopStream();
    if (_current != null && _current!.blur == null) {
      _current!.blurRequested = false;
    }
    final path = widget.path;
    final file = widget.file;
    if (file == null && (path == null || path.isEmpty)) {
      _clearFrames();
      return;
    }
    if (file != null) {
      if (_reloadFile) {
        _reloadFile = false;
        unawaited(_reloadLocalFile(file, generation));
      } else {
        _resolve(file, generation);
      }
      return;
    }
    final original = widget.cache.knownFile(path, 'original');
    final known =
        original ??
        widget.cache.knownFile(path, 'w780') ??
        (widget.style == FilmBackdropStyle.graph
            ? widget.cache.knownFile(path, 'w342')
            : null);
    if (known != null) {
      _resolve(known, generation, isOriginal: original != null);
    }
    unawaited(_loadPath(path!, generation));
  }

  Future<void> _reloadLocalFile(File file, int generation) async {
    await filmArtworkProvider(
      file,
      target: 'original',
      backdrop: true,
      devicePixelRatio: _dpr!,
    ).evict();
    if (mounted && generation == _generation) {
      _resolve(file, generation, force: true);
    }
  }

  Future<void> _loadPath(String path, int generation) async {
    try {
      File file;
      var isOriginal = true;
      try {
        file = await widget.cache.get(path, target: 'original');
      } on FilmCatalogException {
        final cached =
            await widget.cache.cached(path, 'w780') ??
            (widget.style == FilmBackdropStyle.graph
                ? await widget.cache.cached(path, 'w342')
                : null);
        if (cached == null) rethrow;
        file = cached;
        isOriginal = false;
      }
      if (mounted && generation == _generation) {
        _resolve(file, generation, isOriginal: isOriginal);
      }
    } on FilmCatalogException catch (error) {
      if (mounted && generation == _generation) _failed(error.code);
    } on FileSystemException catch (error) {
      if (mounted && generation == _generation) {
        _failed(error.osError?.errorCode);
      }
    }
  }

  void _failed(Object? code) {
    debugPrint('Film backdrop load failed: $code');
    widget.onReady?.call();
    widget.onError?.call();
  }

  void _resolve(
    File file,
    int generation, {
    ImageProvider<Object>? provider,
    bool force = false,
    bool isOriginal = true,
  }) {
    if (_moving) {
      _loadPending = true;
      _reloadFile = _reloadFile || force;
      return;
    }
    final thumbnailPath = provider == null ? widget.path : null;
    provider ??= filmArtworkProvider(
      file,
      target: 'original',
      backdrop: true,
      devicePixelRatio: _dpr!,
    );
    if ((!force && _current?.provider == provider) ||
        _pendingCommit == (provider, generation)) {
      return;
    }
    _stopStream();
    final stream = _stream = provider.resolve(
      createLocalImageConfiguration(context),
    );
    final resolvedProvider = provider;
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, synchronous) {
        stream.removeListener(listener);
        if (_listener == listener) {
          _stream = null;
          _listener = null;
        }
        if (!mounted || generation != _generation) {
          info.dispose();
          return;
        }
        if (_moving) {
          info.dispose();
          _loadPending = true;
          return;
        }
        void commit() => _commitFrame(
          file,
          resolvedProvider,
          info,
          thumbnailPath,
          generation,
          isOriginal,
        );
        // 同步命中首张图时，背景与橱窗前景一起在下一帧提交。
        if (_current == null &&
            widget.onImageReady != null &&
            SchedulerBinding.instance.schedulerPhase ==
                SchedulerPhase.persistentCallbacks) {
          _pendingCommit = (resolvedProvider, generation);
          WidgetsBinding.instance.addPostFrameCallback((_) => commit());
        } else {
          commit();
        }
      },
      onError: (Object error, StackTrace? stack) {
        stream.removeListener(listener);
        if (mounted && generation == _generation) {
          // 重新加载失败时保留最后一帧有效背景。
          _failed(error.runtimeType);
        }
      },
    );
    _listener = listener;
    stream.addListener(listener);
  }

  void _commitFrame(
    File file,
    ImageProvider<Object> provider,
    ImageInfo info,
    String? thumbnailPath,
    int generation,
    bool isOriginal,
  ) {
    if (_pendingCommit == (provider, generation)) _pendingCommit = null;
    if (!mounted || generation != _generation || _moving) {
      info.dispose();
      if (mounted && generation == _generation && _moving) _loadPending = true;
      return;
    }
    setState(() {
      _previous?.info.dispose();
      _previous = _current;
      _current = _BackdropFrame(
        file,
        provider,
        info,
        thumbnailPath,
        isOriginal,
      );
      _layout = null;
      _layoutInputs = null;
      if (_previous == null && !widget.fadeFirstFrame) {
        _transition.value = 1;
      } else {
        _transition.forward(from: 0);
      }
    });
    widget.onReady?.call();
    widget.onImageReady?.call();
  }

  void _scheduleBlur(_BackdropFrame frame) {
    if (_moving || frame.blurRequested) return;
    frame.blurRequested = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _current != frame) return;
      if (_layout?.mode != AdaptiveBackdropMode.extended) {
        frame.blurRequested = false;
        return;
      }
      if (_moving) {
        frame.blurRequested = false;
        return;
      }
      unawaited(_prepareBlur(frame));
    });
  }

  Future<void> _prepareBlur(_BackdropFrame frame) async {
    final generation = _generation;
    try {
      final thumbnail = frame.thumbnailPath == null
          ? null
          : await widget.cache.cached(frame.thumbnailPath!, 'w780');
      if (!mounted || generation != _generation || _current != frame) return;
      if (_moving) {
        frame.blurRequested = false;
        return;
      }
      final blur = await widget.cache.backdropBlurs.get(
        frame.file,
        thumbnail: thumbnail,
      );
      if (mounted &&
          generation == _generation &&
          _current == frame &&
          blur != null) {
        if (_moving) {
          frame.blurRequested = false;
          return;
        }
        setState(() => frame.blur = blur);
      }
    } on FileSystemException catch (error) {
      debugPrint(
        'Film backdrop preparation failed: ${error.osError?.errorCode}',
      );
    } on FilmCatalogException catch (error) {
      debugPrint('Film backdrop preparation failed: ${error.code}');
    }
  }

  @override
  void dispose() {
    _generation++;
    _stopStream();
    _clearFrames();
    _transition.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: IgnorePointer(
      child: _sampleBoundary(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final viewport = constraints.biggest;
            final theme = Theme.of(context);
            final surface = theme.scaffoldBackgroundColor;
            final frame = _current;
            final samplingInputs = (
              frame,
              _previous,
              frame?.blur,
              viewport,
              surface,
              theme.brightness,
              widget.style,
            );
            if (widget.textColors != null &&
                _samplingInputs != samplingInputs) {
              _samplingInputs = samplingInputs;
              widget.textColors!.refresh();
            }
            if (frame == null || viewport.isEmpty) {
              return ColoredBox(color: surface);
            }
            final inputs = (frame.size, viewport, _dpr!);
            if (_layoutInputs != inputs) {
              _layout = AdaptiveBackdropLayout.calculate(
                image: frame.size,
                viewport: viewport,
                devicePixelRatio: _dpr!,
                previousMode: _layout?.mode,
              );
              _layoutInputs = inputs;
            }
            if (widget.style != FilmBackdropStyle.graph &&
                _layout!.mode == AdaptiveBackdropMode.extended) {
              _scheduleBlur(frame);
            }
            frame.mode = _layout!.mode;
            final old = _previous;
            final oldLayout = old == null
                ? null
                : AdaptiveBackdropLayout.calculate(
                    image: old.size,
                    viewport: viewport,
                    devicePixelRatio: _dpr!,
                    previousMode: old.mode,
                  );
            if (old != null) old.mode = oldLayout!.mode;
            Widget content = Stack(
              fit: StackFit.expand,
              children: [
                if (old != null) _visual(old, oldLayout!),
                FadeTransition(
                  opacity: _opacity,
                  child: _visual(frame, _layout!),
                ),
              ],
            );
            if (widget.workId != null) {
              content = FilmWatchOverlay(
                store: widget.watchStore!,
                workId: widget.workId!,
                showStatus: false,
                canReveal: false,
                child: content,
              );
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: surface),
                content,
                ..._gradients(theme, viewport),
              ],
            );
          },
        ),
      ),
    ),
  );

  Widget _sampleBoundary({required Widget child}) => widget.textColors == null
      ? child
      : FilmBackdropSamplingBoundary(
          controller: widget.textColors!,
          child: child,
        );

  Widget _visual(_BackdropFrame frame, AdaptiveBackdropLayout layout) {
    Widget sharp(BoxFit fit) => RawImage(
      key: const Key('adaptive-backdrop-sharp'),
      image: frame.info.image,
      scale: frame.info.scale,
      fit: fit,
      filterQuality: FilterQuality.high,
    );
    if (widget.style == FilmBackdropStyle.graph) {
      return ClipRect(
        child: ImageFiltered(
          imageFilter: ui.ImageFilter.blur(
            sigmaX: 45,
            sigmaY: 45,
            tileMode: TileMode.clamp,
          ),
          child: sharp(BoxFit.cover),
        ),
      );
    }
    if (layout.mode == AdaptiveBackdropMode.cover) return sharp(BoxFit.cover);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (frame.blur case final blur?)
          Image(
            key: ValueKey(blur.path),
            image: FileImage(blur),
            gaplessPlayback: true,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
            frameBuilder: (_, child, decodedFrame, _) {
              if (decodedFrame != null && !frame.blurPainted) {
                frame.blurPainted = true;
                if (_current == frame) widget.textColors?.refresh();
              }
              return child;
            },
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
        Positioned.fromRect(
          rect: layout.foreground,
          child: ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) => RadialGradient(
              center: const Alignment(.04, -.02),
              radius: 1,
              colors: const [Colors.white, Colors.white, Colors.transparent],
              stops: const [0, .39, .65],
              // CSS farthest-corner 椭圆：单位方形上的圆再等比映射到图片边界。
              transform: _BackdropEllipse(bounds.size),
            ).createShader(bounds),
            child: sharp(BoxFit.contain),
          ),
        ),
      ],
    );
  }

  List<Widget> _gradients(ThemeData theme, Size viewport) {
    if (widget.style == FilmBackdropStyle.graph) {
      return const [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              radius: .86,
              colors: [Color(0x8C000000), Color(0xE0000000)],
            ),
          ),
        ),
      ];
    }
    if (widget.style == FilmBackdropStyle.showcase) {
      return [
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                Color(0x66000000),
                Colors.transparent,
                Colors.transparent,
                Color(0x66000000),
              ],
              stops: [0, .18, .82, 1],
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x59000000), Colors.transparent],
              stops: [0, .28],
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0, -.08),
              radius: .5,
              colors: [Color(0x59000000), Colors.transparent],
              stops: [.25, 1],
              transform: _ShowcaseEllipse(),
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black],
              stops: [.62, 1],
            ),
          ),
        ),
      ];
    }
    final base = theme.scaffoldBackgroundColor.withValues(alpha: 1);
    final library = widget.style == FilmBackdropStyle.library;
    final dark = theme.brightness == Brightness.dark;
    final narrow = viewport.width < 800;
    // 深色宽窗使用多段平滑衰减：左侧信息区保持深度，右侧高光与阴影之间不出现转折线。
    final reading = library
        ? [
            base.withValues(alpha: dark ? .90 : .96),
            base.withValues(alpha: dark ? .58 : .78),
            base.withValues(alpha: dark ? .36 : .66),
          ]
        : dark && !narrow
        ? [
            for (final alpha in const [
              .84,
              .80,
              .76,
              .72,
              .66,
              .54,
              .38,
              .20,
              .06,
            ])
              base.withValues(alpha: alpha),
          ]
        : [
            base.withValues(alpha: .96),
            base.withValues(alpha: narrow ? .86 : .78),
            base.withValues(alpha: narrow ? .78 : .56),
            base.withValues(alpha: narrow ? .74 : .38),
          ];
    final readingStops = library
        ? const <double>[0, .48, 1]
        : dark && !narrow
        ? const <double>[0, .20, .38, .52, .62, .72, .82, .92, 1]
        : const <double>[0, .4, .72, 1];
    return [
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: reading, stops: readingStops),
        ),
      ),
      // 详情页左上角独立径向暗区：为 Clearlogo 与标题保留局部深度。
      if (!library)
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(-.7, -.85),
              radius: 1.35,
              colors: [
                base.withValues(alpha: dark ? .46 : .32),
                base.withValues(alpha: dark ? .18 : .12),
                Colors.transparent,
              ],
              stops: const [0, .45, 1],
            ),
          ),
        ),
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: library
                ? [
                    base.withValues(alpha: dark ? .72 : .86),
                    base.withValues(alpha: .64),
                    base,
                  ]
                : [
                    base.withValues(alpha: dark ? .60 : .65),
                    base.withValues(alpha: dark ? .06 : .10),
                    base.withValues(alpha: .72),
                    base,
                  ],
            stops: library ? const [0, .64, 1] : const [0, .38, .72, 1],
          ),
        ),
      ),
    ];
  }
}

class _ShowcaseEllipse extends GradientTransform {
  const _ShowcaseEllipse();

  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) {
    final center = const Alignment(0, -.08).withinRect(bounds);
    return Matrix4.identity()
      ..translateByDouble(center.dx, center.dy, 0, 1)
      ..scaleByDouble(
        bounds.width / bounds.shortestSide,
        bounds.height * .8 / bounds.shortestSide,
        1,
        1,
      )
      ..translateByDouble(-center.dx, -center.dy, 0, 1);
  }
}

class _BackdropFrame {
  _BackdropFrame(
    this.file,
    this.provider,
    this.info,
    this.thumbnailPath,
    this.isOriginal,
  );
  final File file;
  final ImageProvider<Object> provider;
  final ImageInfo info;
  final String? thumbnailPath;
  final bool isOriginal;
  File? blur;
  bool blurRequested = false;
  bool blurPainted = false;
  AdaptiveBackdropMode? mode;

  _BackdropFrame clone() =>
      _BackdropFrame(file, provider, info.clone(), thumbnailPath, isOriginal)
        ..blur = blur
        ..blurRequested = blur != null;

  Size get size =>
      Size(info.image.width.toDouble(), info.image.height.toDouble());
}

class _BackdropEllipse extends GradientTransform {
  const _BackdropEllipse(this.size);
  final Size size;
  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) {
    final center = const Alignment(.04, -.02).withinRect(bounds);
    return Matrix4.identity()
      ..translateByDouble(center.dx, center.dy, 0, 1)
      ..scaleByDouble(
        size.width * .52 * math.sqrt2 / size.shortestSide,
        size.height * .51 * math.sqrt2 / size.shortestSide,
        1,
        1,
      )
      ..translateByDouble(-center.dx, -center.dy, 0, 1);
  }
}
