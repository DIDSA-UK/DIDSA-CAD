import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/viewport3d/component_context_menu.dart';

void main() {
  Future<ComponentContextMenuAction?>? pendingResult;

  Future<void> openMenu(
    WidgetTester tester, {
    required bool isFocused,
    required bool hidden,
    bool fixed = false,
    bool nested = false,
    bool patternCopy = false,
    bool showMateToOrigin = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => pendingResult = showComponentContextMenu(
                context,
                isFocused: isFocused,
                hidden: hidden,
                fixed: fixed,
                nested: nested,
                patternCopy: patternCopy,
                showMateToOrigin: showMateToOrigin,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    // The component menu has grown (Zoom to selection): its last rows need a taller window than 800 x 600.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  group('showComponentContextMenu', () {
    // Origin O4: Mate to origin (D1: on a component that is not grounded).
    ListTile mateToOrigin(WidgetTester tester) =>
        tester.widget<ListTile>(find.ancestor(of: find.text(kMateToOriginLabel), matching: find.byType(ListTile)));

    testWidgets('Mate to origin on a floating component resolves mateToOrigin', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      expect(mateToOrigin(tester).enabled, isTrue);
      await tester.ensureVisible(find.text(kMateToOriginLabel));
      await tester.tap(find.text(kMateToOriginLabel));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.mateToOrigin);
    });

    testWidgets('Mate to origin is disabled with its reason: grounded, nested, a pattern copy; left out without the feature', (tester) async {
      for (final (fixed, nested, copy, reason) in [
        (true, false, false, kGroundedMateToOriginReason),
        (false, true, false, kNestedComponentReason),
        (false, false, true, kPatternCopyMateToOriginReason),
      ]) {
        await openMenu(tester, isFocused: false, hidden: false, fixed: fixed, nested: nested, patternCopy: copy);
        expect(mateToOrigin(tester).enabled, isFalse, reason: reason);
        expect(find.text(reason), findsWidgets);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
      }
      await openMenu(tester, isFocused: false, hidden: false, showMateToOrigin: false);
      expect(find.text(kMateToOriginLabel), findsNothing);
    });

    testWidgets('Edit Alone is the first entry (above Make Focus) and resolves editAlone', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      expect(find.text(kEditAloneLabel), findsOneWidget);
      expect(find.text('Isolate'), findsOneWidget, reason: 'Isolate keeps its name');
      expect(tester.getTopLeft(find.text('Edit Alone')).dy, lessThan(tester.getTopLeft(find.text('Make Focus')).dy));
      await tester.tap(find.text('Edit Alone'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.editAlone);
    });

    testWidgets('not focused: shows Make Focus, tapping resolves makeFocus', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      expect(find.text('Make Focus'), findsOneWidget);
      expect(find.text('Exit Focus'), findsNothing);
      await tester.tap(find.text('Make Focus'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.makeFocus);
    });

    testWidgets('focused: shows Exit Focus instead, tapping resolves exitFocus', (tester) async {
      await openMenu(tester, isFocused: true, hidden: false);
      expect(find.text('Exit Focus'), findsOneWidget);
      expect(find.text('Make Focus'), findsNothing);
      await tester.tap(find.text('Exit Focus'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.exitFocus);
    });

    testWidgets('not hidden: shows Hide, tapping resolves hide', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      expect(find.text('Hide'), findsOneWidget);
      expect(find.text('Show'), findsNothing);
      await tester.tap(find.text('Hide'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.hide);
    });

    testWidgets('hidden: shows Show instead, tapping resolves show', (tester) async {
      await openMenu(tester, isFocused: false, hidden: true);
      expect(find.text('Show'), findsOneWidget);
      expect(find.text('Hide'), findsNothing);
      await tester.tap(find.text('Show'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.show);
    });

    testWidgets('tapping Isolate resolves isolate', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      await tester.tap(find.text('Isolate'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.isolate);
    });

    // Appendix item 5 fix (`docs/assembly-scope.md`): Move/Rotate used to
    // render disabled here even after Phase 5's gizmo shipped and already
    // worked via plain tap-selection - a discoverability bug, not a missing
    // feature. Grouped with Make Focus/Hide/Isolate now that it's real too.
    // Mate joined this group once Phase 6's own solver/authoring UI landed
    // (§2i), and Pattern once Phase 7's own authoring UI landed (§2j) -
    // there is no remaining disabled entry left in this menu.
    testWidgets('Make Focus, Mate, Pattern, Move/Rotate, Hide, Isolate, and Fix render enabled (already real)', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      for (final label in ['Make Focus', 'Mate', 'Pattern', 'Move/Rotate', 'Hide', 'Isolate', 'Fix']) {
        final tile = tester.widget<ListTile>(
          find.ancestor(of: find.text(label), matching: find.byType(ListTile)),
        );
        expect(tile.enabled, isTrue, reason: '$label should be enabled');
      }
    });

    // Bug report (assembly testing): "I can't find a method of applying a
    // fix on a part" - long-pressing a part should offer Fix/Float.
    testWidgets('not fixed: shows Fix, tapping resolves fix', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false, fixed: false);
      expect(find.text('Fix'), findsOneWidget);
      expect(find.text('Float'), findsNothing);
      await tester.tap(find.text('Fix'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.fix);
    });

    testWidgets('fixed: shows Float instead, tapping resolves float', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false, fixed: true);
      expect(find.text('Float'), findsOneWidget);
      expect(find.text('Fix'), findsNothing);
      await tester.tap(find.text('Float'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.float);
    });

    testWidgets('fixed: Move/Rotate renders disabled', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false, fixed: true);
      final tile = tester.widget<ListTile>(
        find.ancestor(of: find.text('Move/Rotate'), matching: find.byType(ListTile)),
      );
      expect(tile.enabled, isFalse);
    });

    testWidgets('tapping Move/Rotate resolves moveRotate', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      await tester.tap(find.text('Move/Rotate'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.moveRotate);
    });

    testWidgets('tapping Mate resolves mate', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      await tester.tap(find.text('Mate'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.mate);
    });

    // The Appearance tool (V3): the component's Appearance panel.
    testWidgets('tapping Appearance... resolves appearance', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      await tester.ensureVisible(find.text('Appearance...'));
      await tester.tap(find.text('Appearance...'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.appearance);
    });

    testWidgets('tapping Pattern resolves pattern', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      await tester.tap(find.text('Pattern'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.pattern);
    });

    // Assembly-audit gap `[27]` (`docs/assembly-scope.md`): "Delete" is the
    // first way to remove a placed component from an assembly at all.
    testWidgets('shows Delete, tapping resolves delete', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      expect(find.text('Delete'), findsOneWidget);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(await pendingResult, ComponentContextMenuAction.delete);
    });

    testWidgets('Delete renders enabled', (tester) async {
      await openMenu(tester, isFocused: false, hidden: false);
      final tile = tester.widget<ListTile>(
        find.ancestor(of: find.text('Delete'), matching: find.byType(ListTile)),
      );
      expect(tile.enabled, isTrue);
    });
  });
}
