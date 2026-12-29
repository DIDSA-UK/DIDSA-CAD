import 'package:didsa_cad_client/home/home_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Bug report 2026-12-29: the slicer's three-dots menu was nearly see-through in the blueprint look.
void main() {
  for (final theme in HomeTheme.all) {
    testWidgets('a menu is opaque in the ${theme.blurb} look', (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: theme.themeData,
        home: Scaffold(body: PopupMenuButton<int>(itemBuilder: (_) => const [PopupMenuItem(value: 1, child: Text('Rename'))])),
      ));
      await tester.tap(find.byType(PopupMenuButton<int>));
      await tester.pumpAndSettle();
      final menu = tester.widgetList<Material>(find.ancestor(of: find.text('Rename'), matching: find.byType(Material))).firstWhere((m) => m.type == MaterialType.card);
      expect(menu.color!.a, 1.0);
      expect(menu.color, theme.background);
    });
  }
}
