import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../localization/app_text.dart';
import 'window_title_bar.dart';

/// 首屏完成布局后淡出并释放整窗加载遮罩。
class StartupOverlay extends StatefulWidget {
  const StartupOverlay({
    super.key,
    required this.ready,
    required this.child,
    this.frameBuilder,
  });

  final ValueListenable<bool> ready;
  final Widget child;
  final Widget Function(Animation<double> reveal, Widget content)? frameBuilder;

  @override
  State<StartupOverlay> createState() => _StartupOverlayState();
}

class _StartupOverlayState extends State<StartupOverlay>
    with SingleTickerProviderStateMixin {
  Timer? _minimumDisplay;
  bool _prepared = false;
  late final _transition = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
  );
  late final _reveal = _transition.view;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _minimumDisplay = Timer(const Duration(milliseconds: 800), () {
        if (_prepared) _revealContent();
      });
      widget.ready.addListener(_prepareContent);
      _prepareContent();
    });
  }

  @override
  void didUpdateWidget(StartupOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ready != widget.ready &&
        _minimumDisplay != null &&
        _transition.value == 0) {
      oldWidget.ready.removeListener(_prepareContent);
      widget.ready.addListener(_prepareContent);
      _prepareContent();
    }
  }

  Future<void> _prepareContent() async {
    if (!widget.ready.value) return;
    widget.ready.removeListener(_prepareContent);
    // 零透明度跳过绘制。先用最小非零 Alpha 提交正文和背景的首帧。
    _transition.value = 1 / 255;
    final binding = WidgetsBinding.instance;
    await binding.endOfFrame;
    if (!mounted) return;
    // 首帧提交时 Raster 可能仍在绘制，等后续帧推进再启动淡出时钟。
    await binding.endOfFrame;
    if (!mounted) return;
    await binding.endOfFrame;
    if (!mounted) return;
    _prepared = true;
    if (!_minimumDisplay!.isActive) _revealContent();
  }

  void _revealContent() {
    _transition.animateTo(
      1,
      duration: _transition.duration,
      curve: Curves.easeInOut,
    );
  }

  @override
  void dispose() {
    _minimumDisplay?.cancel();
    widget.ready.removeListener(_prepareContent);
    _transition.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 从自定义背景外层取色，避免背景就绪时遮罩提前变透明。
    final content = Stack(
      fit: StackFit.expand,
      children: [
        FadeTransition(
          key: const Key('startup-content'),
          opacity: _reveal,
          child: widget.child,
        ),
        AnimatedBuilder(
          animation: _reveal,
          child: AbsorbPointer(
            child: Material(
              key: const Key('startup-surface'),
              color: Theme.of(context).scaffoldBackgroundColor,
              child: const _StartupArtwork(),
            ),
          ),
          builder: (context, child) => _transition.isCompleted
              ? const SizedBox.shrink()
              : Opacity(
                  key: const Key('startup-overlay'),
                  opacity: _transition.isAnimating ? 1 - _reveal.value : 1,
                  child: child,
                ),
        ),
      ],
    );
    return widget.frameBuilder?.call(_reveal, content) ?? content;
  }
}

class _StartupArtwork extends StatelessWidget {
  const _StartupArtwork();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = theme.colorScheme.onSurface;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final left = size.width * .095;
        final typeSize = math.min(size.width * .082, size.height * .17);
        return CustomPaint(
          painter: _FilmStripPainter(ink),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                left: left,
                top: size.height * .47 - typeSize,
                width: size.width * .36,
                height: typeSize * 2,
                child: FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Text(
                    'Stream\nPath',
                    semanticsLabel: 'StreamPath',
                    textScaler: TextScaler.noScaling,
                    style: theme.textTheme.headlineSmall!.copyWith(
                      color: ink,
                      fontSize: typeSize,
                      height: 1,
                      letterSpacing: -typeSize * .04,
                    ),
                  ),
                ),
              ),
              Positioned(
                left: left,
                top: size.height * .47 + typeSize * 1.36,
                width: typeSize * .68,
                height: 1,
                child: ColoredBox(color: ink.withValues(alpha: .35)),
              ),
              Positioned(
                left: left,
                bottom: size.height * .085,
                width: size.width * .4,
                height: size.height * .14,
                child: FittedBox(
                  alignment: Alignment.bottomLeft,
                  fit: BoxFit.scaleDown,
                  child: AppText(
                    '正在加载影视库…',
                    style: theme.textTheme.bodySmall!.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _FilmStripPainter extends CustomPainter {
  const _FilmStripPainter(this.ink);

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width * .62;
    final height = math.min(size.height * .62, width * .64);
    final pitch = width / 5;
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = ink.withValues(alpha: .14);
    final fill = Paint()..color = ink.withValues(alpha: .035);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    // 宽窗收小倾角，让胶片上边缘避开窗口按钮。
    final top = size.height * .58 - height * .42;
    final slope = (top - WindowTitleBar.height - 4) / (size.width * .51);
    canvas.translate(size.width * .49, top);
    canvas.rotate(-math.min(16 * math.pi / 180, math.atan(slope)));
    canvas.drawRect(Rect.fromLTWH(0, 0, width, height), edge);
    for (var i = 0; i < 5; i++) {
      final frame = Rect.fromLTWH(
        (i + .05) * pitch,
        height * .12,
        pitch * .9,
        height * .76,
      );
      canvas.drawRect(frame, fill);
      canvas.drawRect(frame, edge);
    }
    fill.color = ink.withValues(alpha: .15);
    final hole = math.min(height * .034, pitch * .07);
    for (var i = 0; i < 35; i++) {
      final x = (i + .5) * width / 35;
      final slot = Rect.fromCenter(
        center: Offset(x, height * .06),
        width: hole,
        height: hole * .75,
      );
      canvas.drawRect(slot, fill);
      canvas.drawRect(slot.shift(Offset(0, height * .88)), fill);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_FilmStripPainter oldDelegate) => ink != oldDelegate.ink;
}
