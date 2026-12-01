import 'package:flutter/material.dart';

/// StreamPath 对话框内容；继续使用现有 showGlassDialog 路由和材质层。
class SPDialog extends StatelessWidget {
  const SPDialog({
    super.key,
    this.title,
    this.content,
    this.actions,
    this.leadingAction,
  }) : assert(leadingAction == null || actions != null);

  final Widget? title;
  final Widget? content;
  final List<Widget>? actions;
  final Widget? leadingAction;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: title,
    content: content,
    actions: leadingAction == null
        ? actions
        : [
            leadingAction!,
            OverflowBar(
              spacing: 8,
              overflowSpacing: 8,
              overflowAlignment: OverflowBarAlignment.end,
              children: actions!,
            ),
          ],
    actionsAlignment: leadingAction == null
        ? null
        : MainAxisAlignment.spaceBetween,
    actionsOverflowButtonSpacing: leadingAction == null ? null : 8,
  );
}
