import 'package:didsa_cad_client/viewport3d/wrap_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late List<WrapValues> sent;
  late int confirmed;
  late int cancelled;

  Future<void> pump(
    WidgetTester tester, {
    bool hasFace = true,
    String? error,
    WrapValues values = const WrapValues(),
    Size size = const Size(360, 800),
  }) async {
    sent = [];
    confirmed = 0;
    cancelled = 0;
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WrapPanel(
            initialValues: values,
            hasFace: hasFace,
            error: error,
            onChanged: sent.add,
            onConfirm: () => confirmed++,
            onCancel: () => cancelled++,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.ensureVisible(what);
    await tester.pumpAndSettle();
    await tester.tap(what);
    await tester.pumpAndSettle();
  }

  Finder height() => find.byKey(const ValueKey('wrap-height'));
  Finder turn() => find.byKey(const ValueKey('wrap-turn'));
  bool doneEnabled(WidgetTester tester) => tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Done')).onPressed != null;

  testWidgets('starts raised 1 mm and sends nothing until something changes', (tester) async {
    await pump(tester);
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Raise')).selected, isTrue);
    expect(tester.widget<TextField>(height()).controller!.text, '1');
    expect(sent, isEmpty);
  });

  testWidgets('each control sends the whole set of values', (tester) async {
    await pump(tester);
    await tap(tester, find.widgetWithText(ChoiceChip, 'Engrave'));
    expect(sent.last, const WrapValues(output: WrapOutput.engrave));
    await tester.enterText(height(), '2.5');
    expect(sent.last.height, 2.5);
    await tap(tester, find.text('Other side'));
    expect(sent.last.otherSide, isTrue);
    await tester.enterText(turn(), '-90');
    expect(sent.last.turnDegrees, -90);
    await tap(tester, find.text('Mirrored'));
    expect(sent.last, const WrapValues(output: WrapOutput.engrave, height: 2.5, otherSide: true, turnDegrees: -90, mirrored: true));
    await tap(tester, find.widgetWithText(ChoiceChip, 'New body'));
    expect(sent.last.output, WrapOutput.body);
  });

  testWidgets('a Surface has no height', (tester) async {
    await pump(tester);
    await tester.enterText(height(), '');
    await tester.pump();
    expect(doneEnabled(tester), isFalse);
    await tap(tester, find.widgetWithText(ChoiceChip, 'Surface'));
    expect(height(), findsNothing);
    expect(sent.last.output, WrapOutput.surface);
    expect(doneEnabled(tester), isTrue);
  });

  testWidgets('a height that is not above 0, or no angle, holds Done back', (tester) async {
    await pump(tester);
    for (final text in ['0', '-1', 'abc']) {
      await tester.enterText(height(), text);
      await tester.pump();
      expect(sent.last.height, isNull, reason: text);
      expect(doneEnabled(tester), isFalse, reason: text);
    }
    await tester.enterText(height(), '1,5');
    await tester.enterText(turn(), '-');
    await tester.pump();
    expect(sent.last.height, 1.5);
    expect(sent.last.turnDegrees, isNull);
    expect(doneEnabled(tester), isFalse);
  });

  testWidgets('asks for a face until there is one, and shows the server\'s message', (tester) async {
    await pump(tester, hasFace: false, error: 'Pick a face that is part of a cylinder.');
    expect(find.text('Tap a curved face'), findsOneWidget);
    expect(find.text('Pick a face that is part of a cylinder.'), findsOneWidget);
    expect(doneEnabled(tester), isFalse);
    await tap(tester, find.text('Cancel'));
    expect(cancelled, 1);
    expect(confirmed, 0);
  });

  testWidgets('360 px wide without overflow', (tester) async {
    await pump(tester, error: 'The height is too large: it reaches the middle of the face. ' * 2, size: const Size(360, 640));
    expect(tester.takeException(), isNull);
    await tap(tester, find.widgetWithText(FilledButton, 'Done'));
    expect(confirmed, 1);
  });
}
