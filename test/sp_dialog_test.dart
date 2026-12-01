import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/sp_dialog.dart';

void main() {
  testWidgets('弹窗按钮主题仅应用于底栏，并保留显式警示色与禁用态', (tester) async {
    final theme = AppTheme.dark();
    final scheme = theme.colorScheme;
    var submitted = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: SPDialog(
            title: const Text('Edit'),
            content: TextButton(onPressed: () {}, child: const Text('Inline')),
            actions: [
              TextButton(onPressed: () {}, child: const Text('Cancel')),
              const OutlinedButton(onPressed: null, child: Text('Preview')),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                ),
                onPressed: () {},
                child: const Text('Reset'),
              ),
              FilledButton(
                onPressed: () => submitted = true,
                child: const Text('Save'),
              ),
            ],
          ),
        ),
      ),
    );

    Material surface(Finder button) => tester.widget<Material>(
      find.descendant(of: button, matching: find.byType(Material)),
    );
    final inline = find.widgetWithText(TextButton, 'Inline');
    final cancel = find.widgetWithText(TextButton, 'Cancel');
    final preview = find.widgetWithText(OutlinedButton, 'Preview');
    final save = find.widgetWithText(FilledButton, 'Save');
    final reset = find.widgetWithText(FilledButton, 'Reset');
    expect(surface(inline).color, Colors.transparent);
    expect(surface(cancel).color, scheme.onSurface.withValues(alpha: .07));
    expect(surface(preview).color, scheme.onSurface.withValues(alpha: .06));
    expect(tester.widget<OutlinedButton>(preview).onPressed, isNull);
    expect(surface(reset).color, scheme.error);
    expect(surface(save).color, scheme.primary);
    expect(surface(save).elevation, 0);
    expect(tester.getSize(cancel).height, tester.getSize(save).height);

    await tester.tap(save);
    expect(submitted, isTrue);
  });
}
