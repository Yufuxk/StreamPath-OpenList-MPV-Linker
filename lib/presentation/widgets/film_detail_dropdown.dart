import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import 'film_detail_buttons.dart';
import 'skeleton_scope.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';

/// 详情页下拉框的两种外形，分别对齐所在行的相邻控件。
enum FilmDetailDropdownShape {
  /// 36 高胶囊，对齐「剧集列表」的季切换控件。
  pill,

  /// 44 高圆角矩形，对齐「播放 / 收藏」按钮。
  action,
}

/// 详情页下拉选项；[count] 不为空时在菜单右侧显示数量。
@immutable
class FilmDetailDropdownOption<T> {
  const FilmDetailDropdownOption({
    required this.value,
    required this.label,
    this.count,
    this.enabled = true,
  });

  final T value;
  final String label;
  final int? count;
  final bool enabled;

  String get summary => count == null ? label : '$label ($count)';
}

/// 影片详情页专用下拉框：自带深色底，不依赖背景图亮度。
///
/// 只负责外观，弹出、键盘和表单状态仍由 [SPDropdownButtonFormField] 处理。
class FilmDetailDropdown<T> extends StatefulWidget {
  const FilmDetailDropdown({
    super.key,
    this.fieldKey,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.shape = FilmDetailDropdownShape.pill,
    this.width = 240,
    this.tooltip,
  });

  /// 传给内部表单字段，供外部回滚选中值。
  final Key? fieldKey;
  final String label;
  final T value;
  final List<FilmDetailDropdownOption<T>> options;
  final ValueChanged<T?>? onChanged;
  final FilmDetailDropdownShape shape;
  final double width;
  final String? tooltip;

  @override
  State<FilmDetailDropdown<T>> createState() => _FilmDetailDropdownState<T>();
}

class _FilmDetailDropdownState<T> extends State<FilmDetailDropdown<T>> {
  static const _duration = Duration(milliseconds: 160);
  static const _selectedGap = 10.0;
  final _focusNode = FocusNode(debugLabel: 'FilmDetailDropdown');
  bool _hovered = false, _open = false, _openedByPointer = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_focusChanged);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_focusChanged);
    _focusNode.dispose();
    super.dispose();
  }

  void _focusChanged() {
    if (mounted) setState(() {});
  }

  void _menuClosed() {
    // 鼠标操作后不残留焦点描边；键盘操作则保留焦点。
    if (_openedByPointer) _focusNode.unfocus();
    _openedByPointer = false;
    setState(() => _open = false);
  }

  /// 只在本组件范围内调整菜单材质，不影响其他页面的公共菜单。
  ThemeData _menuTheme(ThemeData theme) {
    final dark = theme.brightness == Brightness.dark;
    final tint = theme.colorScheme.onSurface;
    final glass = theme.glass;
    return theme.copyWith(
      extensions: theme.extensions.values.map(
        (extension) => extension is GlassTokens
            ? glass.copyWith(
                modalSurface: dark
                    ? const Color(0xF214171E)
                    : theme.colorScheme.surface.withValues(alpha: .96),
                modalBorderColor: tint.withValues(alpha: .14),
                modalBlurSigma: 20,
              )
            : extension,
      ),
      highlightColor: tint.withValues(alpha: .10),
      hoverColor: tint.withValues(alpha: .07),
      splashColor: Colors.transparent,
    );
  }

  DropdownMenuItem<T> _menuItem(
    FilmDetailDropdownOption<T> option,
    ColorScheme scheme,
  ) {
    final selected = option.value == widget.value;
    return DropdownMenuItem<T>(
      value: option.value,
      enabled: option.enabled,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: selected
                ? Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Icon(
                      SPIcons.checkmark,
                      size: 13,
                      color: scheme.onSurface,
                    ),
                  )
                : null,
          ),
          Expanded(
            child: Tooltip(
              message: option.label,
              waitDuration: const Duration(milliseconds: 600),
              child: Text(
                option.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: scheme.onSurface,
                  fontWeight: AppTheme.fontWeight(
                    context,
                    selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
          if (option.count != null) ...[
            const SizedBox(width: 12),
            Text(
              '${option.count}',
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurface.withValues(alpha: .62),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _selectedContent(
    FilmDetailDropdownOption<T> option,
    Color foreground,
    double fontSize,
  ) => Row(
    children: [
      Text(
        widget.label,
        maxLines: 1,
        style: TextStyle(
          fontSize: fontSize,
          color: foreground.withValues(alpha: .72),
          fontWeight: AppTheme.fontWeight(context, FontWeight.w500),
        ),
      ),
      const SizedBox(width: _selectedGap),
      Expanded(
        child: Text(
          option.summary,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: TextStyle(
            fontSize: fontSize,
            color: foreground,
            fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
          ),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final pill = widget.shape == FilmDetailDropdownShape.pill;
    final enabled = widget.onChanged != null && widget.options.isNotEmpty;
    final active = _open || _focusNode.hasFocus;
    final fontSize = pill ? 12.0 : 14.0;
    // 胶囊固定使用深色底白字。
    final foreground = pill ? Colors.white : scheme.onSurface;
    final base = pill
        ? Colors.black.withValues(alpha: .6)
        : scheme.onSurface.withValues(alpha: .08);
    final fill = enabled && (_hovered || _open)
        ? Color.alphaBlend(foreground.withValues(alpha: .08), base)
        : base;
    final borderAlpha = active
        ? .46
        : _hovered && enabled
        ? .28
        : pill
        ? .15
        : .16;
    final radius = pill
        ? AppTheme.pillRadius
        : const BorderRadius.all(Radius.circular(8));
    final scaledFontSize = MediaQuery.textScalerOf(context).scale(fontSize);
    final height = pill
        ? (scaledFontSize + 18 > 36 ? scaledFontSize + 18 : 36.0)
        : (scaledFontSize * 1.5 + 16 > 44 ? scaledFontSize * 1.5 + 16 : 44.0);
    final fieldStyle = theme.textTheme.bodyMedium!.copyWith(
      fontSize: fontSize,
      color: foreground,
    );
    final selectedOption = widget.options
        .where((option) => option.value == widget.value)
        .firstOrNull;
    double textWidth(String text, TextStyle style) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    final contentWidth =
        (pill ? 14.0 : 16.0) * 2 +
        18.0 +
        textWidth(
          widget.label,
          fieldStyle.copyWith(
            color: foreground.withValues(alpha: .72),
            fontWeight: AppTheme.fontWeight(context, FontWeight.w500),
          ),
        ) +
        _selectedGap +
        (selectedOption == null
            ? 0.0
            : textWidth(
                selectedOption.summary,
                fieldStyle.copyWith(
                  fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
                ),
              )) +
        12.0;
    final desiredWidth = contentWidth.ceilToDouble();
    final fieldWidth = desiredWidth < widget.width
        ? desiredWidth
        : widget.width;

    Widget result = Theme(
      data: _menuTheme(theme),
      child: SPDropdownButtonFormField<T>(
        key: widget.fieldKey,
        initialValue: widget.value,
        focusNode: _focusNode,
        isExpanded: true,
        expands: true,
        padding: pill ? null : const EdgeInsets.only(top: 4),
        itemHeight: 40,
        menuMaxHeight: 360,
        menuGap: 6,
        borderRadius: radius,
        // 从主题取样式，保留用户设置的字体。
        style: fieldStyle,
        decoration: InputDecoration(
          filled: false,
          constraints: const BoxConstraints(),
          contentPadding: EdgeInsets.symmetric(horizontal: pill ? 14 : 16),
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          disabledBorder: InputBorder.none,
        ),
        icon: AnimatedRotation(
          turns: _open ? .5 : 0,
          duration: _duration,
          curve: Curves.easeOutCubic,
          child: Icon(
            SPIcons.chevronDown,
            size: 10,
            color: foreground.withValues(alpha: .72),
          ),
        ),
        selectedItemBuilder: (_) => [
          for (final option in widget.options)
            _selectedContent(option, foreground, fontSize),
        ],
        items: [for (final option in widget.options) _menuItem(option, scheme)],
        onTap: () => setState(() => _open = true),
        onMenuClosed: _menuClosed,
        onChanged: widget.onChanged,
      ),
    );

    if (pill) {
      final opacity = SkeletonRegion.surfaceContentOpacityOf(context) ?? 1;
      result = AnimatedContainer(
        duration: _duration,
        curve: Curves.easeOutCubic,
        width: fieldWidth,
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: SkeletonContentOpacity(
                  opacity: opacity,
                  child: AnimatedContainer(
                    duration: _duration,
                    curve: Curves.easeOutCubic,
                    color: fill,
                    child: Material(
                      type: MaterialType.transparency,
                      child: result,
                    ),
                  ),
                ),
              ),
            ),
            IgnorePointer(
              child: SkeletonContentOpacity(
                opacity: opacity,
                child: AnimatedContainer(
                  duration: _duration,
                  curve: Curves.easeOutCubic,
                  // 描边独立于圆角裁剪，保留完整的圆弧边缘。
                  decoration: BoxDecoration(
                    borderRadius: radius,
                    border: Border.all(
                      color: foreground.withValues(alpha: borderAlpha),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    } else {
      // 与收藏按钮共用底色、描边和阴影，但关闭背景模糊以保持转场稳定。
      result = AnimatedContainer(
        duration: _duration,
        curve: Curves.easeOutCubic,
        width: fieldWidth,
        height: height,
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(color: foreground.withValues(alpha: borderAlpha)),
        ),
        child: FilmDetailActionSurface(
          blur: false,
          child: AnimatedContainer(
            duration: _duration,
            curve: Curves.easeOutCubic,
            color: fill,
            // 水波纹画在自带底色之上，否则会被底色盖住。
            child: Material(type: MaterialType.transparency, child: result),
          ),
        ),
      );
    }

    result = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) => _openedByPointer = true,
        child: enabled ? result : Opacity(opacity: .55, child: result),
      ),
    );
    return widget.tooltip == null
        ? result
        : Tooltip(
            message: widget.tooltip!,
            waitDuration: const Duration(milliseconds: 600),
            child: result,
          );
  }
}
