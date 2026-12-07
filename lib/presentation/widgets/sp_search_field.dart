import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'sp_icons.dart';
import 'sp_menu.dart';

/// 影视搜索共用内嵌触发按钮和输入框。
class SPSearchField extends StatelessWidget {
  const SPSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.onSearch,
    this.onChanged,
    this.readOnly = false,
    this.autofocus = false,
    this.trailingButton = false,
    this.buttonTooltip,
    this.buttonKey,
    this.keyboardType = TextInputType.text,
    this.onTapOutside,
    this.border,
    this.focusNode,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onSearch, onChanged;
  final bool readOnly, autofocus, trailingButton;
  final String? buttonTooltip;
  final Key? buttonKey;
  final TextInputType keyboardType;
  final TapRegionCallback? onTapOutside;
  final InputBorder? border;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    const iconConstraints = BoxConstraints(minWidth: 40, minHeight: 40);
    final button = IconButton(
      key: buttonKey,
      tooltip: buttonTooltip,
      iconSize: 18,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      icon: const Icon(SPIcons.search),
      onPressed: onSearch == null ? null : () => onSearch!(controller.text),
    );
    return TextField(
      contextMenuBuilder: buildSPTextSelectionMenu,
      style: Theme.of(context).textTheme.bodySmall,
      expands: true,
      maxLines: null,
      textAlignVertical: TextAlignVertical.center,
      keyboardType: keyboardType,
      textInputAction: TextInputAction.search,
      inputFormatters: [FilteringTextInputFormatter.singleLineFormatter],
      controller: controller,
      focusNode: focusNode,
      readOnly: readOnly,
      autofocus: autofocus,
      onChanged: onChanged,
      onTapOutside: onTapOutside,
      decoration: InputDecoration(
        border: border,
        enabledBorder: border,
        focusedBorder: border,
        disabledBorder: border,
        hintText: hintText,
        prefixIcon: trailingButton ? null : button,
        prefixIconConstraints: iconConstraints,
        suffixIcon: trailingButton ? button : null,
        suffixIconConstraints: iconConstraints,
      ),
      onSubmitted: onSearch,
    );
  }
}
