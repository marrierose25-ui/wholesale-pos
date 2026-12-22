import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Outfit has no Ethiopic letters, so every text must fall back to the
/// bundled NotoSansEthiopic.
void main() {
  for (final theme in {
    'light': AppTheme.light(),
    'dark': AppTheme.dark(),
  }.entries) {
    testWidgets('Amharic falls back to the bundled font (${theme.key})', (
      tester,
    ) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme.value,
          home: Scaffold(
            appBar: AppBar(title: const Text('ደንበኞች')),
            body: Column(
              children: [
                KitTextField(controller: controller, hint: 'ስም'),
                const Text('ሰሚር አሊ', style: TextStyle(fontFamily: 'Outfit')),
                const ListTile(title: Text('ስኳር'), subtitle: Text('ዱቄት')),
                FilledButton(onPressed: () {}, child: const Text('አስቀምጥ')),
                OutlinedButton(onPressed: () {}, child: const Text('ሰርዝ')),
                TextButton(onPressed: () {}, child: const Text('ተመለስ')),
                const Chip(label: Text('ብድር')),
              ],
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(EditableText), 'ሰሚር');
      await tester.pump();

      expect(controller.text, 'ሰሚር');
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .style
            .fontFamilyFallback,
        contains('NotoSansEthiopic'),
      );
      for (final text in [
        'ደንበኞች',
        'ሰሚር አሊ',
        'ስኳር',
        'ዱቄት',
        'አስቀምጥ',
        'ሰርዝ',
        'ተመለስ',
        'ብድር',
      ]) {
        final style = tester
            .widget<RichText>(
              find.descendant(
                of: find.text(text),
                matching: find.byType(RichText),
              ),
            )
            .text
            .style!;
        expect(style.fontFamily, 'Outfit', reason: text);
        expect(
          style.fontFamilyFallback,
          contains('NotoSansEthiopic'),
          reason: text,
        );
      }
    });
  }
}
