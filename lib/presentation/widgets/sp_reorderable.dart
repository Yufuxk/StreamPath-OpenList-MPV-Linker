import 'package:flutter/material.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';

/// 排序浮层复用菜单的整块材质。
Widget spReorderProxy(Widget child, int index, Animation<double> animation) =>
    SPMenuSurface(child: child);

class SPReorderHandle extends StatelessWidget {
  const SPReorderHandle({
    super.key,
    required this.index,
    required this.tooltip,
    this.enabled = true,
  });
  final int index;
  final String tooltip;
  final bool enabled;

  @override
  Widget build(BuildContext context) => ReorderableDragStartListener(
    index: index,
    enabled: enabled,
    child: Tooltip(
      message: tooltip,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Icon(
          SPIcons.swapVertical,
          size: 20,
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .6),
        ),
      ),
    ),
  );
}
