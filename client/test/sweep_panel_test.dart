import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:didsa_cad_client/viewport3d/sweep_panel.dart';

/// [SweepPanel]'s wall (`docs/extrude-scope.md` X2): the Thin controls Extrude has, and an open line that can only be a wall.
void main() {
  late List<(SweepMode, double?, ThicknessDirection)> emitted;

  Future<void> pump(
    WidgetTester tester, {
    bool offersThin = true,
    bool openProfile = false,
    bool openLineIgnored = false,
    double? thickness,
    ThicknessDirection direction = ThicknessDirection.outward,
    int bodies = 0,
    bool again = false,
  }) async {
    if (!again) emitted = [];
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(children: [
          SweepPanel(
            pathSegmentCount: 2,
            pathIsClosed: false,
            targetBodyCount: bodies,
            offersThin: offersThin,
            openProfile: openProfile,
            openLineIgnored: openLineIgnored,
            initialThickness: thickness,
            initialThicknessDirection: direction,
            onChanged: (mode, thickness, direction) => emitted.add((mode, thickness, direction)),
            onConfirm: () {},
            onCancel: () {},
          ),
        ]),
      ),
    ));
    await tester.pump();
  }

  final toggle = find.byKey(const ValueKey('thin-wall-toggle'));
  final thicknessField = find.byKey(const ValueKey('thin-wall-thickness'));
  bool canConfirm(WidgetTester tester) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed != null;

  testWidgets('starts solid; Thin gives a wall, on the side asked for', (tester) async {
    await pump(tester);
    expect(emitted, [(SweepMode.boss, null, ThicknessDirection.outward)]);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    expect(emitted.last, (SweepMode.boss, 2.0, ThicknessDirection.outward));
    await tester.ensureVisible(find.text('In'));
    await tester.tap(find.text('In'));
    await tester.pump();
    expect(emitted.last, (SweepMode.boss, 2.0, ThicknessDirection.inward));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    expect(emitted.last.$2, isNull);
  });

  testWidgets('an open line is a wall for good, on either side or both', (tester) async {
    await pump(tester, openProfile: true);
    expect(emitted, [(SweepMode.boss, 2.0, ThicknessDirection.outward)]);
    final tile = tester.widget<CheckboxListTile>(toggle);
    expect((tile.value, tile.onChanged), (true, null));
    expect(find.text('An open line sweeps as a wall'), findsOneWidget);
    expect(find.text('Side 1'), findsOneWidget);
    expect(find.text('Side 2'), findsOneWidget);
    await tester.ensureVisible(find.text('Both sides'));
    await tester.tap(find.text('Both sides'));
    await tester.pump();
    expect(emitted.last, (SweepMode.boss, 2.0, ThicknessDirection.symmetric));
  });

  testWidgets('no usable thickness: no Confirm and no preview', (tester) async {
    await pump(tester, openProfile: true);
    for (final bad in ['', '0', '-1']) {
      await tester.enterText(thicknessField, bad);
      await tester.pump();
      expect(canConfirm(tester), isFalse, reason: '"$bad"');
    }
    expect(emitted.length, 1);
    await tester.enterText(thicknessField, '1.5');
    await tester.pump();
    expect(canConfirm(tester), isTrue);
    expect(emitted.last.$2, 1.5);
  });

  testWidgets('an open line found while the panel is open turns the wall on', (tester) async {
    await pump(tester);
    await pump(tester, openProfile: true, again: true);
    expect(emitted.last.$2, 2.0);
  });

  testWidgets('editing brings the wall back', (tester) async {
    await pump(tester, thickness: 3.25, direction: ThicknessDirection.symmetric);
    expect(emitted, [(SweepMode.boss, 3.25, ThicknessDirection.symmetric)]);
    expect(tester.widget<CheckboxListTile>(toggle).value, isTrue);
    expect(tester.widget<TextField>(thicknessField).controller!.text, '3.25');
  });

  testWidgets('a server that cannot: no Thin', (tester) async {
    await pump(tester, offersThin: false);
    expect(toggle, findsNothing);
    expect(canConfirm(tester), isTrue);
  });

  testWidgets('says when an open line is not used', (tester) async {
    await pump(tester, openLineIgnored: true);
    expect(find.text('The open line in this sketch is not used'), findsOneWidget);
  });

  testWidgets('a cut needs a body', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Cut'));
    await tester.pump();
    expect(canConfirm(tester), isFalse);
    await pump(tester, bodies: 1, again: true);
    expect(canConfirm(tester), isTrue);
  });
}
