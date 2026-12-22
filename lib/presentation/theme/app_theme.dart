import 'package:flutter/material.dart';

import '../../data/models/appearance_config.dart';
import '../../data/models/accent_color_preset.dart';
import '../widgets/sp_back_icon.dart';
import 'glass_tokens.dart';
import 'page_transitions.dart';
import 'window_appearance_status.dart';
import 'accent_color_controller.dart';

/// StreamPath 的轻量桌面主题。
abstract final class AppTheme {
  static FontWeight fontWeight(BuildContext context, FontWeight base) =>
      _offsetFontWeight(
        base,
        Theme.of(context).extension<_InterfaceFontWeight>()?.offset ?? 0,
      );

  static FontWeight _offsetFontWeight(FontWeight base, int offset) =>
      FontWeight((base.value + offset * 100).clamp(100, 900));

  /// 固定主题基础色；系统强调色暂时不参与主题生成。
  static const Color _seedColor = Color(0xFF3B6FE8);
  static const defaultFontFamily = 'Segoe UI';
  static const controlRadius = BorderRadius.all(Radius.circular(10));
  static const panelRadius = BorderRadius.all(Radius.circular(16));
  static const pillRadius = BorderRadius.all(Radius.circular(999));
  static const workPosterRadius = BorderRadius.all(Radius.circular(17));
  static const stillRadius = BorderRadius.all(Radius.circular(18));
  static const entryRadius = BorderRadius.all(Radius.circular(12));
  static const dropdownBorderRadius = controlRadius;
  static const menuItemRadius = BorderRadius.all(Radius.circular(6));
  static const double controlHeight = 40;
  static const double controlGap = 12;
  static const double pageInset = 24;
  static const double controlBarMaxWidth = 1248;
  static const double videoCacheBlurSigma = 20;
  static const pagePadding = EdgeInsets.all(pageInset);
  static const hoverDuration = Duration(milliseconds: 200);
  static const darkTitleColor = Color(0xEBFFFFFF);
  static const darkBodyColor = Color(0xD9FFFFFF);
  static const darkSecondaryColor = Color(0x99FFFFFF);
  static const double posterHoverScale = 1.05;
  static const double posterHoverLift = 6;

  static Color cinematicSurface(ThemeData theme) =>
      theme.brightness == Brightness.dark
      ? GlassTokens.surfaceDark.withValues(alpha: .45)
      : theme.glass.raisedSurface;

  static Color scrollEdgeColor(ThemeData theme) =>
      theme.brightness == Brightness.dark
      ? const Color(0xFF0B0B0E)
      : theme.colorScheme.surface;

  static List<BoxShadow> accentGlow(Color accent) => [
    BoxShadow(
      color: accent.withValues(
        alpha: accent.toARGB32() == AccentColorPreset.white.argb ? .06 : .09,
      ),
      blurRadius: 8,
      spreadRadius: -3,
    ),
  ];

  /// 强调色用作文字、图标和细线时的颜色；实心底色继续使用 primary。
  /// 宝蓝在深色表面上只有 3.4:1，提亮后达到 7.3:1，其余预设本身已满足 4.5:1。
  static Color accentForeground(ColorScheme scheme) =>
      scheme.brightness == Brightness.dark &&
          scheme.primary == const Color(0xFF2563EB)
      ? const Color(0xFF7AA5FF)
      : scheme.primary;

  static double controlHeightFor(BuildContext context) =>
      (MediaQuery.textScalerOf(context).scale(14) * 20 / 14 + 20).clamp(
        controlHeight,
        double.infinity,
      );

  /// 各主页面共用影视库的紧凑控制栏材质。
  static ThemeData controlBarTheme(ThemeData theme) {
    final glass = theme.glass;
    final plainAcrylic =
        glass.material == GlassMaterial.acrylic && !glass.hasCustomBackground;
    return theme.copyWith(
      extensions: theme.extensions.values.map(
        (extension) => extension is GlassTokens
            ? extension.copyWith(
                chromeSurface:
                    extension.enabled && theme.brightness == Brightness.dark
                    ? (plainAcrylic
                              ? GlassTokens.controlBarAcrylic
                              : GlassTokens.controlBarDark)
                          .withValues(
                            alpha:
                                (plainAcrylic ? 0.10 : 0.25) +
                                ((extension.baseSurface.a - 0.22) / 0.5).clamp(
                                      0.0,
                                      1.0,
                                    ) *
                                    0.10,
                          )
                    : extension.raisedSurface,
              )
            : extension,
      ),
      textTheme: theme.textTheme.copyWith(
        bodySmall: theme.textTheme.bodySmall?.copyWith(
          fontSize: 13,
          height: 20 / 13,
        ),
      ),
      inputDecorationTheme: theme.inputDecorationTheme.copyWith(
        fillColor: theme.glass.enabled
            ? theme.glass.raisedSurface
            : theme.glass.contentSurface,
      ),
    );
  }

  static Color dropdownMenuColor(ThemeData theme) {
    final surface = theme.colorScheme.surfaceContainerLow;
    final glass = theme.glass;
    if (!glass.enabled) return surface.withValues(alpha: 1);
    return glass.modalSurface;
  }

  static ThemeData videoCachePanelTheme(ThemeData theme) {
    final glass = theme.glass;
    if (!glass.enabled || theme.brightness != Brightness.dark) return theme;
    final surface = glass.modalSurface.withValues(alpha: .65);
    return theme.copyWith(
      extensions: theme.extensions.values.map(
        (extension) => extension is GlassTokens
            ? extension.copyWith(
                raisedSurface: surface,
                modalSurface: surface,
                modalBlurSigma: videoCacheBlurSigma,
              )
            : extension,
      ),
      dialogTheme: theme.dialogTheme.copyWith(backgroundColor: surface),
    );
  }

  static ThemeData light({
    bool glass = false,
    double glassOpacity = AppearanceConfig.defaultGlassOpacity,
    WindowBackdropType windowBackdrop = WindowBackdropType.systemAcrylic,
    String? fontFamily,
    int fontWeightOffset = 0,
    int accentColor = defaultAccentColor,
  }) => _build(
    Brightness.light,
    glass: glass,
    glassOpacity: glassOpacity,
    windowBackdrop: windowBackdrop,
    fontFamily: fontFamily,
    fontWeightOffset: fontWeightOffset,
    accentColor: accentColor,
  );

  static ThemeData dark({
    bool glass = false,
    double glassOpacity = AppearanceConfig.defaultGlassOpacity,
    WindowBackdropType windowBackdrop = WindowBackdropType.systemAcrylic,
    String? fontFamily,
    int fontWeightOffset = 0,
    int accentColor = defaultAccentColor,
  }) => _build(
    Brightness.dark,
    glass: glass,
    glassOpacity: glassOpacity,
    windowBackdrop: windowBackdrop,
    fontFamily: fontFamily,
    fontWeightOffset: fontWeightOffset,
    accentColor: accentColor,
  );

  static ThemeData _build(
    Brightness brightness, {
    required bool glass,
    required double glassOpacity,
    required WindowBackdropType windowBackdrop,
    required String? fontFamily,
    required int fontWeightOffset,
    required int accentColor,
  }) {
    final isDark = brightness == Brightness.dark;
    final generated = ColorScheme.fromSeed(
      seedColor: _seedColor,
      brightness: brightness,
    );
    final accentScheme = AccentColorController.apply(
      generated,
      argb: accentColor,
      glass: glass,
    );
    final opaqueScheme = accentScheme.copyWith(
      secondary: isDark ? const Color(0xFF59C3BB) : const Color(0xFF237B75),
      onSecondary: isDark ? const Color(0xFF05201E) : const Color(0xFFFFFFFF),
      secondaryContainer: isDark
          ? const Color(0xFF123B38)
          : const Color(0xFFD0F1ED),
      onSecondaryContainer: isDark
          ? const Color(0xFFC6F0EC)
          : const Color(0xFF123733),
      tertiary: isDark ? const Color(0xFFE0B06C) : const Color(0xFF8C6326),
      onTertiary: isDark ? const Color(0xFF271704) : const Color(0xFFFFFFFF),
      tertiaryContainer: isDark
          ? const Color(0xFF453117)
          : const Color(0xFFF7E6C8),
      onTertiaryContainer: isDark
          ? const Color(0xFFFCE5BE)
          : const Color(0xFF3A290B),
      surface: isDark ? const Color(0xFF121922) : const Color(0xFFFFFFFF),
      onSurface: isDark ? const Color(0xFFE7EDF5) : const Color(0xFF17202C),
      onSurfaceVariant: isDark
          ? Colors.white.withValues(alpha: 0.55)
          : const Color(0xFF586576),
      surfaceContainerLowest: isDark
          ? const Color(0xFF0B1016)
          : const Color(0xFFF3F6FA),
      surfaceContainerLow: isDark
          ? const Color(0xFF161F29)
          : const Color(0xFFF7F9FC),
      surfaceContainer: isDark
          ? const Color(0xFF1A2530)
          : const Color(0xFFEEF2F7),
      surfaceContainerHigh: isDark
          ? const Color(0xFF202D3A)
          : const Color(0xFFE8EDF4),
      surfaceContainerHighest: isDark
          ? const Color(0xFF273544)
          : const Color(0xFFDFE6EF),
      outline: isDark ? const Color(0xFF708096) : const Color(0xFF738096),
      outlineVariant: isDark
          ? const Color(0xFF2B3949)
          : const Color(0xFFD8E0EA),
    );
    final glassSurfaceScheme = glass && isDark
        ? opaqueScheme.copyWith(
            surface: GlassTokens.surfaceDark,
            surfaceContainerLowest: const Color(0xFF0D131D),
            surfaceContainerLow: const Color(0xFF1B2430),
            surfaceContainer: const Color(0xFF202B38),
            surfaceContainerHigh: const Color(0xFF293544),
            surfaceContainerHighest: const Color(0xFF304052),
          )
        : opaqueScheme;
    final opacity = glassOpacity
        .clamp(
          AppearanceConfig.minGlassOpacity,
          AppearanceConfig.maxGlassOpacity,
        )
        .toDouble();
    final opacityProgress =
        (opacity - AppearanceConfig.minGlassOpacity) /
        (AppearanceConfig.maxGlassOpacity - AppearanceConfig.minGlassOpacity);
    // 先定义最终视觉层级，再反推覆盖层透明度，避免嵌套半透明表面趋同。
    final glassTokens = GlassTokens.fromScheme(
      glassSurfaceScheme,
      enabled: glass,
      opacityProgress: opacityProgress,
      material:
          windowBackdrop == WindowBackdropType.mica ||
              windowBackdrop == WindowBackdropType.tabbed
          ? GlassMaterial.mica
          : GlassMaterial.acrylic,
    );
    final scheme = glass
        ? glassSurfaceScheme.copyWith(
            surface: glassTokens.raisedSurface,
            surfaceContainerLowest: glassTokens.baseSurface,
            surfaceContainerLow: glassTokens.contentSurface,
            surfaceContainer: glassTokens.contentSurface,
            surfaceContainerHigh: glassTokens.raisedSurface,
            surfaceContainerHighest: glassTokens.floatingSurface,
          )
        : opaqueScheme;
    final interfaceFont = fontFamily ?? defaultFontFamily;
    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: interfaceFont,
      visualDensity: VisualDensity.standard,
      splashFactory: NoSplash.splashFactory,
      extensions: [glassTokens, _InterfaceFontWeight(fontWeightOffset)],
    );
    final titleColor = isDark ? darkTitleColor : scheme.onSurface;
    final bodyColor = isDark ? darkBodyColor : scheme.onSurface;
    final description = scheme.onSurfaceVariant;
    FontWeight weight(FontWeight original) =>
        _offsetFontWeight(original, fontWeightOffset);
    TextStyle? display(TextStyle? style) => style?.copyWith(
      color: titleColor,
      fontWeight: fontWeightOffset == 0
          ? null
          : weight(style.fontWeight ?? FontWeight.normal),
    );
    final desktopTextTheme = base.textTheme.copyWith(
      displayLarge: display(base.textTheme.displayLarge),
      displayMedium: display(base.textTheme.displayMedium),
      displaySmall: display(base.textTheme.displaySmall),
      headlineLarge: base.textTheme.headlineLarge?.copyWith(
        color: titleColor,
        fontWeight: weight(FontWeight.w600),
      ),
      headlineMedium: base.textTheme.headlineMedium?.copyWith(
        color: titleColor,
        fontWeight: weight(FontWeight.w600),
      ),
      headlineSmall: base.textTheme.headlineSmall?.copyWith(
        color: titleColor,
        fontWeight: weight(FontWeight.w600),
      ),
      bodyLarge: base.textTheme.bodyLarge?.copyWith(
        color: bodyColor,
        fontWeight: weight(FontWeight.w500),
        fontSize: 14,
        height: 20 / 14,
      ),
      titleLarge: base.textTheme.titleLarge?.copyWith(
        color: titleColor,
        fontSize: 24,
        height: 32 / 24,
        fontWeight: weight(FontWeight.w600),
      ),
      titleMedium: base.textTheme.titleMedium?.copyWith(
        color: titleColor,
        fontSize: 18,
        height: 24 / 18,
        fontWeight: weight(FontWeight.w600),
      ),
      titleSmall: base.textTheme.titleSmall?.copyWith(
        color: titleColor,
        fontSize: 14,
        height: 20 / 14,
        fontWeight: weight(FontWeight.w600),
      ),
      bodyMedium: base.textTheme.bodyMedium?.copyWith(
        color: bodyColor,
        fontSize: 14,
        height: 20 / 14,
        fontWeight: weight(FontWeight.w500),
      ),
      bodySmall: base.textTheme.bodySmall?.copyWith(
        color: description,
        fontSize: 12,
        height: 16 / 12,
        fontWeight: weight(FontWeight.w400),
      ),
      labelLarge: base.textTheme.labelLarge?.copyWith(
        color: bodyColor,
        fontWeight: weight(FontWeight.w500),
      ),
      labelMedium: base.textTheme.labelMedium?.copyWith(
        color: bodyColor,
        fontWeight: weight(FontWeight.w500),
      ),
      labelSmall: base.textTheme.labelSmall?.copyWith(
        color: description,
        fontWeight: weight(FontWeight.w400),
      ),
    );
    final controlBorder = OutlineInputBorder(
      borderRadius: controlRadius,
      borderSide: BorderSide(color: glassTokens.borderColor),
    );

    return base.copyWith(
      actionIconTheme: ActionIconThemeData(
        backButtonIconBuilder: (_) => const SPBackIcon(),
      ),
      textTheme: desktopTextTheme,
      scaffoldBackgroundColor: glassTokens.baseSurface,
      canvasColor: scheme.surface,
      hoverColor: (isDark ? Colors.white : scheme.onSurface).withValues(
        alpha: 0.04,
      ),
      focusColor: scheme.primary.withValues(alpha: isDark ? 0.14 : 0.10),
      highlightColor: scheme.primary.withValues(alpha: isDark ? 0.10 : 0.07),
      splashColor: Colors.transparent,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {TargetPlatform.windows: StreamPathPageTransitionsBuilder()},
      ),
      appBarTheme: AppBarThemeData(
        backgroundColor: glassTokens.chromeSurface,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        toolbarHeight: 64,
        titleSpacing: pageInset,
        // 40px 命中区内的 20px 图标自带 10px 留白，补足后图标右缘落在 24px 边线。
        actionsPadding: const EdgeInsetsDirectional.only(
          end: pageInset - (controlHeight - 20) / 2,
        ),
        shape: Border(bottom: BorderSide(color: glassTokens.dividerColor)),
        titleTextStyle: desktopTextTheme.titleLarge?.copyWith(
          color: titleColor,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        color: glassTokens.raisedSurface,
        surfaceTintColor: Colors.transparent,
        shadowColor: glassTokens.shadowColor,
        elevation: glass ? 2 : 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: panelRadius,
          side: BorderSide(color: glassTokens.panelBorderColor),
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        isDense: true,
        filled: true,
        fillColor: glass
            ? glassTokens.raisedSurface
            : glassTokens.contentSurface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        constraints: const BoxConstraints(minHeight: controlHeight),
        prefixIconConstraints: const BoxConstraints(
          minWidth: 40,
          minHeight: 40,
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 40,
          minHeight: 40,
        ),
        hintStyle: desktopTextTheme.bodyMedium?.copyWith(color: description),
        labelStyle: desktopTextTheme.bodyMedium,
        helperStyle: desktopTextTheme.bodySmall,
        border: controlBorder,
        enabledBorder: controlBorder,
        disabledBorder: controlBorder,
        focusedBorder: controlBorder.copyWith(
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
        errorBorder: controlBorder.copyWith(
          borderSide: BorderSide(color: scheme.error),
        ),
        focusedErrorBorder: controlBorder.copyWith(
          borderSide: BorderSide(color: scheme.error, width: 1.5),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style:
            SegmentedButton.styleFrom(
              foregroundColor: scheme.onSurface,
              selectedBackgroundColor: scheme.primary,
              selectedForegroundColor: scheme.onPrimary,
            ).copyWith(
              side: WidgetStateProperty.resolveWith(
                (states) => BorderSide(
                  color: states.contains(WidgetState.selected) && glass
                      ? scheme.primary.withValues(alpha: 0.34)
                      : glassTokens.borderColor,
                ),
              ),
            ),
      ),
      listTileTheme: const ListTileThemeData(
        shape: RoundedRectangleBorder(borderRadius: controlRadius),
        contentPadding: EdgeInsets.symmetric(horizontal: 12),
      ),
      switchTheme: SwitchThemeData(
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        splashRadius: 0,
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.onPrimary
              : scheme.onSurfaceVariant,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? scheme.primary
              : scheme.surfaceContainerHighest,
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? Colors.transparent
              : scheme.outlineVariant,
        ),
        trackOutlineWidth: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? 0 : 1,
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        // 白色强调色的 primary 与 primaryContainer 明度接近，轨道改用中性色保证可读。
        linearTrackColor: accentColor == AccentColorPreset.white.argb
            ? (isDark ? const Color(0xFF3A404A) : const Color(0xFFC6CCD5))
            : scheme.primaryContainer,
        circularTrackColor: accentColor == AccentColorPreset.white.argb
            ? (isDark ? const Color(0xFF3A404A) : const Color(0xFFC6CCD5))
            : scheme.primaryContainer,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style:
            FilledButton.styleFrom(
              shadowColor: scheme.primary.withValues(
                alpha: accentColor == AccentColorPreset.white.argb
                    ? 0.05
                    : 0.08,
              ),
              minimumSize: const Size(0, controlHeight),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: const RoundedRectangleBorder(borderRadius: controlRadius),
            ).copyWith(
              elevation: WidgetStateProperty.resolveWith(
                (states) =>
                    states.contains(WidgetState.disabled) ||
                        states.contains(WidgetState.pressed)
                    ? 0
                    : 1,
              ),
            ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: scheme.onSurface,
          minimumSize: const Size(0, controlHeight),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          side: BorderSide(color: glassTokens.borderColor),
          shape: const RoundedRectangleBorder(borderRadius: controlRadius),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: accentForeground(scheme),
          shape: const RoundedRectangleBorder(borderRadius: controlRadius),
          minimumSize: const Size(0, controlHeight),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: accentForeground(scheme),
        indicatorColor: accentForeground(scheme),
      ),
      iconButtonTheme: IconButtonThemeData(
        style:
            IconButton.styleFrom(
              iconSize: 20,
              minimumSize: const Size.square(controlHeight),
              shape: const RoundedRectangleBorder(borderRadius: controlRadius),
            ).copyWith(
              animationDuration: hoverDuration,
              foregroundColor: WidgetStateProperty.resolveWith(
                (states) => states.contains(WidgetState.disabled)
                    ? scheme.onSurface.withValues(alpha: 0.38)
                    : scheme.onSurface.withValues(
                        alpha:
                            states.contains(WidgetState.hovered) ||
                                states.contains(WidgetState.focused)
                            ? 1
                            : 0.6,
                      ),
              ),
            ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: glass ? Colors.transparent : glassTokens.floatingSurface,
        surfaceTintColor: Colors.transparent,
        shadowColor: glassTokens.shadowColor,
        elevation: glass ? 6 : 4,
        shape: RoundedRectangleBorder(
          borderRadius: controlRadius,
          side: BorderSide(color: glassTokens.borderColor),
        ),
      ),
      scrollbarTheme: ScrollbarThemeData(
        interactive: true,
        radius: const Radius.circular(999),
        thickness: const WidgetStatePropertyAll(6),
        trackColor: const WidgetStatePropertyAll(Colors.transparent),
        trackBorderColor: const WidgetStatePropertyAll(Colors.transparent),
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => scheme.onSurface.withValues(
            alpha:
                states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.dragged)
                ? 0.30
                : 0.15,
          ),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: glassTokens.dividerColor,
        thickness: 1,
        space: 1,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: glassTokens.modalSurface,
        surfaceTintColor: Colors.transparent,
        shadowColor: glassTokens.modalShadowColor,
        elevation: glass ? glassTokens.modalElevation : 6,
        titleTextStyle: desktopTextTheme.titleLarge?.copyWith(
          fontSize: 20,
          height: 28 / 20,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: panelRadius,
          side: BorderSide(color: glassTokens.modalBorderColor),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: glass
            ? opaqueScheme.surfaceContainerHigh.withValues(
                alpha: isDark ? 0.94 : 0.96,
              )
            : scheme.surfaceContainerHigh,
        contentTextStyle: TextStyle(
          color: scheme.onSurface,
          fontFamily: interfaceFont,
          fontWeight: fontWeightOffset == 0 ? null : weight(FontWeight.normal),
        ),
        elevation: glass ? 8 : 2,
        shape: RoundedRectangleBorder(
          borderRadius: controlRadius,
          side: BorderSide(
            color: glass
                ? glassTokens.borderColor.withValues(alpha: 0.26)
                : scheme.outlineVariant,
          ),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 450),
        constraints: const BoxConstraints(minHeight: 30),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: glass
              ? opaqueScheme.surfaceContainerHigh.withValues(
                  alpha: isDark ? 0.94 : 0.96,
                )
              : scheme.surfaceContainerHigh,
          borderRadius: controlRadius,
          border: Border.all(color: glassTokens.borderColor),
          boxShadow: [
            BoxShadow(
              color: glassTokens.modalShadowColor,
              blurRadius: 12,
              spreadRadius: -4,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        textStyle: desktopTextTheme.bodySmall?.copyWith(
          color: scheme.onSurface,
          fontWeight: weight(FontWeight.w500),
          height: 1.4,
        ),
      ),
    );
  }
}

class _InterfaceFontWeight extends ThemeExtension<_InterfaceFontWeight> {
  const _InterfaceFontWeight(this.offset);

  final int offset;

  @override
  _InterfaceFontWeight copyWith({int? offset}) =>
      _InterfaceFontWeight(offset ?? this.offset);

  @override
  _InterfaceFontWeight lerp(_InterfaceFontWeight? other, double t) =>
      other == null
      ? this
      : _InterfaceFontWeight((offset + (other.offset - offset) * t).round());
}
