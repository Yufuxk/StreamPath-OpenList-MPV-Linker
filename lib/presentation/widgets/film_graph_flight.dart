import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';

Future<void> openFilmGraphFlight(
  BuildContext context, {
  required Rect scissor,
  required Rect source,
  required ImageProvider<Object>? image,
  ui.Image? texture,
  required String title,
  required Future<void> ready,
  required Future<bool> Function() revalidate,
  required bool returnToOrigin,
  required Rect? Function() returnTarget,
  required Widget Function(BuildContext, VoidCallback) detailBuilder,
  ValueChanged<bool>? onFlying,
}) async {
  final navigator = Navigator.of(context);
  final origin = ModalRoute.of(context);
  final overlay = Overlay.of(context, rootOverlay: true);
  final box = overlay.context.findRenderObject()! as RenderBox;
  final surface = box.globalToLocal(scissor.topLeft) & scissor.size;
  final poster = box.globalToLocal(source.topLeft) & source.size;
  final reduced = MediaQuery.disableAnimationsOf(context);
  final color = Theme.of(context).colorScheme.surfaceContainerHighest;
  final chrome = context.read<ValueNotifier<double?>?>();
  final previous = chrome?.value;
  final key = GlobalKey<_GraphFlightState>();
  final mountedFrame = Completer<void>();
  var showing = true;
  final entry = OverlayEntry(
    builder: (_) => _GraphFlight(
      key: key,
      surface: surface,
      poster: poster,
      image: image,
      texture: texture,
      title: title,
      placeholder: color,
      reduced: reduced,
      mountedFrame: mountedFrame,
    ),
  );
  void remove() {
    if (!showing) return;
    showing = false;
    entry.remove();
    entry.dispose();
  }

  try {
    overlay.insert(entry);
    if (!reduced) onFlying?.call(true);
    await mountedFrame.future;
    await key.currentState?.cover();
    await WidgetsBinding.instance.endOfFrame;
    if (!context.mounted || origin?.isCurrent != true) return;
    if (!await revalidate() || !context.mounted || origin?.isCurrent != true) {
      await key.currentState?.reveal();
      return;
    }
    if (returnToOrigin && navigator.canPop()) {
      navigator.pop();
      if (origin is TransitionRoute<void>) await origin!.completed;
      await WidgetsBinding.instance.endOfFrame;
      await key.currentState?.reveal();
      return;
    }
    chrome?.value = 0;
    final detailSurface = GlobalKey();
    Future<void>? returning;
    late final PageRouteBuilder<void> route;
    void returnToGraph() {
      returning ??= landFilmGraph(
        context,
        boundary: detailSurface,
        revealGraph: () async {
          if (route.isCurrent) navigator.removeRoute(route);
          await route.completed;
          return returnTarget();
        },
      );
    }

    route = PageRouteBuilder<void>(
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration(milliseconds: reduced ? 90 : 260),
      transitionsBuilder: (_, animation, _, child) => AnimatedBuilder(
        animation: animation,
        child: child,
        builder: (_, detail) {
          if (animation.status != AnimationStatus.reverse) return detail!;
          if (returning != null) return const ColoredBox(color: Colors.black);
          final target = returnTarget();
          if (reduced || target == null) {
            return FadeTransition(opacity: animation, child: detail);
          }
          return _GraphLandingScene(
            progress: 1 - animation.value,
            target: target.shift(-scissor.topLeft),
            snapshot: detail!,
          );
        },
      ),
      pageBuilder: (_, _, _) => _GraphArrival(
        onPainted: () {
          remove();
          if (context.mounted) onFlying?.call(false);
        },
        ready: ready,
        reduced: reduced,
        child: Builder(
          builder: (routeContext) => PopScope<void>(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && route.isCurrent) returnToGraph();
            },
            child: RepaintBoundary(
              key: detailSurface,
              child: detailBuilder(routeContext, returnToGraph),
            ),
          ),
        ),
      ),
    );
    await navigator.push(route);
    await route.completed;
    await returning;
    if (context.mounted && origin?.isCurrent == true) chrome?.value = previous;
  } finally {
    remove();
    if (context.mounted) onFlying?.call(false);
  }
}

Future<void> landFilmGraph(
  BuildContext context, {
  required GlobalKey boundary,
  required Future<Rect?> Function() revealGraph,
}) async {
  final navigator = Navigator.of(context);
  final overlay = Overlay.of(context, rootOverlay: true);
  final reduced = MediaQuery.disableAnimationsOf(context);
  final box = overlay.context.findRenderObject()! as RenderBox;
  Rect? target;
  ui.Image? texture;
  final motion = AnimationController(vsync: navigator, value: 1, upperBound: 2);
  final entry = OverlayEntry(
    builder: (_) => Positioned.fill(
      child: AbsorbPointer(
        key: const Key('film-graph-landing'),
        child: AnimatedBuilder(
          animation: motion,
          builder: (_, _) {
            final time = motion.value;
            if (time <= 1 || reduced || texture == null || target == null) {
              final opacity = time <= 1 ? time : 2 - time;
              return ColoredBox(
                key: time == 1 ? const Key('film-graph-landing-black') : null,
                color: Colors.black.withValues(alpha: opacity),
              );
            }
            return _GraphLandingScene(
              key: const Key('film-graph-landing-motion'),
              progress: time - 1,
              target: target,
              snapshot: RawImage(image: texture, fit: BoxFit.fill),
            );
          },
        ),
      ),
    ),
  );
  overlay.insert(entry);
  try {
    await WidgetsBinding.instance.endOfFrame;
    await WidgetsBinding.instance.endOfFrame;
    if (!context.mounted) return;
    if (!reduced) {
      final surface = boundary.currentContext?.findRenderObject();
      if (surface is RenderRepaintBoundary && !surface.size.isEmpty) {
        texture = await surface.toImage(
          pixelRatio: math.min(1, 1280 / surface.size.longestSide),
        );
      }
    }
    if (!context.mounted) return;
    final rect = await revealGraph();
    if (rect != null && box.attached) {
      target = box.globalToLocal(rect.topLeft) & rect.size;
    }
    // 保留黑场，给目标布局和首帧留出绘制时间。
    await WidgetsBinding.instance.endOfFrame;
    await WidgetsBinding.instance.endOfFrame;
    await motion.animateTo(
      2,
      duration: Duration(milliseconds: reduced || target == null ? 90 : 290),
    );
  } finally {
    entry.remove();
    entry.dispose();
    motion.dispose();
    texture?.dispose();
  }
}

class _GraphLandingScene extends StatelessWidget {
  const _GraphLandingScene({
    super.key,
    required this.progress,
    required this.target,
    required this.snapshot,
  });

  final double progress;
  final Rect target;
  final Widget snapshot;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, constraints) {
      final size = constraints.biggest;
      final t = Curves.easeInOutCubic.transform(progress);
      final rect = Rect.lerp(Offset.zero & size, target, t)!;
      final field =
          1 - Curves.easeOut.transform((progress / .47).clamp(0.0, 1.0));
      final ink = (1 - (progress - .40) / .55).clamp(0.0, 1.0);
      final imageLight = Curves.easeOut.transform(
        (progress / .22).clamp(0.0, 1.0),
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: Colors.black.withValues(alpha: field)),
          if (ink > 0)
            Positioned.fromRect(
              rect: rect,
              child: Opacity(
                opacity: ink,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9 * t),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      FittedBox(
                        fit: BoxFit.cover,
                        child: SizedBox.fromSize(size: size, child: snapshot),
                      ),
                      ColoredBox(
                        color: Colors.black.withValues(alpha: 1 - imageLight),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}

class _GraphFlight extends StatefulWidget {
  const _GraphFlight({
    super.key,
    required this.surface,
    required this.poster,
    required this.image,
    this.texture,
    required this.title,
    required this.placeholder,
    required this.reduced,
    required this.mountedFrame,
  });
  final Rect surface, poster;
  final ImageProvider<Object>? image;
  final ui.Image? texture;
  final String title;
  final Color placeholder;
  final bool reduced;
  final Completer<void> mountedFrame;

  @override
  State<_GraphFlight> createState() => _GraphFlightState();
}

class _GraphFlightState extends State<_GraphFlight>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: widget.reduced ? 90 : 280),
  );
  bool _returning = false;
  ImageStream? _imageStream;
  ImageStreamListener? _imageListener;
  ui.Image? _softPoster;
  bool _softPosterPending = false;

  @override
  void initState() {
    super.initState();
    final source = widget.image;
    if (source != null && !widget.reduced) {
      final stream = source.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener(
        _prepareSoftPoster,
        onError: (error, _) => debugPrint(
          'Film graph flight image unavailable: ${error.runtimeType}',
        ),
      );
      _imageStream = stream;
      _imageListener = listener;
      stream.addListener(listener);
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.mountedFrame.complete(),
    );
  }

  void _prepareSoftPoster(ImageInfo info, bool synchronous) {
    if (_softPosterPending) {
      info.dispose();
      return;
    }
    _softPosterPending = true;
    final image = info.image;
    const output = Size(128, 192);
    final sourceSize = Size(image.width.toDouble(), image.height.toDouble());
    final portion = applyBoxFit(BoxFit.cover, sourceSize, output).source;
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImageRect(
      image,
      Alignment.center.inscribe(portion, Offset.zero & sourceSize),
      Offset.zero & output,
      Paint()
        ..imageFilter = ui.ImageFilter.blur(
          sigmaX: 1.4,
          sigmaY: 1.4,
          tileMode: TileMode.clamp,
        ),
    );
    final picture = recorder.endRecording();
    unawaited(
      picture
          .toImage(128, 192)
          .then(
            (soft) {
              if (mounted) {
                setState(() => _softPoster = soft);
              } else {
                soft.dispose();
              }
            },
            onError: (Object error) {
              debugPrint(
                'Film graph poster softening failed: ${error.runtimeType}',
              );
            },
          )
          .whenComplete(() {
            picture.dispose();
            info.dispose();
          }),
    );
  }

  Future<void> cover() async {
    try {
      await _motion.forward().orCancel;
    } on TickerCanceled {
      return;
    }
  }

  Future<void> reveal() async {
    setState(() => _returning = true);
    try {
      await _motion
          .animateBack(0, duration: const Duration(milliseconds: 140))
          .orCancel;
    } on TickerCanceled {
      return;
    }
  }

  @override
  void dispose() {
    if (_imageListener case final listener?) {
      _imageStream?.removeListener(listener);
    }
    _softPoster?.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final surface = widget.surface;
    final poster = widget.poster.shift(-surface.topLeft);
    final destinationSize =
        poster.size *
        math.max(surface.width / poster.width, surface.height / poster.height);
    final destination = Rect.fromCenter(
      center: surface.size.center(Offset.zero),
      width: destinationSize.width,
      height: destinationSize.height,
    );
    return Positioned.fromRect(
      rect: surface,
      child: AbsorbPointer(
        key: const Key('film-graph-flight'),
        child: ClipRect(
          child: AnimatedBuilder(
            animation: _motion,
            child: ColoredBox(
              color: widget.placeholder,
              child: widget.texture != null
                  ? RawImage(
                      image: widget.texture,
                      fit: BoxFit.cover,
                      filterQuality: FilterQuality.low,
                    )
                  : widget.image == null
                  ? const Center(
                      child: Icon(Icons.movie_outlined, color: Colors.white),
                    )
                  : Image(
                      image: widget.image!,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => const SizedBox.expand(),
                    ),
            ),
            builder: (context, cover) {
              final t = _motion.value;
              if (_returning || widget.reduced) {
                return ColoredBox(color: Colors.black.withValues(alpha: t));
              }
              final rect = Rect.lerp(
                poster,
                destination,
                Curves.easeInOutCubic.transform(t),
              )!;
              final dark = Curves.easeInOut.transform(
                ((t - .4) / .6).clamp(0.0, 1.0),
              );
              final field = .60 * Curves.easeOut.transform(t);
              return Stack(
                fit: StackFit.expand,
                clipBehavior: Clip.none,
                children: [
                  ColoredBox(color: Colors.black.withValues(alpha: field)),
                  if (t < 1)
                    Positioned.fromRect(
                      rect: rect,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8 * (1 - t)),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            cover!,
                            if (dark > .48 && _softPoster != null)
                              RawImage(
                                image: _softPoster,
                                fit: BoxFit.cover,
                                opacity: AlwaysStoppedAnimation(
                                  ((dark - .48) / .42).clamp(0.0, 1.0),
                                ),
                              ),
                            if (t < .56)
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      Colors.black.withValues(
                                        alpha: .9 * (1 - t / .56),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (t < .56)
                              Positioned(
                                left: 9,
                                right: 9,
                                bottom: 10,
                                child: Text(
                                  widget.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(
                                      alpha: 1 - t / .56,
                                    ),
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ColoredBox(color: Colors.black.withValues(alpha: dark)),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _GraphArrival extends StatefulWidget {
  const _GraphArrival({
    required this.onPainted,
    required this.ready,
    required this.reduced,
    required this.child,
  });
  final VoidCallback onPainted;
  final Future<void> ready;
  final bool reduced;
  final Widget child;

  @override
  State<_GraphArrival> createState() => _GraphArrivalState();
}

class _GraphArrivalState extends State<_GraphArrival> {
  bool _reveal = false;
  Timer? _deadline;

  void _show() {
    _deadline?.cancel();
    if (mounted && !_reveal) setState(() => _reveal = true);
  }

  @override
  void dispose() {
    _deadline?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.onPainted();
      if (!mounted) return;
      _deadline = Timer(
        Duration(milliseconds: widget.reduced ? 55 : 150),
        _show,
      );
      unawaited(widget.ready.then((_) => _show()));
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      widget.child,
      IgnorePointer(
        ignoring: _reveal,
        child: AnimatedOpacity(
          duration: Duration(milliseconds: widget.reduced ? 90 : 140),
          opacity: _reveal ? 0 : 1,
          curve: Curves.easeOut,
          child: const ColoredBox(color: Colors.black),
        ),
      ),
    ],
  );
}
