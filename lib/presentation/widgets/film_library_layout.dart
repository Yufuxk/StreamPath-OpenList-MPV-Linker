import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class FilmSubpageAppBar extends StatelessWidget implements PreferredSizeWidget {
  const FilmSubpageAppBar({
    super.key,
    required this.title,
    required this.sidebarInset,
    this.backgroundColor = Colors.transparent,
    this.actions,
  });

  final Widget title;
  final double sidebarInset;
  final Color backgroundColor;
  final List<Widget>? actions;

  @override
  Size get preferredSize => const Size.fromHeight(48);

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.of(context).canPop();
    // 40px 返回键内的 20px 折线对齐正文左边线，标题紧随其后。
    const leadingInset = AppTheme.pageInset - (AppTheme.controlHeight - 20) / 2;
    return AppBar(
      toolbarHeight: preferredSize.height,
      automaticallyImplyLeading: false,
      leadingWidth: canPop
          ? sidebarInset + leadingInset + AppTheme.controlHeight
          : null,
      titleSpacing: canPop ? 4 : null,
      leading: canPop
          ? Padding(
              padding: EdgeInsets.only(left: sidebarInset + leadingInset),
              child: const Center(
                child: SizedBox.square(
                  dimension: AppTheme.controlHeight,
                  child: BackButton(),
                ),
              ),
            )
          : null,
      backgroundColor: backgroundColor,
      shape: const Border(),
      // titleSpacing 同时作用于左右，右侧在这里补回 24px 边线。
      title: canPop
          ? Padding(
              padding: const EdgeInsetsDirectional.only(
                end: AppTheme.pageInset - 4,
              ),
              child: title,
            )
          : title,
      actions: actions,
    );
  }
}

class FilmLibraryListTile extends StatelessWidget {
  const FilmLibraryListTile({
    super.key,
    required this.cover,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.trailing,
    this.onMenu,
  });

  /// 行内 12px 留白加列表 12px 边距，封面左缘落在 24px 正文边线。
  static const padding = EdgeInsets.fromLTRB(12, 12, 12, 0);
  final Widget cover;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback onTap;
  final ValueChanged<Offset>? onMenu;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onSecondaryTapDown: onMenu == null
        ? null
        : (details) => onMenu!(details.globalPosition),
    child: ListTile(
      leading: SizedBox(
        width: 96,
        height: 54,
        child: ClipRRect(borderRadius: BorderRadius.circular(8), child: cover),
      ),
      title: title,
      subtitle: subtitle,
      onTap: onTap,
      trailing: trailing,
    ),
  );
}
