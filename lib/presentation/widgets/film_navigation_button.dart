import 'package:flutter/material.dart';

import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import 'film_detail_buttons.dart';
import 'sp_back_icon.dart';

class FilmNavigationBackButton extends StatelessWidget {
  const FilmNavigationBackButton({
    super.key,
    required this.onPressed,
    this.tooltip = '返回',
  });

  final VoidCallback onPressed;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final message = context.l10n.text(tooltip);
    final surfaceStyle = FilmDetailActionButton.styleOf(context);
    return SizedBox.square(
      dimension: AppTheme.controlHeight,
      child: FilmDetailActionSurface(
        radius: AppTheme.controlRadius.topLeft.x,
        child: IconButton(
          onPressed: onPressed,
          tooltip: message,
          iconSize: 22,
          style: ButtonStyle(
            backgroundColor: surfaceStyle.backgroundColor,
            foregroundColor: surfaceStyle.foregroundColor,
            side: surfaceStyle.side,
            shape: const WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: AppTheme.controlRadius),
            ),
          ),
          icon: const SPBackIcon(),
        ),
      ),
    );
  }
}

class FilmShowAllButton extends StatelessWidget {
  const FilmShowAllButton({
    super.key,
    required this.onPressed,
    this.label = '查看全部',
    this.subdued = false,
  });
  final String label;

  final VoidCallback onPressed;
  final bool subdued;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final idleColor = subdued
        ? scheme.onSurfaceVariant.withValues(
            alpha: scheme.onSurfaceVariant.a * .88,
          )
        : scheme.onSurfaceVariant;
    final foreground = WidgetStateProperty.resolveWith<Color>((states) {
      final active =
          states.contains(WidgetState.hovered) ||
          states.contains(WidgetState.pressed) ||
          states.contains(WidgetState.focused);
      return active ? scheme.onSurface : idleColor;
    });
    return TextButton(
      onPressed: onPressed,
      style: ButtonStyle(foregroundColor: foreground, iconColor: foreground),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: AppText(label)),
          const SizedBox(width: 4),
          const RotatedBox(
            quarterTurns: 2,
            child: SizedBox.square(dimension: 12, child: SPBackIcon()),
          ),
        ],
      ),
    );
  }
}
