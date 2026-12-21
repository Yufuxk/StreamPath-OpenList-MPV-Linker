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
    this.trailingButton = false,
    this.buttonTooltip,
    this.buttonKey,
    this.focusNode,
    this.tapGroup = EditableText,
    this.keyboardType = TextInputType.text,
    this.borderless = false,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onSearch, onChanged;
  final bool readOnly, trailingButton;
  final String? buttonTooltip;
  final Key? buttonKey;
  final FocusNode? focusNode;
  final Object tapGroup;
  final TextInputType keyboardType;
  final bool borderless;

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
      groupId: tapGroup,
      contextMenuBuilder: tapGroup == EditableText
          ? buildSPTextSelectionMenu
          : (context, state) => TextFieldTapRegion(
              groupId: tapGroup,
              child: buildSPTextSelectionMenu(context, state),
            ),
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
      onChanged: onChanged,
      decoration: InputDecoration(
        hintText: hintText,
        hintMaxLines: borderless ? 1 : null,
        prefixIcon: trailingButton ? null : button,
        prefixIconConstraints: iconConstraints,
        suffixIcon: trailingButton ? button : null,
        suffixIconConstraints: iconConstraints,
        border: borderless ? InputBorder.none : null,
        enabledBorder: borderless ? InputBorder.none : null,
        focusedBorder: borderless ? InputBorder.none : null,
        filled: borderless ? false : null,
        isDense: borderless ? true : null,
        contentPadding: borderless ? EdgeInsets.zero : null,
      ),
      onSubmitted: onSearch,
    );
  }
}
