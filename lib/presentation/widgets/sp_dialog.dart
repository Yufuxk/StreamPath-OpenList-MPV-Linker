import 'package:flutter/material.dart';

import 'sp_controls.dart';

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
  Widget build(BuildContext context) {
    final actions = this.actions;
    if (actions == null) return AlertDialog(title: title, content: content);

    final secondary = SPButton.dialogActionStyle(
      context,
      SPButtonKind.secondary,
    );
    final primary = SPButton.dialogActionStyle(context, SPButtonKind.primary);
    final actionTheme = Theme.of(context).copyWith(
      textButtonTheme: TextButtonThemeData(style: secondary),
      outlinedButtonTheme: OutlinedButtonThemeData(style: secondary),
      filledButtonTheme: FilledButtonThemeData(style: primary),
    );
    Widget styled(Widget action) => Theme(data: actionTheme, child: action);
    final trailing = actions.map(styled).toList();
    final leading = leadingAction;
    return AlertDialog(
      title: title,
      content: content,
      actions: leading == null
          ? trailing
          : [
              styled(leading),
              OverflowBar(
                spacing: 8,
                overflowSpacing: 8,
                overflowAlignment: OverflowBarAlignment.end,
                children: trailing,
              ),
            ],
      actionsAlignment: leading == null ? null : MainAxisAlignment.spaceBetween,
      actionsOverflowButtonSpacing: 8,
    );
  }
}
