import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../theme/app_theme.dart';
import 'cinematic_states.dart';

/// 页面资料及已挂载图片就绪后，统一结束骨架并保留最短展示时间。
class SkeletonScope extends StatefulWidget {
  const SkeletonScope({
    super.key,
    required this.ready,
    required this.child,
    this.enabled = true,
    this.waitForArtwork = true,
    this.minimumDuration = const Duration(milliseconds: 700),
    this.revealDuration = const Duration(milliseconds: 240),
  });

  final bool ready, enabled, waitForArtwork;
  final Duration minimumDuration, revealDuration;
  final Widget child;

  static bool isShowingOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_SkeletonVisibility>()
          ?.showing ??
      false;

  @override
  State<SkeletonScope> createState() => _SkeletonScopeState();
}

class _SkeletonScopeState extends State<SkeletonScope>
    with SingleTickerProviderStateMixin {
  late final _reveal = AnimationController(vsync: this)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) setState(() {});
    });
  late final _controller = _SkeletonController(
    _reveal,
    _scheduleCheck,
    () => widget.waitForArtwork,
  );
  Timer? _minimumTimer;
  bool _minimumElapsed = false, _checkScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _minimumTimer = Timer(widget.minimumDuration, () {
        _minimumElapsed = true;
        _scheduleCheck();
      });
    });
  }

  void _scheduleCheck() {
    if (!mounted || _checkScheduled || _controller.revealed) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted || _controller.revealed) return;
      if (widget.ready &&
          widget.enabled &&
          _minimumElapsed &&
          _controller.loads.isReady) {
        _controller.revealed = true;
        _reveal.duration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : widget.revealDuration;
        _reveal.forward();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _minimumTimer?.cancel();
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _scheduleCheck();
    return _SkeletonData(
      controller: _controller,
      child: _SkeletonVisibility(
        showing: !_reveal.isCompleted,
        child: widget.child,
      ),
    );
  }
}

class _SkeletonController {
  _SkeletonController(this.reveal, VoidCallback changed, this.waitForArtwork)
    : loads = SkeletonLoadTracker(onChanged: changed);
  final Animation<double> reveal;
  final bool Function() waitForArtwork;
  final SkeletonLoadTracker loads;
  bool revealed = false;

  VoidCallback? hold({required bool artwork}) {
    if (revealed || (artwork && !waitForArtwork())) return null;
    return loads._hold();
  }
}

/// 跟踪已挂载区域的异步内容，供同页局部交接复用。
class SkeletonLoadTracker {
  SkeletonLoadTracker({required this.onChanged});

  final VoidCallback onChanged;
  final _pending = <Object>{};

  bool get isReady => _pending.isEmpty;

  VoidCallback _hold() {
    final token = Object();
    _pending.add(token);
    return () {
      if (_pending.remove(token) && isReady) onChanged();
    };
  }
}

class _SkeletonLocalData extends InheritedWidget {
  const _SkeletonLocalData({
    required this.tracker,
    required this.reveal,
    required super.child,
  });
  final SkeletonLoadTracker tracker;
  final Animation<double>? reveal;

  @override
  bool updateShouldNotify(_SkeletonLocalData oldWidget) =>
      tracker != oldWidget.tracker || reveal != oldWidget.reveal;
}

class _SkeletonSurfaceData extends InheritedWidget {
  const _SkeletonSurfaceData({required this.opacity, required super.child});
  final double opacity;

  @override
  bool updateShouldNotify(_SkeletonSurfaceData oldWidget) =>
      opacity != oldWidget.opacity;
}

class _SkeletonData extends InheritedWidget {
  const _SkeletonData({required this.controller, required super.child});
  final _SkeletonController controller;

  static _SkeletonController? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SkeletonData>()?.controller;

  @override
  bool updateShouldNotify(_SkeletonData oldWidget) =>
      oldWidget.controller != controller;
}

class _SkeletonVisibility extends InheritedWidget {
  const _SkeletonVisibility({required this.showing, required super.child});
  final bool showing;
  @override
  bool updateShouldNotify(_SkeletonVisibility oldWidget) =>
      oldWidget.showing != showing;
}

/// 异步组件报告首帧、缺图或失败已就绪；仅影响最近的骨架页面。
class SkeletonLoadBoundary extends StatefulWidget {
  const SkeletonLoadBoundary({
    super.key,
    required this.ready,
    required this.child,
    this.artwork = false,
  });
  final bool ready, artwork;
  final Widget child;

  static bool isLocallyCoveredOf(BuildContext context) =>
      context
          .getInheritedWidgetOfExactType<_SkeletonLocalData>()
          ?.reveal
          ?.isDismissed ??
      false;

  @override
  State<SkeletonLoadBoundary> createState() => _SkeletonLoadBoundaryState();
}

class _SkeletonLoadBoundaryState extends State<SkeletonLoadBoundary> {
  _SkeletonController? _controller;
  SkeletonLoadTracker? _localLoads;
  VoidCallback? _release;
  VoidCallback? _releaseLocal;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = _SkeletonData.of(context);
    if (controller != _controller) {
      _release?.call();
      _release = null;
      _controller = controller;
    }
    final localLoads = context
        .dependOnInheritedWidgetOfExactType<_SkeletonLocalData>()
        ?.tracker;
    if (localLoads != _localLoads) {
      _releaseLocal?.call();
      _releaseLocal = null;
      _localLoads = localLoads;
    }
    _update();
  }

  @override
  void didUpdateWidget(SkeletonLoadBoundary oldWidget) {
    super.didUpdateWidget(oldWidget);
    _update();
  }

  void _update() {
    if (widget.ready) {
      _release?.call();
      _release = null;
      _releaseLocal?.call();
      _releaseLocal = null;
    } else {
      _release ??= _controller?.hold(artwork: widget.artwork);
      _releaseLocal ??= _localLoads?._hold();
    }
  }

  @override
  void dispose() {
    _release?.call();
    _releaseLocal?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 隐藏内容仍参与布局和异步加载，占位与真实控件使用同一个矩形。
class SkeletonRegion extends StatelessWidget {
  const SkeletonRegion({
    super.key,
    required this.child,
    this.borderRadius = AppTheme.controlRadius,
    this.placeholder,
    this.localReveal,
    this.localLoads,
    this.separateSurface = false,
  });
  static const localPrepaintProgress = .002;

  final Widget child;
  final BorderRadius borderRadius;
  final Widget? placeholder;
  final Animation<double>? localReveal;
  final SkeletonLoadTracker? localLoads;

  /// 毛玻璃底板独立采样，由内容控件应用前景透明度。
  final bool separateSurface;

  static double? surfaceContentOpacityOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_SkeletonSurfaceData>()
      ?.opacity;

  @override
  Widget build(BuildContext context) {
    final reveal = _SkeletonData.of(context)?.reveal;
    final local = localReveal;
    final loads = localLoads;
    if (reveal == null && local == null) return child;
    return AnimatedBuilder(
      animation: local == null
          ? reveal!
          : reveal == null
          ? local
          : Listenable.merge([reveal, local]),
      child: loads == null
          ? child
          : _SkeletonLocalData(tracker: loads, reveal: local, child: child),
      builder: (_, child) {
        final initial = reveal?.value ?? 1.0;
        final progress = local != null && local.value < initial
            ? local.value
            : initial;
        final opacity = Curves.easeOutCubic.transform(progress);
        final skeleton = progress == 1
            ? null
            : placeholder ??
                  CinematicSkeleton(
                    showLines: false,
                    borderRadius: borderRadius,
                  );
        final content = ExcludeSemantics(
          excluding: progress != 1,
          child: IgnorePointer(
            ignoring: progress != 1,
            child: separateSurface
                ? _SkeletonSurfaceData(opacity: opacity, child: child!)
                : SkeletonContentOpacity(opacity: opacity, child: child),
          ),
        );
        return Stack(
          fit: StackFit.passthrough,
          children: [
            if (local == null)
              content
            else
              ExcludeFocus(excluding: progress != 1, child: content),
            if (skeleton != null)
              Positioned.fill(
                child: Opacity(opacity: 1 - opacity, child: skeleton),
              ),
          ],
        );
      },
    );
  }
}

class SkeletonContentOpacity extends Opacity {
  const SkeletonContentOpacity({
    super.key,
    required super.opacity,
    super.child,
  });

  @override
  RenderOpacity createRenderObject(BuildContext context) =>
      _RenderSkeletonOpacity(opacity: opacity);
}

class _RenderSkeletonOpacity extends RenderOpacity {
  _RenderSkeletonOpacity({required super.opacity});

  // 渐显结束后用父层绘制正文，让海报位移保留亚像素精度。
  @override
  bool get alwaysNeedsCompositing =>
      opacity < 1 && super.alwaysNeedsCompositing;
}

/// 骨架覆盖局部区域时，整张卡片的操作仍随正文一同启用。
class SkeletonInteractionBoundary extends StatelessWidget {
  const SkeletonInteractionBoundary({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reveal = _SkeletonData.of(context)?.reveal;
    if (reveal == null) return child;
    return AnimatedBuilder(
      animation: reveal,
      child: child,
      builder: (_, child) {
        final hidden = !reveal.isCompleted;
        return ExcludeFocus(
          excluding: hidden,
          child: ExcludeSemantics(
            excluding: hidden,
            child: IgnorePointer(ignoring: hidden, child: child),
          ),
        );
      },
    );
  }
}
