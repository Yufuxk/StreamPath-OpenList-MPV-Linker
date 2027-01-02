import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';

/// StreamPath 桌面按钮的常用视觉层级。
enum SPButtonKind { primary, secondary, tonal, subtle }

/// Windows Fluent 图标字形；Windows 10 使用 MDL2 回退。
class SPGlyph extends StatelessWidget {
  const SPGlyph(this.codePoint, {super.key, this.size = 20, this.color});

  final int codePoint;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Text(
      String.fromCharCode(codePoint),
      textScaler: TextScaler.noScaling,
      style: TextStyle(
        inherit: false,
        fontFamily: 'Segoe Fluent Icons',
        fontFamilyFallback: const ['Segoe MDL2 Assets'],
        fontSize: size,
        height: 1,
        color: color ?? Theme.of(context).colorScheme.onSurface,
      ),
    ),
  );
}

/// 统一按钮的尺寸、边界及鼠标和键盘状态。
class SPButton extends StatelessWidget {
  const SPButton({
    super.key,
    this.controlKey,
    required this.onPressed,
    required this.label,
    this.icon,
    this.kind = SPButtonKind.secondary,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    this.minimumHeight = AppTheme.controlHeight,
    this.borderRadius = AppTheme.controlRadius,
  }) : _dialogStyle = false,
       selected = null;

  const SPButton.dialog({
    super.key,
    this.controlKey,
    required this.onPressed,
    required this.label,
    this.icon,
    this.kind = SPButtonKind.secondary,
    this.minimumHeight = AppTheme.controlHeight,
    this.selected,
  }) : _dialogStyle = true,
       padding = _dialogPadding,
       borderRadius = AppTheme.controlRadius;

  static const _dialogPadding = EdgeInsets.symmetric(
    horizontal: 12,
    vertical: 7,
  );

  final Key? controlKey;
  final VoidCallback? onPressed;
  final Widget label;
  final Widget? icon;
  final SPButtonKind kind;
  final EdgeInsetsGeometry padding;
  final double minimumHeight;
  final BorderRadius borderRadius;
  final bool? selected;
  final bool _dialogStyle;

  static ButtonStyle dialogActionStyle(
    BuildContext context,
    SPButtonKind kind,
  ) => _buttonStyle(context, kind, dialog: true, padding: _dialogPadding);

  static ButtonStyle _buttonStyle(
    BuildContext context,
    SPButtonKind kind, {
    required bool dialog,
    required EdgeInsetsGeometry padding,
    double minimumHeight = AppTheme.controlHeight,
    BorderRadius borderRadius = AppTheme.controlRadius,
    bool selected = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final background = switch (kind) {
      SPButtonKind.primary => scheme.primary,
      SPButtonKind.secondary when selected => scheme.primary.withValues(
        alpha: 0.18,
      ),
      SPButtonKind.secondary when dialog => scheme.onSurface.withValues(
        alpha: 0.07,
      ),
      SPButtonKind.secondary => scheme.surfaceContainerHigh,
      SPButtonKind.tonal => scheme.primaryContainer,
      SPButtonKind.subtle => Colors.transparent,
    };
    final foreground = switch (kind) {
      SPButtonKind.primary => scheme.onPrimary,
      SPButtonKind.tonal => scheme.onPrimaryContainer,
      _ => scheme.onSurface,
    };
    final focusColor = dialog && kind == SPButtonKind.primary
        ? scheme.onPrimary
        : scheme.primary;
    Color stateBackground(Set<WidgetState> states) {
      if (states.contains(WidgetState.disabled)) {
        if (dialog && kind == SPButtonKind.subtle) {
          return Colors.transparent;
        }
        return scheme.onSurface.withValues(alpha: 0.06);
      }
      if (states.contains(WidgetState.pressed)) {
        return Color.alphaBlend(foreground.withValues(alpha: 0.16), background);
      }
      if (states.contains(WidgetState.hovered)) {
        return Color.alphaBlend(foreground.withValues(alpha: 0.08), background);
      }
      return background;
    }

    final foregroundColor = WidgetStateProperty.resolveWith<Color>(
      (states) => states.contains(WidgetState.disabled)
          ? scheme.onSurface.withValues(alpha: 0.38)
          : foreground,
    );
    return ButtonStyle(
      animationDuration: dialog && MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : AppTheme.hoverDuration,
      backgroundColor: WidgetStateProperty.resolveWith(stateBackground),
      foregroundColor: foregroundColor,
      iconColor: dialog ? foregroundColor : null,
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      splashFactory: NoSplash.splashFactory,
      elevation: const WidgetStatePropertyAll(0),
      side: WidgetStateProperty.resolveWith(
        (states) => BorderSide(
          color: states.contains(WidgetState.focused)
              ? focusColor
              : selected && !states.contains(WidgetState.disabled)
              ? scheme.primary.withValues(alpha: 0.72)
              : kind == SPButtonKind.secondary
              ? theme.glass.borderColor
              : Colors.transparent,
          width: states.contains(WidgetState.focused) ? 2 : 1,
        ),
      ),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: borderRadius),
      ),
      padding: WidgetStatePropertyAll(padding),
      minimumSize: WidgetStatePropertyAll(Size(0, minimumHeight)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = _buttonStyle(
      context,
      kind,
      dialog: _dialogStyle,
      padding: padding,
      minimumHeight: minimumHeight,
      borderRadius: borderRadius,
      selected: selected == true,
    );
    final child = icon == null
        ? label
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon!,
              const SizedBox(width: 8),
              if (_dialogStyle) Flexible(child: label) else label,
            ],
          );
    final button = switch (kind) {
      SPButtonKind.primary || SPButtonKind.tonal => FilledButton(
        key: controlKey,
        onPressed: onPressed,
        style: style,
        child: child,
      ),
      SPButtonKind.secondary => OutlinedButton(
        key: controlKey,
        onPressed: onPressed,
        style: style,
        child: child,
      ),
      SPButtonKind.subtle => TextButton(
        key: controlKey,
        onPressed: onPressed,
        style: style,
        child: child,
      ),
    };
    if (selected != null) {
      return MergeSemantics(
        child: Semantics(toggled: selected, child: button),
      );
    }
    return !_dialogStyle && kind == SPButtonKind.primary && onPressed != null
        ? DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: borderRadius,
              boxShadow: AppTheme.accentGlow(
                Theme.of(context).colorScheme.primary,
              ),
            ),
            child: button,
          )
        : button;
  }
}

/// 保留调用方布局，只统一列表与导航行的交互表面。
class SPTile extends StatelessWidget {
  const SPTile({
    super.key,
    required this.child,
    this.onTap,
    this.onSecondaryTapDown,
    this.selected = false,
    this.selectedColor,
    this.outlinedSelection = false,
    this.borderRadius = AppTheme.controlRadius,
  });

  final Widget child;
  final VoidCallback? onTap;
  final GestureTapDownCallback? onSecondaryTapDown;
  final bool selected;
  final Color? selectedColor;
  final bool outlinedSelection;
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final outlined = selected && outlinedSelection;
    return Ink(
      decoration: BoxDecoration(
        color: outlined
            ? scheme.primary.withValues(alpha: .08)
            : selected
            ? (selectedColor ?? scheme.primaryContainer)
            : Colors.transparent,
        border: outlined
            ? Border.all(
                color: AppTheme.accentForeground(scheme).withValues(alpha: .72),
              )
            : null,
        borderRadius: borderRadius,
      ),
      child: InkWell(
        onTap: onTap,
        onSecondaryTapDown: onSecondaryTapDown,
        splashFactory: NoSplash.splashFactory,
        hoverColor: theme.hoverColor,
        highlightColor: theme.highlightColor,
        focusColor: theme.focusColor,
        hoverDuration: AppTheme.hoverDuration,
        borderRadius: borderRadius,
        child: child,
      ),
    );
  }
}

/// 设置项开关沿用 Flutter 的表单语义，外观由主题统一控制。
class SPToggleTile extends SwitchListTile {
  const SPToggleTile({
    super.key,
    required super.value,
    required super.onChanged,
    super.title,
    super.subtitle,
    super.contentPadding,
  }) : super(dense: true);
}
