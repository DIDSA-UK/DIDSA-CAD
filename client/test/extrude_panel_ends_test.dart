import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/extrude_panel.dart';
import 'package:didsa_cad_client/viewport3d/keyboard_shortcuts.dart' show ToolPanelKeys;

/// [ExtrudePanel] beyond a plain distance (`docs/extrude-scope.md` X1-X6): an open line as a wall, where it ends, a direction, symmetric.
void main() {
  late List<ExtrudeValues> emitted;
  late List<bool> picking;
  late List<bool> directionPicking;
  late List<AxisRefDto?> directions;
  var cancelled = 0;

  Future<void> pump(
    WidgetTester tester, {
    ExtrudeType type = ExtrudeType.boss,
    double start = 0,
    double end = 10,
    double? thickness,
    ThicknessDirection thicknessDirection = ThicknessDirection.outward,
    double? draftAngle,
    ExtrudeEnd endType = ExtrudeEnd.distance,
    ExtrudeSide endSide = ExtrudeSide.positive,
    AxisRefDto? direction,
    bool offers = true,
    bool openProfile = false,
    bool openLineIgnored = false,
    String? endSummary,
    bool endPicking = false,
    bool pickingDirection = false,
    List<String> notices = const [],
    int bodies = 1,
    bool again = false,
    Size size = const Size(900, 1600),
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    if (!again) {
      emitted = [];
      picking = [];
      directionPicking = [];
      directions = [];
      cancelled = 0;
    }
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(children: [
          ExtrudePanel(
            initialType: type,
            initialStartDistance: start,
            initialEndDistance: end,
            initialThickness: thickness,
            initialThicknessDirection: thicknessDirection,
            initialDraftAngle: draftAngle,
            initialEndType: endType,
            endSide: endSide,
            direction: direction,
            offersEnds: offers,
            offersDirection: offers,
            openProfile: openProfile,
            openLineIgnored: openLineIgnored,
            endSummary: endSummary,
            endPicking: endPicking,
            onEndPickingChanged: picking.add,
            directionPicking: pickingDirection,
            onDirectionPickingChanged: directionPicking.add,
            onDirectionChanged: directions.add,
            notices: notices,
            targetBodyCount: bodies,
            onChanged: emitted.add,
            onConfirm: () {},
            onCancel: () => cancelled++,
          ),
        ]),
      ),
    ));
    await tester.pump(); // the initial value is reported after the first frame
  }

  Finder key(String name) => find.byKey(ValueKey(name));
  bool canConfirm(WidgetTester tester) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed != null;
  String field(WidgetTester tester, String label) =>
      tester.widget<TextField>(find.widgetWithText(TextField, label)).controller!.text;
  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.ensureVisible(what);
    await tester.pumpAndSettle();
    await tester.tap(what);
    await tester.pumpAndSettle();
  }

  bool checked(WidgetTester tester, String name) => tester.widget<CheckboxListTile>(key(name)).value!;
  bool enabled(WidgetTester tester, String name) => tester.widget<CheckboxListTile>(key(name)).onChanged != null;

  group('an open line', () {
    testWidgets('is a wall for good, with its sides named', (tester) async {
      await pump(tester, openProfile: true);
      expect(checked(tester, 'thin-wall-toggle'), isTrue);
      expect(enabled(tester, 'thin-wall-toggle'), isFalse);
      expect(find.text('An open line extrudes as a wall'), findsOneWidget);
      expect(emitted.single.thickness, 2.0);
      for (final (label, direction) in [
        ('Both sides', ThicknessDirection.symmetric),
        ('Side 2', ThicknessDirection.inward),
        ('Side 1', ThicknessDirection.outward),
      ]) {
        await tap(tester, find.text(label));
        expect(emitted.last.thicknessDirection, direction);
      }
      expect(enabled(tester, 'extrude-draft-toggle'), isFalse);
    });

    testWidgets('needs a thickness above 0', (tester) async {
      await pump(tester, openProfile: true);
      for (final bad in ['', '0', '-2', 'x']) {
        await tester.enterText(key('thin-wall-thickness'), bad);
        await tester.pump();
        expect(canConfirm(tester), isFalse, reason: '"$bad"');
      }
      expect(emitted.length, 1, reason: 'no preview of anything else meanwhile');
      await tester.enterText(key('thin-wall-thickness'), '3.5');
      await tester.pump();
      expect(canConfirm(tester), isTrue);
      expect(emitted.last.thickness, 3.5);
    });

    testWidgets('found while the panel is open turns the wall on', (tester) async {
      await pump(tester);
      expect(emitted.last.thickness, isNull);
      await pump(tester, openProfile: true, again: true);
      expect(emitted.last.thickness, 2.0);
    });

    testWidgets('editing brings the wall back', (tester) async {
      await pump(tester, openProfile: true, thickness: 4, thicknessDirection: ThicknessDirection.symmetric);
      expect(emitted.single.thickness, 4.0);
      expect(emitted.single.thicknessDirection, ThicknessDirection.symmetric);
    });

    testWidgets('beside a closed shape is said to be unused, and Thin keeps its usual names', (tester) async {
      await pump(tester, openLineIgnored: true);
      expect(find.text('The open line in this sketch is not used'), findsOneWidget);
      expect(checked(tester, 'thin-wall-toggle'), isFalse);
      await tap(tester, key('thin-wall-toggle'));
      expect(find.text('Middle'), findsOneWidget);
      expect(find.text('Side 1'), findsNothing);
    });
  });

  group('symmetric', () {
    testWidgets('is one depth, half each way, and back', (tester) async {
      await pump(tester, end: 30);
      await tap(tester, key('extrude-symmetric'));
      expect((emitted.last.start, emitted.last.end), (-15.0, 15.0));
      expect(find.text('Start distance'), findsNothing);
      await tester.enterText(find.widgetWithText(TextField, 'Depth'), '9');
      await tester.pump();
      expect((emitted.last.start, emitted.last.end), (-4.5, 4.5));
      expect(find.text('4.5 each way'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Depth'), '0');
      await tester.pump();
      expect(canConfirm(tester), isFalse);
      await tester.enterText(find.widgetWithText(TextField, 'Depth'), '8');
      await tester.pump();
      await tap(tester, key('extrude-symmetric'));
      expect((field(tester, 'Start distance'), field(tester, 'End distance')), ('-4', '4'));
    });

    testWidgets('is on when what is edited runs as far each way, and off otherwise', (tester) async {
      await pump(tester, start: -6, end: 6);
      expect(checked(tester, 'extrude-symmetric'), isTrue);
      expect(field(tester, 'Depth'), '12');
      expect((emitted.single.start, emitted.single.end), (-6.0, 6.0));
      await tester.pumpWidget(const SizedBox());
      await pump(tester, start: -6, end: 5);
      expect(checked(tester, 'extrude-symmetric'), isFalse);
    });
  });

  group('ends at', () {
    testWidgets('Through all is for a cut only', (tester) async {
      await pump(tester);
      expect(find.text('Through all'), findsNothing);
      await tap(tester, find.text('Cut'));
      await tap(tester, find.text('Through all'));
      expect(emitted.last.endType, ExtrudeEnd.throughAll);
      expect(emitted.last.endSide, ExtrudeSide.positive);
      expect(find.text('End distance'), findsNothing);
      await tap(tester, find.byTooltip('Flip direction'));
      expect(emitted.last.endSide, ExtrudeSide.negative);
      await tap(tester, key('extrude-both-ways'));
      expect(emitted.last.endSide, ExtrudeSide.both);
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.swap_vert)).onPressed, isNull);
      await tap(tester, find.text('Boss'));
      expect(emitted.last.endType, ExtrudeEnd.distance);
      expect((emitted.last.start, emitted.last.end), (0.0, 10.0));
    });

    testWidgets('a distance that ran backwards goes on backwards, and comes back as it was', (tester) async {
      await pump(tester, type: ExtrudeType.cut, start: -25, end: 0);
      await tap(tester, find.text('Through all'));
      expect(emitted.last.endSide, ExtrudeSide.negative);
      expect(emitted.last.start, 0.0);
      await tap(tester, find.text('Distance'));
      expect((emitted.last.start, emitted.last.end), (-25.0, 0.0));
    });

    testWidgets('Up to face starts the pick, and needs a face', (tester) async {
      await pump(tester);
      await tap(tester, find.text('Up to face'));
      expect(picking, [true]);
      expect(canConfirm(tester), isFalse);
      await pump(tester, endPicking: true, again: true);
      expect(find.text('A tap picks the face or plane to stop at, not a body'), findsOneWidget);
      await pump(tester, endSummary: 'a face', endPicking: true, endSide: ExtrudeSide.negative, again: true);
      expect(canConfirm(tester), isTrue);
      expect(find.text('Stops at a face'), findsOneWidget);
      await tap(tester, key('extrude-end-pick'));
      expect(picking, [true, false]);
      await tap(tester, find.byTooltip('Flip direction'));
      expect(emitted.last.endSide, ExtrudeSide.positive, reason: 'from the side the picked face is on');
      await tap(tester, find.text('Distance'));
      expect(picking.last, isFalse);
    });

    testWidgets('a look at Distance and back keeps the side of the picked face', (tester) async {
      for (final typed in [null, '15']) {
        await tester.pumpWidget(const SizedBox());
        await pump(tester, start: 5, end: 15, endType: ExtrudeEnd.upToFace, endSide: ExtrudeSide.negative, endSummary: 'a face');
        await tap(tester, find.text('Distance'));
        expect((emitted.last.start, emitted.last.end), (-5.0, 5.0));
        if (typed != null) {
          await tester.enterText(find.widgetWithText(TextField, 'End distance'), typed);
          await tester.pump();
        }
        await tap(tester, find.text('Up to face'));
        expect(emitted.last.endSide, ExtrudeSide.negative);
        if (typed == null) expect(emitted.last.start, 5.0);
      }
    });

    for (final (start, end) in [(0.0, -5.0), (0.0, 5.0)]) {
      testWidgets('the unused depth it was saved with comes back with Distance: $start to $end', (tester) async {
        await pump(tester, type: ExtrudeType.cut, start: start, end: end, endType: ExtrudeEnd.throughAll, endSide: ExtrudeSide.negative);
        await tester.tap(find.text('Distance'));
        await tester.pump();
        expect((emitted.last.start, emitted.last.end), (-5.0, 0.0));
      });
    }

    testWidgets('editing brings the end back', (tester) async {
      await pump(tester,
          type: ExtrudeType.cut, start: 3, end: 13, endType: ExtrudeEnd.throughAll, endSide: ExtrudeSide.both, direction: const AxisRefDto.fixed('x'));
      expect(checked(tester, 'extrude-both-ways'), isTrue);
      expect(emitted.single.endType, ExtrudeEnd.throughAll);
      expect(emitted.single.endSide, ExtrudeSide.both);
      expect(emitted.single.direction?.fixedAxis, 'x');
    });
  });

  group('direction', () {
    testWidgets('a world axis, and back to the normal', (tester) async {
      await pump(tester);
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('World X').last);
      expect(emitted.last.direction?.fixedAxis, 'x');
      expect(find.text('Not available with a direction'), findsOneWidget);
      expect(enabled(tester, 'extrude-draft-toggle'), isFalse);
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('Normal to sketch plane').last);
      expect(emitted.last.direction, isNull);
      expect(enabled(tester, 'extrude-draft-toggle'), isTrue);
    });

    testWidgets('an edge it was saved with is kept', (tester) async {
      const edge = AxisRefDto(edgeRef: SubShapeRefDto(bodyId: 'b', shapeType: 'edge', index: 4));
      await pump(tester, direction: edge);
      expect(find.text('Along the picked edge'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'End distance'), '7');
      await tester.pump();
      expect(emitted.last.direction, same(edge));
      // Also after another one was tried, which the owner of the panel then passes as the current one.
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('World Y').last);
      await pump(tester, direction: emitted.last.direction, again: true);
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('Along the picked edge').last);
      expect(emitted.last.direction, same(edge));
    });
  });

  group('picking the direction', () {
    const edge = AxisRefDto(edgeRef: SubShapeRefDto(bodyId: 'b', shapeType: 'edge', index: 4));
    const line = AxisRefDto(sketchLineRef: SketchEntityRefDto(sketchId: 's', entityType: 'line', entityId: 'l'));

    testWidgets('says what a tap does, and shows what was picked', (tester) async {
      await pump(tester, endType: ExtrudeEnd.upToFace, endSummary: 'a face');
      expect(find.text('A tap picks a body'), findsOneWidget);
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('Pick an edge or line').last);
      expect(directionPicking, [true]);
      expect(directions, isEmpty, reason: 'it runs as before until something is picked');
      await pump(tester, endType: ExtrudeEnd.upToFace, endSummary: 'a face', pickingDirection: true, again: true);
      expect(find.text('Runs along the sketch normal'), findsOneWidget);
      expect(find.text('A tap picks the straight edge or line to run along, not a body'), findsOneWidget);
      expect(find.text('A tap picks a body'), findsNothing);
      await tap(tester, key('extrude-direction-stop'));
      expect(directionPicking, [true, false]);
      tester.widget<ToolPanelKeys>(find.byType(ToolPanelKeys)).onCancel!(); // Esc
      expect((directionPicking.length, directionPicking.last, cancelled), (3, false, 0));

      await pump(tester, endType: ExtrudeEnd.upToFace, endSummary: 'a face', direction: line, again: true);
      expect(find.text('Along the picked line'), findsOneWidget);
      expect(find.text('Not available with a direction'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Start distance'), '1');
      await tester.pump();
      expect(emitted.last.direction, same(line));
    });

    testWidgets('keeps Draft off meanwhile, and is not on offer with it', (tester) async {
      await pump(tester, pickingDirection: true);
      expect(enabled(tester, 'extrude-draft-toggle'), isFalse);
    });

    testWidgets('dropped again: back to the normal, and no longer in the menu', (tester) async {
      await pump(tester, direction: edge);
      await pump(tester, direction: edge, pickingDirection: true, again: true);
      expect(find.text('Runs along the picked edge'), findsOneWidget);
      await pump(tester, pickingDirection: true, again: true);
      await pump(tester, again: true);
      expect(find.text('Normal to sketch plane'), findsOneWidget);
      await tap(tester, key('extrude-direction'));
      expect(find.text('Along the picked edge'), findsNothing);
    });

    testWidgets('a choice in the menu ends it, and is told also while a field is wrong', (tester) async {
      await pump(tester, pickingDirection: true);
      await tester.enterText(find.widgetWithText(TextField, 'End distance'), '');
      await tester.pump();
      final reported = emitted.length;
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text('World X').last);
      expect(emitted.length, reported);
      expect(directions.single?.fixedAxis, 'x');
      expect(directionPicking, [false]);
    });

    testWidgets("a face's axis stays on offer after an edge was picked", (tester) async {
      const axis = AxisRefDto(faceRef: SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 4));
      await pump(tester, direction: axis);
      await pump(tester, direction: edge, again: true);
      expect(find.text('Along the picked edge'), findsOneWidget);
      await tap(tester, key('extrude-direction'));
      await tap(tester, find.text("Along the picked face's axis").last);
      expect(directions.single, same(axis));
      expect(emitted.last.direction, same(axis));
    });
  });

  group('draft', () {
    testWidgets('says why it is not available', (tester) async {
      await pump(tester, type: ExtrudeType.cut);
      await tap(tester, find.text('Through all'));
      expect(find.text('Only with typed distances'), findsOneWidget);
      expect(enabled(tester, 'extrude-draft-toggle'), isFalse);
    });

    testWidgets('while on, holds the ends and the direction off', (tester) async {
      await pump(tester, type: ExtrudeType.cut, draftAngle: 5);
      final ends = tester.widget<SegmentedButton<ExtrudeEnd>>(key('extrude-end-type')).segments;
      expect([for (final s in ends) s.enabled], [true, false, false]);
      expect(find.text('Not available with draft'), findsNWidgets(2));
      expect(tester.widget<DropdownButtonFormField<String?>>(key('extrude-direction')).onChanged, isNull);
    });
  });

  testWidgets('a server without them: no ends, no direction', (tester) async {
    await pump(tester, type: ExtrudeType.cut, offers: false);
    expect(key('extrude-end-type'), findsNothing);
    expect(key('extrude-direction'), findsNothing);
    expect(find.text('End distance'), findsOneWidget);
  });

  testWidgets('fits a small phone, whatever is on', (tester) async {
    const phone = Size(320, 640);
    const edge = AxisRefDto(faceRef: SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 4));
    await pump(tester, size: phone, type: ExtrudeType.cut, openLineIgnored: true, direction: edge);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, size: phone, type: ExtrudeType.cut, direction: edge, pickingDirection: true);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, size: phone, type: ExtrudeType.cut, draftAngle: 4);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, size: phone, endType: ExtrudeEnd.upToFace, openProfile: true, endPicking: true, endSummary: 'a face of a long name');
    await tester.pumpWidget(const SizedBox());
    await pump(tester, size: phone, type: ExtrudeType.cut, endType: ExtrudeEnd.throughAll, endSide: ExtrudeSide.both, notices: ['Left out.']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('warnings are shown', (tester) async {
    await pump(tester, notices: ['It was left out.']);
    expect(tester.widget<Text>(key('extrude-notice')).data, 'It was left out.');
  });
}
