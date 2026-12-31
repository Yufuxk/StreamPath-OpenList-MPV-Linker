import 'package:flutter/material.dart';

import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import '../theme/installed_fonts.dart';
import 'sp_controls.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';

/// 从系统字体列表选择界面字体，空值使用系统推荐字体。
class SPFontPicker extends StatefulWidget {
  const SPFontPicker({
    super.key,
    required this.selectedFamily,
    required this.onChanged,
    this.label = '软件字体',
    this.defaultLabel = '系统默认（Segoe UI）',
  });

  final String? selectedFamily;
  final ValueChanged<String?> onChanged;
  final String label, defaultLabel;

  @override
  State<SPFontPicker> createState() => _SPFontPickerState();
}

class _SPFontPickerState extends State<SPFontPicker> {
  late Future<List<String>> _families;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _families = InstalledFonts.list();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<String>>(
      future: _families,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Row(
            children: [
              const Expanded(child: AppText('读取系统字体失败')),
              SPButton(
                kind: SPButtonKind.subtle,
                onPressed: () =>
                    setState(() => _families = InstalledFonts.list()),
                label: const AppText('重试'),
              ),
            ],
          );
        }
        final names = snapshot.data ?? const <String>[];
        final selected = widget.selectedFamily;
        final options = [
          if (selected != null && !names.contains(selected)) selected,
          ...names,
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: ExcludeSemantics(
                child: AppText(
                  widget.label,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontSize: 13,
                    fontWeight: AppTheme.fontWeight(context, FontWeight.w500),
                  ),
                ),
              ),
            ),
            Semantics(
              label: context.l10n.text(widget.label),
              child: SPDropdownButtonFormField<String>(
                key: widget.label == '软件字体'
                    ? const Key('interface-font-selector')
                    : ValueKey((widget.label, selected)),
                focusNode: _focusNode,
                onMenuClosed: _focusNode.unfocus,
                initialValue: selected ?? '',
                isExpanded: true,
                menuMaxHeight: 420,
                dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
                borderRadius: AppTheme.dropdownBorderRadius,
                decoration: const InputDecoration(
                  prefixIcon: Icon(SPIcons.font),
                ),
                items: [
                  DropdownMenuItem<String>(
                    value: '',
                    child: AppText(widget.defaultLabel),
                  ),
                  for (final name in options)
                    DropdownMenuItem<String>(
                      value: name,
                      child: Text(name, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: snapshot.hasData
                    ? (value) {
                        _focusNode.unfocus();
                        widget.onChanged(value == '' ? null : value);
                      }
                    : null,
              ),
            ),
          ],
        );
      },
    );
  }
}
