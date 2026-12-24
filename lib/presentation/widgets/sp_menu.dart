import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import 'directory_scroll_view.dart';
import 'sp_icons.dart';

/// 菜单图标与文字共用行间距，并跟随条目的禁用文字颜色。
class SPMenuItemContent extends StatelessWidget {
  const SPMenuItemContent({super.key, required this.icon, required this.child});

  final IconData icon;
  final Widget child;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 18, color: DefaultTextStyle.of(context).style.color),
      const SizedBox(width: 12),
      Flexible(child: child),
    ],
  );
}

/// 菜单整体复用对话框材质，背景模糊只施加一次。
class SPMenuSurface extends StatelessWidget {
  const SPMenuSurface({
    super.key,
    required this.child,
    this.radius = AppTheme.dropdownBorderRadius,
    this.borderColor,
  });
  final Widget child;
  final BorderRadius radius;
  final Color? borderColor;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final glass = theme.glass;
    final outline = borderColor;
    final surface = Material(
      color: glass.enabled
          ? glass.modalSurface
          : AppTheme.dropdownMenuColor(theme),
      surfaceTintColor: Colors.transparent,
      elevation: glass.enabled ? glass.modalElevation : 4,
      shadowColor: glass.modalShadowColor,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: outline != null
            ? BorderSide.none
            : BorderSide(
                color: glass.enabled
                    ? glass.modalBorderColor
                    : theme.colorScheme.outlineVariant,
              ),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
    final material = glass.enabled
        ? ClipRRect(
            borderRadius: radius,
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(
                sigmaX: glass.modalBlurSigma,
                sigmaY: glass.modalBlurSigma,
              ),
              child: surface,
            ),
          )
        : surface;
    if (outline == null) return material;
    // 焦点描边独立绘制，避免圆角二次裁剪削弱抗锯齿覆盖。
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: outline, width: 1.25),
      ),
      child: material,
    );
  }
}

/// 当前菜单的全局锚点，用于关联触发控件的悬停状态。
final spMenuAnchor = ValueNotifier<Offset?>(null);

Future<T?> showSPMenu<T>({
  required BuildContext context,
  required RelativeRect position,
  required List<PopupMenuEntry<T>> items,
  T? initialValue,
  Set<T> selectedValues = const {},
  bool useRootNavigator = false,
  BoxConstraints? constraints,
  bool? requestFocus,
  Color? color,
  ShapeBorder? shape,
}) async {
  final overlay =
      Navigator.of(
            context,
            rootNavigator: useRootNavigator,
          ).overlay!.context.findRenderObject()!
          as RenderBox;
  final anchor = overlay.localToGlobal(Offset(position.left, position.top));
  spMenuAnchor.value = anchor;
  try {
    return await showMenu<T>(
      context: context,
      position: position,
      useRootNavigator: useRootNavigator,
      constraints: constraints,
      requestFocus: requestFocus,
      color: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shadowColor: Colors.transparent,
      shape:
          shape ??
          const RoundedRectangleBorder(
            borderRadius: AppTheme.dropdownBorderRadius,
          ),
      clipBehavior: Clip.antiAlias,
      menuPadding: EdgeInsets.zero,
      items: [
        _SPMenuPanel<T>(
          items,
          selectedValues: {?initialValue, ...selectedValues},
          maxHeight: math.min(
            constraints?.maxHeight ?? double.infinity,
            MediaQuery.sizeOf(context).height -
                MediaQuery.paddingOf(context).vertical -
                32,
          ),
        ),
      ],
    );
  } finally {
    if (identical(spMenuAnchor.value, anchor)) spMenuAnchor.value = null;
  }
}

class _SPMenuPanel<T> extends PopupMenuEntry<T> {
  const _SPMenuPanel(
    this.items, {
    required this.selectedValues,
    required this.maxHeight,
  });
  final List<PopupMenuEntry<T>> items;
  final Set<T> selectedValues;
  final double maxHeight;
  @override
  double get height => items.fold(10, (height, entry) => height + entry.height);
  @override
  bool represents(T? value) => false;
  @override
  State<_SPMenuPanel<T>> createState() => _SPMenuPanelState<T>();
}

class _SPMenuPanelState<T> extends State<_SPMenuPanel<T>> {
  @override
  Widget build(BuildContext context) => SPMenuSurface(
    child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: DirectoryScrollView(
        builder: (controller) => SingleChildScrollView(
          controller: controller,
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final entry in widget.items)
                if (entry is PopupMenuDivider)
                  entry
                else
                  // 悬停、按下与选中共用内缩圆角底，和菜单 10px 外圆角同心。
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: Material(
                      color: widget.selectedValues.any(entry.represents)
                          ? Theme.of(context).highlightColor
                          : Colors.transparent,
                      borderRadius: AppTheme.menuItemRadius,
                      clipBehavior: Clip.antiAlias,
                      child: entry,
                    ),
                  ),
            ],
          ),
        ),
      ),
    ),
  );
}

class SPPopupMenuButton<T> extends StatelessWidget {
  const SPPopupMenuButton({
    super.key,
    required this.itemBuilder,
    this.tooltip,
    this.icon,
    this.initialValue,
    this.selectedValues = const {},
    this.onSelected,
    this.isSelected,
    this.onMenuVisibilityChanged,
    this.offset = Offset.zero,
  });
  final PopupMenuItemBuilder<T> itemBuilder;
  final String? tooltip;
  final Widget? icon;
  final T? initialValue;
  final Set<T> selectedValues;
  final PopupMenuItemSelected<T>? onSelected;
  final bool? isSelected;
  final ValueChanged<bool>? onMenuVisibilityChanged;
  final Offset offset;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip ?? MaterialLocalizations.of(context).showMenuTooltip,
    icon: icon ?? const Icon(SPIcons.more),
    isSelected: isSelected,
    onPressed: () async {
      final box = context.findRenderObject()! as RenderBox;
      final overlay =
          Navigator.of(context).overlay!.context.findRenderObject()!
              as RenderBox;
      final position = RelativeRect.fromRect(
        Rect.fromPoints(
          box.localToGlobal(Offset.zero, ancestor: overlay),
          box.localToGlobal(
            box.size.bottomRight(Offset.zero),
            ancestor: overlay,
          ),
        ).shift(offset),
        Offset.zero & overlay.size,
      );
      onMenuVisibilityChanged?.call(true);
      T? value;
      try {
        value = await showSPMenu<T>(
          context: context,
          position: position,
          items: itemBuilder(context),
          initialValue: initialValue,
          selectedValues: selectedValues,
        );
      } finally {
        if (context.mounted) onMenuVisibilityChanged?.call(false);
      }
      if (context.mounted && value != null) onSelected?.call(value);
    },
  );
}

Widget buildSPTextSelectionMenu(
  BuildContext context,
  EditableTextState state,
) => buildSPSelectionToolbar(
  context,
  state.contextMenuAnchors,
  state.contextMenuButtonItems,
);

Widget buildSPSelectionToolbar(
  BuildContext context,
  TextSelectionToolbarAnchors anchors,
  List<ContextMenuButtonItem> items,
) {
  if (Theme.of(context).platform != TargetPlatform.windows) {
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: anchors,
      buttonItems: items,
    );
  }
  const edge = 8.0;
  final top = MediaQuery.paddingOf(context).top + edge;
  return Padding(
    padding: EdgeInsets.fromLTRB(edge, top, edge, edge),
    child: CustomSingleChildLayout(
      delegate: DesktopTextSelectionToolbarLayoutDelegate(
        anchor: anchors.primaryAnchor - Offset(edge, top),
      ),
      child: SizedBox(
        width: 222,
        child: SPMenuSurface(
          radius: const BorderRadius.all(Radius.circular(8)),
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final item in items)
                  TextButton(
                    onPressed: item.onPressed,
                    style: TextButton.styleFrom(
                      alignment: AlignmentDirectional.centerStart,
                      foregroundColor: Theme.of(context).colorScheme.onSurface,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      shape: const RoundedRectangleBorder(),
                    ),
                    child: SPMenuItemContent(
                      icon: switch (item.type) {
                        ContextMenuButtonType.cut => SPIcons.cut,
                        ContextMenuButtonType.copy => SPIcons.copy,
                        ContextMenuButtonType.paste => SPIcons.paste,
                        ContextMenuButtonType.selectAll => SPIcons.checklist,
                        ContextMenuButtonType.delete => SPIcons.delete,
                        ContextMenuButtonType.lookUp ||
                        ContextMenuButtonType.searchWeb => SPIcons.search,
                        ContextMenuButtonType.share => SPIcons.link,
                        ContextMenuButtonType.liveTextInput => SPIcons.edit,
                        ContextMenuButtonType.custom => SPIcons.history,
                      },
                      child: Text(
                        AdaptiveTextSelectionToolbar.getButtonLabel(
                          context,
                          item,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// 表单字段和弹出选项共用整块菜单，不使用旧透明下拉路由。
class SPDropdownButtonFormField<T> extends FormField<T> {
  SPDropdownButtonFormField({
    super.key,
    required this.items,
    super.initialValue,
    required this.onChanged,
    this.decoration,
    this.dropdownColor,
    this.borderRadius,
    this.isExpanded = false,
    this.isDense = true,
    this.hint,
    this.disabledHint,
    super.validator,
    super.onSaved,
    this.style,
    this.icon,
    this.menuIcon,
    this.menuMaxHeight,
    this.menuMinWidth,
    this.menuGap = 0,
    this.focusNode,
    this.autofocus = false,
    this.onTap,
    this.onMenuClosed,
    this.itemHeight = kMinInteractiveDimension,
    super.autovalidateMode,
    this.selectedItemBuilder,
    this.padding,
    this.expands = false,
  }) : super(
         enabled: onChanged != null && (items?.isNotEmpty ?? false),
         builder: (state) => _SPDropdownField<T>(state: state),
       );
  final List<DropdownMenuItem<T>>? items;
  final ValueChanged<T?>? onChanged;
  final InputDecoration? decoration;
  final Color? dropdownColor;
  final BorderRadius? borderRadius;
  final bool isExpanded, isDense, autofocus;
  final IconData? menuIcon;
  final Widget? hint, disabledHint, icon;
  final TextStyle? style;
  final double? menuMaxHeight, menuMinWidth, itemHeight;

  /// 字段与菜单之间的垂直间距，默认紧贴。
  final double menuGap;
  final FocusNode? focusNode;
  final VoidCallback? onTap, onMenuClosed;
  final DropdownButtonBuilder? selectedItemBuilder;
  final EdgeInsetsGeometry? padding;
  final bool expands;
  @override
  FormFieldState<T> createState() => _SPDropdownFormFieldState<T>();
}

class _SPDropdownFormFieldState<T> extends FormFieldState<T> {
  @override
  void didUpdateWidget(covariant SPDropdownButtonFormField<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue) {
      setValue(widget.initialValue);
    }
  }
}

class _SPDropdownField<T> extends StatefulWidget {
  const _SPDropdownField({required this.state});
  final FormFieldState<T> state;
  @override
  State<_SPDropdownField<T>> createState() => _SPDropdownFieldState<T>();
}

class _SPDropdownFieldState<T> extends State<_SPDropdownField<T>> {
  bool _open = false;
  final _ownedFocusNode = FocusNode();
  FocusNode get _focusNode => field.focusNode ?? _ownedFocusNode;
  SPDropdownButtonFormField<T> get field =>
      widget.state.widget as SPDropdownButtonFormField<T>;
  Future<void> _show() async {
    if (!field.enabled || _open) return;
    _focusNode.requestFocus();
    field.onTap?.call();
    setState(() => _open = true);
    try {
      final box = context.findRenderObject()! as RenderBox;
      final overlay =
          Navigator.of(context).overlay!.context.findRenderObject()!
              as RenderBox;
      final origin = box.localToGlobal(Offset.zero, ancestor: overlay);
      final width = math.min(
        math.max(box.size.width, field.menuMinWidth ?? 0),
        overlay.size.width - 16,
      );
      final value = await showSPMenu<T>(
        context: context,
        position: RelativeRect.fromRect(
          Rect.fromLTWH(
            origin.dx,
            origin.dy + box.size.height + field.menuGap,
            width,
            0,
          ),
          Offset.zero & overlay.size,
        ),
        initialValue: widget.state.value,
        constraints: BoxConstraints(
          minWidth: width,
          maxWidth: width,
          maxHeight: field.menuMaxHeight ?? double.infinity,
        ),
        items: [
          for (final item in field.items!)
            PopupMenuItem<T>(
              value: item.value,
              enabled: item.enabled,
              onTap: item.onTap,
              height: field.itemHeight ?? kMinInteractiveDimension,
              child: Align(
                alignment: item.alignment,
                child: field.menuIcon == null
                    ? item.child
                    : SPMenuItemContent(
                        icon: field.menuIcon!,
                        child: item.child,
                      ),
              ),
            ),
        ],
      );
      if (!mounted || value == null) return;
      widget.state.didChange(value);
      field.onChanged!(value);
    } finally {
      if (mounted) {
        setState(() => _open = false);
        field.onMenuClosed?.call();
      }
    }
  }

  @override
  void dispose() {
    _ownedFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final index =
        field.items?.indexWhere((item) => item.value == widget.state.value) ??
        -1;
    final selected = index < 0
        ? null
        : (field.selectedItemBuilder?.call(context)[index] ??
              field.items![index].child);
    final label = field.enabled
        ? selected ?? field.hint
        : field.disabledHint ?? selected ?? field.hint;
    final decoration = (field.decoration ?? const InputDecoration())
        .copyWith(enabled: field.enabled, errorText: widget.state.errorText)
        .applyDefaults(Theme.of(context).inputDecorationTheme);
    final contentPadding = (decoration.contentPadding ?? EdgeInsets.zero)
        .resolve(Directionality.of(context));
    final contentHeight =
        (AppTheme.controlHeightFor(context) - contentPadding.vertical).clamp(
          0.0,
          double.infinity,
        );
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
      },
      child: Actions(
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _show();
              return null;
            },
          ),
        },
        child: Focus(
          focusNode: _focusNode,
          autofocus: field.autofocus,
          canRequestFocus: field.enabled,
          child: Semantics(
            button: true,
            enabled: field.enabled,
            child: InkWell(
              canRequestFocus: false,
              onTap: field.enabled ? _show : null,
              borderRadius: field.borderRadius ?? AppTheme.dropdownBorderRadius,
              child: ConstrainedBox(
                constraints: decoration.constraints ?? const BoxConstraints(),
                child: InputDecorator(
                  expands: field.expands,
                  isFocused: _open,
                  isEmpty: label == null,
                  decoration: decoration,
                  child: DefaultTextStyle(
                    style:
                        field.style ?? Theme.of(context).textTheme.bodyMedium!,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: contentHeight),
                      child: Padding(
                        padding: field.padding ?? EdgeInsets.zero,
                        child: Row(
                          children: [
                            // 字段宽度固定，箭头始终停在右侧内边距处。
                            Expanded(
                              child: Align(
                                alignment: AlignmentDirectional.centerStart,
                                heightFactor: 1,
                                child: label ?? const SizedBox.shrink(),
                              ),
                            ),
                            const SizedBox(width: 8),
                            field.icon ??
                                Icon(
                                  SPIcons.chevronDown,
                                  size: 12,
                                  color: field.enabled
                                      ? Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant
                                      : Theme.of(context).disabledColor,
                                ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
