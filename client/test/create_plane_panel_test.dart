import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:didsa_cad_client/viewport3d/create_plane_panel.dart';

/// C2: unit-level coverage for [CreatePlanePanel]'s Confirm-enablement rule
/// - [CreatePlaneMode.offsetFace] requires a valid numeric offset,
/// [CreatePlaneMode.normalToLineAtPoint] has no field at all and is always
/// enabled. No `flutter_scene` dependency anywhere in
/// `create_plane_panel.dart`'s import chain, so this is a real, runnable
/// widget test in this sandbox, same as `extrude_panel_test.dart`.
void main() {
  Future<bool> confirmEnabled(WidgetTester tester, CreatePlaneMode mode, {double initialOffset = 0.0}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CreatePlanePanel(
            mode: mode,
            initialOffset: initialOffset,
            onOffsetChanged: (_) {},
            onConfirm: () {},
            onCancel: () {},
          ),
        ),
      ),
    );
    final button = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm'));
    return button.onPressed != null;
  }

  group('CreatePlanePanel Confirm enablement', () {
    testWidgets('offsetFace with a valid initial offset is enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.offsetFace, initialOffset: 5.0), isTrue);
    });

    testWidgets('normalToLineAtPoint has no numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.normalToLineAtPoint), isTrue);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('midplane has no numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.midplane), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('equidistant'), findsOneWidget);
    });

    testWidgets('C4: normalToEdgeThroughVertex has no numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.normalToEdgeThroughVertex), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('normal to the selected edge'), findsOneWidget);
    });

    testWidgets('C4: parallelToFaceThroughVertex has no numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.parallelToFaceThroughVertex), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('parallel to the selected face'), findsOneWidget);
    });

    testWidgets('C4: threePoints has no numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.threePoints), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('through the three selected points'), findsOneWidget);
    });

    testWidgets(
        'on-device feedback ("point and curve" plane, normal to arc): normalToArcAtPoint has no '
        'numeric field and is always enabled', (tester) async {
      expect(await confirmEnabled(tester, CreatePlaneMode.normalToArcAtPoint), isTrue);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('normal to the selected arc'), findsOneWidget);
    });

    testWidgets('offsetFace shows a numeric offset field', (tester) async {
      await confirmEnabled(tester, CreatePlaneMode.offsetFace);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets('clearing the offset field to an invalid value disables Confirm live', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.offsetFace,
              initialOffset: 5.0,
              onOffsetChanged: (_) {},
              onConfirm: () {},
              onCancel: () {},
            ),
          ),
        ),
      );
      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed,
        isNotNull,
      );

      await tester.enterText(find.byType(TextField), 'not-a-number');
      await tester.pump();

      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed,
        isNull,
      );
    });

    testWidgets('entering a valid offset re-enables Confirm and fires onOffsetChanged', (tester) async {
      double? lastOffset;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.offsetFace,
              initialOffset: 0.0,
              onOffsetChanged: (value) => lastOffset = value,
              onConfirm: () {},
              onCancel: () {},
            ),
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), '12.5');
      await tester.pump();

      expect(lastOffset, 12.5);
      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed,
        isNotNull,
      );
    });
  });

  group('CreatePlanePanel title', () {
    testWidgets('defaults to "Create Plane"', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.offsetFace,
              onConfirm: () {},
              onCancel: () {},
            ),
          ),
        ),
      );
      expect(find.text('Create Plane'), findsOneWidget);
      expect(find.text('Edit Plane'), findsNothing);
    });

    testWidgets('shows "Edit Plane" when editing an existing Feature', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              title: 'Edit Plane',
              mode: CreatePlaneMode.normalToLineAtPoint,
              onConfirm: () {},
              onCancel: () {},
            ),
          ),
        ),
      );
      expect(find.text('Edit Plane'), findsOneWidget);
    });
  });

  group('CreatePlanePanel Cancel', () {
    testWidgets('Cancel is always enabled and fires onCancel', (tester) async {
      var cancelled = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.normalToLineAtPoint,
              onConfirm: () {},
              onCancel: () => cancelled = true,
            ),
          ),
        ),
      );
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      expect(cancelled, isTrue);
    });
  });

  testWidgets('Fit size is there only where the plane can be sized, and asks for it', (tester) async {
    var asked = 0;
    for (final onFitSize in [null, () => asked++]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.midplane,
              initialOffset: 0,
              onOffsetChanged: (_) {},
              onConfirm: () {},
              onCancel: () {},
              onFitSize: onFitSize,
            ),
          ),
        ),
      );
      expect(find.text('Fit size'), onFitSize == null ? findsNothing : findsOneWidget);
    }
    await tester.tap(find.text('Fit size'));
    expect(asked, 1);
  });

  group('square to a line', () {
    late List<SquarePlaneChoice> asked;

    Future<void> show(
      WidgetTester tester, {
      SquarePlaneChoice square = const SquarePlaneChoice(),
      bool hasPoint = false,
      double? length = 80,
      double? fraction = 0.5,
      bool tooShort = false,
    }) async {
      asked = [];
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CreatePlanePanel(
              mode: CreatePlaneMode.squareToLine,
              square: square,
              squareHasPoint: hasPoint,
              lineLength: length,
              fractionInUse: fraction,
              lineTooShort: tooShort,
              onSquareChanged: asked.add,
              onConfirm: () {},
              onCancel: () {},
            ),
          ),
        ),
      );
    }

    bool canConfirm(WidgetTester tester) =>
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Confirm')).onPressed != null;
    String typed(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!.text;

    testWidgets('Start, Middle, End and the slider move it, and the number follows', (tester) async {
      await show(tester);
      expect(typed(tester), '50');
      expect(find.text('Through the point'), findsNothing);
      await tester.tap(find.text('End'));
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(value: 1));
      expect(typed(tester), '100');
      await tester.tap(find.text('Start'));
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(value: 0));
      tester.widget<Slider>(find.byType(Slider)).onChanged!(0.25);
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(value: 0.25));
      expect(typed(tester), '25');
      expect(find.text('40 mm (50%) of 80 mm'), findsOneWidget); // where the server last said it is
    });

    testWidgets('% and mm are the same place; a number beyond the line is not sent', (tester) async {
      await show(tester);
      await tester.tap(find.text('mm'));
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(inMillimetres: true, value: 40));
      expect(typed(tester), '40');
      await tester.enterText(find.byType(TextField), '81');
      await tester.pump();
      expect(asked, hasLength(1));
      expect(find.text('The line is 80 mm long'), findsOneWidget);
      expect(canConfirm(tester), isFalse);
      await tester.enterText(find.byType(TextField), '20,5');
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(inMillimetres: true, value: 20.5));
      expect(canConfirm(tester), isTrue);
      await tester.tap(find.text('%'));
      await tester.pump();
      expect(asked.last.inMillimetres, isFalse);
      expect(asked.last.value, closeTo(20.5 / 80, 1e-12));
      expect(typed(tester), '25.62'); // 25.625
    });

    testWidgets('From the other end keeps the number', (tester) async {
      await show(tester, square: const SquarePlaneChoice(value: 0.2));
      await tester.tap(find.text('From the other end'));
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(value: 0.2, fromEnd: true));
      expect(typed(tester), '20');
    });

    testWidgets('through the point: no place to set until it is let go of, and then where it was', (tester) async {
      await show(tester, square: const SquarePlaneChoice(throughPoint: true), hasPoint: true, fraction: 1.25);
      expect(find.byType(Slider), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(canConfirm(tester), isTrue);
      await tester.tap(find.text('Through the point'));
      await tester.pump();
      expect(asked.last, const SquarePlaneChoice(value: 1)); // beyond the end: at the end
      expect(typed(tester), '100');
      await tester.tap(find.text('Through the point'));
      await tester.pump();
      expect(asked.last.throughPoint, isTrue);
    });

    testWidgets('a line that got shorter says so; with no line there is nothing to convert', (tester) async {
      await show(tester, square: const SquarePlaneChoice(inMillimetres: true, value: 100), fraction: 1, tooShort: true);
      expect(find.text('The line is now shorter than that: the plane is at its end'), findsOneWidget);
      expect(tester.widget<Slider>(find.byType(Slider)).value, 1);
      await show(tester, square: const SquarePlaneChoice(inMillimetres: true, value: 100), length: null, fraction: null);
      expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
    });
  });
}
