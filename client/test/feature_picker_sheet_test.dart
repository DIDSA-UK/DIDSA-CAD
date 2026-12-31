import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/viewport3d/feature_picker_sheet.dart';
import 'package:didsa_cad_client/viewport3d/recent_features.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// No `flutter_scene` dependency anywhere in `feature_picker_sheet.dart`'s
/// import chain, so this is a real, runnable widget test in this sandbox,
/// same as `create_plane_panel_test.dart`.
void main() {
  Future<FeaturePickerAction?>? pendingResult;

  Future<void> openSheet(WidgetTester tester, {List<FeaturePickerAction> recent = const []}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => pendingResult = showFeaturePickerSheet(context, recent: recent),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  /// Bug fix: every section now starts collapsed (previously all but Combine
  /// started expanded) - expands [section] first, then taps [entry] inside
  /// it. Scrolls each into view before tapping: the sheet's two
  /// independently-scrolling columns mean either a section header or its
  /// entries can sit outside the fixed 800x600 test viewport, the same
  /// class of failure earlier CI runs against this sheet already hit twice
  /// (see this file's own git history).
  Future<void> expandAndTap(WidgetTester tester, String section, String entry) async {
    await tester.ensureVisible(find.text(section));
    await tester.tap(find.text(section));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(entry));
    await tester.tap(find.text(entry));
    await tester.pumpAndSettle();
  }

  group('showFeaturePickerSheet', () {
    testWidgets('tapping Extrude resolves FeaturePickerAction.extrude', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Create', 'Extrude');
      expect(await pendingResult, FeaturePickerAction.extrude);
    });

    testWidgets('C3: tapping Plane resolves FeaturePickerAction.plane', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Start', 'Plane');
      expect(await pendingResult, FeaturePickerAction.plane);
    });

    testWidgets('on-device feedback: tapping Fillet resolves FeaturePickerAction.fillet', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Modify', 'Fillet');
      expect(await pendingResult, FeaturePickerAction.fillet);
    });

    testWidgets('Prompt E: tapping Chamfer resolves FeaturePickerAction.chamfer', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Modify', 'Chamfer');
      expect(await pendingResult, FeaturePickerAction.chamfer);
    });

    testWidgets('Revolve resolves FeaturePickerAction.revolve', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Create', 'Revolve');
      expect(await pendingResult, FeaturePickerAction.revolve);
    });

    testWidgets('Spring resolves FeaturePickerAction.spring', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Create', 'Spring');
      expect(await pendingResult, FeaturePickerAction.spring);
    });

    testWidgets('Sweep resolves FeaturePickerAction.sweep', (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Create', 'Sweep');
      expect(await pendingResult, FeaturePickerAction.sweep);
    });

    testWidgets(
      'Bug fix: the renamed "Extrude Surface" entry lives in the Surfaces '
      'section and still resolves FeaturePickerAction.surface',
      (tester) async {
        await openSheet(tester);
        await expandAndTap(tester, 'Surfaces', 'Extrude Surface');
        expect(await pendingResult, FeaturePickerAction.surface);
      },
    );

    testWidgets('Boolean family, first entry: tapping Merge resolves FeaturePickerAction.merge',
        (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Copy and combine', 'Merge');
      expect(await pendingResult, FeaturePickerAction.merge);
    });

    testWidgets('Boolean family, Subtract/Common: tapping Subtract resolves FeaturePickerAction.subtract',
        (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Copy and combine', 'Subtract');
      expect(await pendingResult, FeaturePickerAction.subtract);
    });

    testWidgets('Boolean family, Subtract/Common: tapping Common resolves FeaturePickerAction.common',
        (tester) async {
      await openSheet(tester);
      await expandAndTap(tester, 'Copy and combine', 'Common');
      expect(await pendingResult, FeaturePickerAction.common);
    });

    testWidgets('the picker sheet groups entries into collapsible sections, all collapsed by default', (
      tester,
    ) async {
      await openSheet(tester);
      for (final title in ['Start', 'Create', 'Modify', 'Copy and combine', 'Curves', 'Surfaces']) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
      expect(find.text(kRecentFeaturesTitle), findsNothing, reason: 'none was chosen yet');
      // Bug fix: every section (not just Combine) now starts collapsed -
      // none of their entries are findable until expanded.
      expect(find.text('Extrude'), findsNothing);
      expect(find.text('Plane'), findsNothing);
      expect(find.text('Extrude Surface'), findsNothing);
      expect(find.text('Fillet'), findsNothing);
      expect(find.text('Mirror'), findsNothing);
      expect(find.text('Merge'), findsNothing);
      expect(find.text('Subtract'), findsNothing);
      expect(find.text('Common'), findsNothing);
    });

    testWidgets('Start has the sketches and the plane; what the server does not list is left out', (tester) async {
      await openSheet(tester);
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();
      expect(find.text('New Sketch'), findsOneWidget);
      expect(find.text('Plane'), findsOneWidget);
      expect(find.text('3D Sketch'), findsNothing);
      await tester.tap(find.text('New Sketch'));
      await tester.pumpAndSettle();
      expect(await pendingResult, FeaturePickerAction.newSketch);
    });

    for (final size in const [Size(390, 844), Size(844, 390)]) {
      testWidgets('the ones used last are a row above the groups, at $size', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        await openSheet(tester, recent: const [
          FeaturePickerAction.solidFromSurfaces,
          FeaturePickerAction.sketch3D,
          FeaturePickerAction.intersectionCurve,
          FeaturePickerAction.fillet,
        ]);
        expect(tester.takeException(), isNull);
        final chips = tester.widgetList<ActionChip>(find.byType(ActionChip));
        expect([for (final c in chips) (c.label as Text).data], ['Solid from Surfaces', 'Intersection Curve', 'Fillet'],
            reason: 'this server has no 3D Sketch');
        expect(tester.getTopLeft(find.byType(ActionChip).first).dy, lessThan(tester.getTopLeft(find.text('Start')).dy));
        await tester.ensureVisible(find.text('Fillet'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Fillet'));
        await tester.pumpAndSettle();
        expect(await pendingResult, FeaturePickerAction.fillet);
      });
    }
  });

  group('RecentFeatures', () {
    test('keeps the last four, each once, the newest first', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await RecentFeatures.load(), isEmpty);
      const extrude = FeaturePickerAction.extrude, fillet = FeaturePickerAction.fillet, shell = FeaturePickerAction.shell;
      for (final a in [extrude, fillet, FeaturePickerAction.plane, shell, fillet, FeaturePickerAction.newSketch]) {
        await RecentFeatures.used(a);
      }
      expect(await RecentFeatures.load(), [FeaturePickerAction.newSketch, fillet, shell, FeaturePickerAction.plane]);
    });

    test('a name of another version is left out', () async {
      SharedPreferences.setMockInitialValues({
        RecentFeatures.key: ['warpDrive', 'extrude'],
      });
      expect(await RecentFeatures.load(), [FeaturePickerAction.extrude]);
    });
  });

  group('featuresFound', () {
    List<String> found(String typed) => [for (final e in featuresFound(typed, (_) => true)) e.label];

    test('by the name, the name that begins with it first', () {
      expect(found('sur').first, 'Extrude Surface');
      expect(found('loft'), ['Loft', 'Loft Surface']);
      expect(found('split'), ['Split']);
      expect(found('surface ext'), ['Extrude Surface']);
      expect(found('xyz'), isEmpty);
    });

    test('by what other programs call it', () {
      for (final (typed, label) in const [
        ('weldment', 'Fabrication'), ('frame', 'Fabrication'), ('tube', 'Fabrication'), ('profile', 'Fabrication'), ('Beam', 'Fabrication'),
        ('boss', 'Extrude'), ('pad', 'Extrude'), ('pocket', 'Extrude'), ('pipe', 'Sweep'), ('pipe', 'Fabrication'), ('round', 'Fillet'),
        ('lathe', 'Revolve'), ('bevel', 'Chamfer'), ('hollow', 'Shell'), ('array', 'Pattern'), ('union', 'Merge'), ('datum', 'Plane'), ('thread', 'Helix'),
      ]) {
        expect(found(typed), contains(label), reason: typed);
      }
    });

    test('nothing the server does not have, and every feature by its own name', () {
      expect(featuresFound('tube', (_) => false), isEmpty);
      for (final e in kFeatureGroups.expand((g) => g.entries)) {
        expect(found(e.label), contains(e.label));
      }
    });
  });

  testWidgets('the search field: one list, Enter takes the first, the cross brings the groups back', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    FeaturePickerAction? picked;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => picked = await showFeaturePickerSheet(context, offered: (_) => true, recent: const [FeaturePickerAction.loft]),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final field = find.descendant(of: find.byKey(const ValueKey('picker-find')), matching: find.byType(TextField));
    await tester.enterText(field, 'nothing');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('picker-found-none')), findsOneWidget);
    await tester.enterText(field, 'weldment');
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('picker-found-Fabrication')).hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byKey(const ValueKey('picker-found-Fabrication'))).bottom, lessThan(844 - 336));
    expect(find.text('Modify'), findsNothing);
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Modify'), findsOneWidget);
    await tester.enterText(field, 'boss');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(picked, FeaturePickerAction.extrude);
  });
}
