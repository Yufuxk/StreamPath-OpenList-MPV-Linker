import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import 'glass_surface.dart';
import 'skeleton_scope.dart';

/// 连续玻璃底板承接封面圆角与悬停上浮，前景保持独立绘制。
class FilmCardGlass extends StatelessWidget {
  const FilmCardGlass({
    super.key,
    required this.child,
    this.enabled = true,
    this.borderRadius = AppTheme.panelRadius,
  });

  final Widget child;
  final bool enabled;
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    final theme = Theme.of(context);
    final opacity = SkeletonRegion.surfaceContentOpacityOf(context);
    final tint = theme.colorScheme.surfaceContainerLow.withValues(
      alpha: .68 * (opacity ?? 1),
    );
    return _surface(
      tint,
      opacity == null
          ? child
          : SkeletonContentOpacity(opacity: opacity, child: child),
    );
  }

  Widget _surface(Color tint, Widget foreground) => Stack(
    fit: StackFit.passthrough,
    clipBehavior: Clip.none,
    children: [
      Positioned.fill(
        child: IgnorePointer(
          child: GlassSurface(
            level: GlassSurfaceLevel.raised,
            borderRadius: borderRadius,
            automaticBorder: false,
            showShadow: false,
            blur: true,
            blurSigma: GlassTokens.panelBlurSigma,
            color: tint,
            child: const SizedBox.expand(),
          ),
        ),
      ),
      foreground,
    ],
  );
}
