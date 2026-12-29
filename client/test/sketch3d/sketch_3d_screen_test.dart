import 'dart:async';

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_preferences.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/keyboard_shortcuts.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart' show InkWell, RichText;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_http.dart';
import 'hand.dart' show near, piece, pieces, x, y, z;
import 'screen_hand.dart';

Set<String> linesOf(Sketch3DState s) => {for (final l in s.lines) piece(s.placeOf(l.a)!, s.placeOf(l.b)!)};

void main() {
  late FakeSketchHttp server;
  var n = 0;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = FakeSketchHttp()..add();
  });

  Future<ScreenHand> open(WidgetTester tester, {Size size = phoneSize}) async {
    final h = ScreenHand(tester);
    final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
    await h.open(api, 'p1', await api.get('p1', 's1'), size: size, newId: () => 'n${n++}');
    return h;
  }

  Sketch3DState there() => server.sketches['s1']!.state;

  /// [lengths] along the axes, one after the other.
  Future<void> run(ScreenHand h, List<(Vector3, String)> lengths) async {
    for (final (way, digits) in lengths) {
      await h.towards(way);
      await h.type(digits);
      await h.press('line');
    }
  }

  testWidgets('a finger draws, and closing keeps it', (tester) async {
    final h = await open(tester);
    expect(h.says, startsWith('Swipe in a direction'));
    await h.towards(x);
    await h.type('600');
    expect(h.says, 'Tap: line along X');
    expect(h.keeps, startsWith('Will keep: '));
    await h.tap();
    await run(h, [(y, '300')]);
    await h.answered();
    final want = pieces([([0, 0, 0], [600, 0, 0]), ([600, 0, 0], [600, 300, 0])]);
    expect(linesOf(there()), want);
    expect(linesOf(h.drawing.state), want);
    expect(server.calls, ['edit', 'edit'], reason: 'one call for each line');
    await h.press('close');
    await h.isLeft();
    expect(h.left, Sketch3DLeft.kept);
  });

  testWidgets('a mouse and the keyboard draw the same', (tester) async {
    final h = await open(tester, size: deskSize);
    await h.mouseTo(Vector3(400, 0, 0));
    expect(h.says, startsWith('Click: '));
    for (final (key, digit) in [(LogicalKeyboardKey.digit6, '6'), (LogicalKeyboardKey.digit0, '0'), (LogicalKeyboardKey.digit0, '0')]) {
      await h.strike(key, character: digit);
    }
    expect(h.drawing.digits.first, '600');
    await h.strike(LogicalKeyboardKey.enter);
    expect(h.drawing.base, near(Vector3(600, 0, 0)));
    // The up arrow holds the next line to Y.
    await h.strike(LogicalKeyboardKey.arrowUp);
    expect(h.drawing.lock, 1);
    await h.mouseTo(Vector3(600, 250, 0));
    await h.click();
    expect(h.drawing.state.lines, hasLength(2));
    await h.strike(LogicalKeyboardKey.escape);
    expect(h.drawing.isDrawing, isFalse);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await h.strike(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await h.answered();
    expect(h.drawing.state.lines, hasLength(1));
    expect(linesOf(there()), linesOf(h.drawing.state));
  });

  testWidgets('the arrows turn the view when there is no axis to choose', (tester) async {
    final h = await open(tester, size: deskSize);
    await h.press('mode-turn');
    final before = h.session.view!.right.clone();
    await h.strike(LogicalKeyboardKey.arrowRight);
    expect(h.session.view!.right.distanceTo(before), greaterThan(0.01));
  });

  testWidgets('the number pad stays where it is', (tester) async {
    final h = await open(tester);
    Rect pad() => tester.getRect(find.byKey(const ValueKey('sketch3d-key-7')));
    final at = pad(), size = tester.getSize(find.byType(PartViewport));
    for (final key in ['plane', 'axes', 'mode-select', 'mode-turn', 'mode-draw']) {
      await h.press(key);
      expect(pad(), at, reason: key);
    }
    await run(h, [(x, '600')]);
    await h.press('done');
    expect(pad(), at);
    expect(tester.getSize(find.byType(PartViewport)), size);
  });

  testWidgets('everything fits on a small phone', (tester) async {
    final h = await open(tester, size: const Size(320, 560));
    await run(h, [(x, '600')]);
    await h.press('plane');
    await h.type('12345.5');
    expect(tester.takeException(), isNull);
  });

  testWidgets('two fingers and the wheel move the view, and it stays there', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600')]);
    final middle = tester.getCenter(find.byType(PartViewport)), was = h.session.view!.mmPerPixel, place = h.session.pointer!.at.clone();
    final a = await tester.startGesture(middle - const Offset(40, 0), pointer: 7), b = await tester.startGesture(middle + const Offset(40, 0), pointer: 8);
    for (var i = 0; i < 5; i++) {
      await a.moveBy(const Offset(-4, 0));
      await b.moveBy(const Offset(4, 0));
    }
    await a.up();
    await b.up();
    await h.settle();
    final now = h.session.view!.mmPerPixel;
    expect(now, lessThan(was * 0.8));
    expect(h.drawing.state.lines, hasLength(1), reason: 'no tap came of it');
    expect(h.session.pointer!.at.distanceTo(place), greaterThan(1), reason: 'the cursor sits on the point');
    await tester.sendEventToBinding(PointerScrollEvent(position: middle, scrollDelta: const Offset(0, 60)));
    await h.settle();
    expect(h.session.view!.mmPerPixel, isNot(closeTo(now, 1e-6)));
    await h.press('fit');
    expect(h.session.view!.mmPerPixel, closeTo(was, was * 0.01));
  });

  testWidgets('a second finger after a swipe does not make the view jump', (tester) async {
    final h = await open(tester);
    final middle = tester.getCenter(find.byType(PartViewport)), was = h.session.view!;
    final a = await tester.startGesture(middle - const Offset(100, 0), pointer: 7);
    for (var i = 0; i < 10; i++) {
      await a.moveBy(const Offset(15, 0));
    }
    final b = await tester.startGesture(middle + const Offset(110, 0), pointer: 8);
    await a.moveBy(const Offset(1, 0));
    await tester.pump();
    expect(h.session.view!.mmPerPixel, closeTo(was.mmPerPixel, was.mmPerPixel * 0.05));
    expect(h.session.view!.middle.distanceTo(was.middle), lessThan(10 * was.mmPerPixel));
    await a.up();
    await b.up();
    await h.settle();
  });

  testWidgets('Turn turns with one finger and draws nothing', (tester) async {
    final h = await open(tester);
    await h.press('mode-turn');
    final before = h.session.view!.right.clone();
    await tester.drag(find.byType(PartViewport), const Offset(60, 0));
    await h.settle();
    expect(h.session.view!.right.distanceTo(before), greaterThan(0.1));
    await h.tap();
    expect(h.drawing.state.lines, isEmpty);
  });

  testWidgets('a far too long number, taken back: Turn keeps the sketch in view', (tester) async {
    // Bug report 2026-12-29: the view went far out for the number, and the place it turns about stayed out there after zooming in again.
    final h = await open(tester);
    await run(h, [(x, '600'), (y, '400')]);
    final was = h.session.view!.mmPerPixel;
    await h.towards(z);
    await h.type('9000000');
    expect(h.session.view!.mmPerPixel, greaterThan(was * 1000));
    for (var i = 0; i < 7; i++) {
      await h.press('key-<');
    }
    // Zooming in where the sketch is.
    Vector3 middle() => Vector3(400, 200, 0);
    for (var i = 0; i < 400 && h.session.view!.mmPerPixel > was; i++) {
      await tester.sendEventToBinding(PointerScrollEvent(position: h.at(middle()), scrollDelta: const Offset(0, -60)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await h.settle();
    expect(h.session.view!.mmPerPixel, lessThan(was * 1.01));
    await h.press('mode-turn');
    final view = tester.getRect(find.byType(PartViewport));
    final before = h.at(middle());
    expect(view.contains(before), isTrue);

    final finger = await tester.startGesture(view.center);
    for (var i = 0; i < 40; i++) {
      await finger.moveBy(const Offset(4, 2));
      await tester.pump(const Duration(milliseconds: 16));
      for (final p in [Vector3.zero(), Vector3(600, 0, 0), Vector3(600, 400, 0)]) {
        expect(view.inflate(view.width / 2).contains(h.at(p)), isTrue, reason: 'step $i: $p is at ${h.at(p)}');
      }
    }
    await finger.up();
    await h.settle();
  });

  testWidgets('a line is there before the server answers, and taps wait their turn', (tester) async {
    final gate = Completer<void>();
    server.before = (call) async {
      if (call != 'get') await gate.future;
      return null;
    };
    final h = await open(tester);
    await run(h, [(x, '600'), (y, '300'), (-x, '600')]);
    expect(h.drawing.state.lines, hasLength(3));
    expect(there().lines, isEmpty);
    expect(server.calls, ['edit'], reason: 'one at a time');
    gate.complete();
    await h.answered();
    expect(there().lines, hasLength(3));
    expect(linesOf(h.drawing.state), linesOf(there()));
  });

  testWidgets('a refused line goes again with those after it, and the view says why', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600')]);
    await h.answered();
    final gate = Completer<void>();
    server.before = (_) async {
      await gate.future;
      server.before = null;
      return json({'detail': {'type': 'invalid_step', 'reason': 'line_over_line', 'index': 1}}, 422);
    };
    await run(h, [(y, '300'), (-x, '600')]);
    expect(h.drawing.state.lines, hasLength(3));
    gate.complete();
    await h.answered();
    expect(h.drawing.state.lines, hasLength(1));
    expect(there().lines, hasLength(1));
    expect(find.text('There is a line there already'), findsOneWidget);
    expect(h.drawing.base, near(Vector3(600, 0, 0)), reason: 'the run goes on from where it was');
    await run(h, [(z, '100')]);
    await h.answered();
    expect(linesOf(there()), linesOf(h.drawing.state));
    // It goes away by itself.
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('There is a line there already'), findsNothing);
  });

  testWidgets('a call that got lost: the whole sketch is sent before the next line', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600')]);
    await h.answered();
    server.before = (_) async {
      server.before = null;
      // It did arrive, but its answer did not.
      server.sketches['s1']!.state = Sketch3DState();
      throw http.ClientException('gone');
    };
    await run(h, [(y, '300')]);
    await h.answered();
    expect(h.drawing.state.lines, hasLength(1));
    expect(find.textContaining('can not be reached'), findsOneWidget);
    server.calls.clear();
    await run(h, [(y, '200')]);
    await h.answered();
    expect(server.calls, ['state', 'edit']);
    expect(linesOf(there()), pieces([([0, 0, 0], [600, 0, 0]), ([600, 0, 0], [600, 200, 0])]));
  });

  testWidgets('no server at all: closing asks, and one can stay', (tester) async {
    final h = await open(tester);
    server.before = (_) async => throw http.ClientException('gone');
    await run(h, [(x, '600')]);
    await h.answered();
    await h.press('close');
    expect(find.text('The server can not be reached'), findsOneWidget);
    await tester.tap(find.text('Stay'));
    await h.settle();
    expect(h.left, isNull);
    server.before = null;
    expect(h.says, 'Tap: start at the origin');
    await h.tap();
    await run(h, [(x, '500')]);
    await h.press('close');
    await h.isLeft();
    expect(h.left, Sketch3DLeft.kept);
    expect(linesOf(there()), pieces([([0, 0, 0], [500, 0, 0])]));
  });

  testWidgets('Undo and Redo, back to the start and forward again', (tester) async {
    final h = await open(tester);
    final steps = <Set<String>>[linesOf(h.drawing.state)];
    for (final one in [(x, '600'), (y, '300'), (-x, '600')]) {
      await run(h, [one]);
      steps.add(linesOf(h.drawing.state));
    }
    await h.answered();
    expect(h.session.canRedo, isFalse);
    for (var i = 2; i >= 0; i--) {
      await h.press('undo');
      await h.answered();
      expect(linesOf(h.drawing.state), steps[i]);
      expect(linesOf(there()), steps[i]);
    }
    expect(h.session.canUndo, isFalse);
    for (var i = 1; i <= 3; i++) {
      await h.press('redo');
      await h.answered();
      expect(linesOf(h.drawing.state), steps[i]);
      expect(linesOf(there()), steps[i]);
    }
    // The run goes on from the end of the last line.
    expect(h.drawing.base, near(Vector3(0, 300, 0)));
    await h.press('undo');
    await run(h, [(z, '50')]);
    await h.answered();
    expect(h.session.canRedo, isFalse, reason: 'something new was done');
    expect(linesOf(there()), linesOf(h.drawing.state));
  });

  testWidgets('Undo and Redo faster than the server', (tester) async {
    server.before = (call) => call == 'get' ? Future.value() : Future.delayed(const Duration(seconds: 1), () => null);
    final h = await open(tester);
    await run(h, [(x, '600'), (y, '300')]);
    for (final key in ['undo', 'undo', 'redo', 'redo']) {
      await tester.tap(find.byKey(ValueKey('sketch3d-$key')));
      await tester.pump(const Duration(milliseconds: 20));
    }
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await h.answered();
    expect(h.drawing.state.lines, hasLength(2));
    expect(linesOf(there()), linesOf(h.drawing.state));
    expect(h.session.canRedo, isFalse);
  });

  /// Every key and box of the pad, and where its words are.
  Map<String, Rect> pad(WidgetTester tester) => {
        for (final e in find.byWidgetPredicate((w) => switch (w.key) {
              ValueKey(:final String value) => RegExp(r'^sketch3d-(key-|box-|done|line|auto|lock-|plane|axes)').hasMatch(value),
              _ => false,
            }).evaluate())
          (e.widget.key! as ValueKey<String>).value: tester.getRect(find.byWidget(e.widget)),
        for (final word in ['Length', 'Angle', 'mm', '°', 'Line'])
          for (final (i, e) in find.text(word).evaluate().indexed) '$word $i': tester.getRect(find.byWidget(e.widget)),
      };

  for (final desk in [false, true]) {
    final device = desk ? 'desktop' : 'phone';

    testWidgets('tap, tap, tap, tick, as in the 2D line tool, on a $device', (tester) async {
      final h = await open(tester, size: desk ? deskSize : phoneSize);
      expect(find.byTooltip('Complete this profile and start a new one'), findsOneWidget);
      for (final p in [Vector3(300, 0, 0), Vector3(300, 200, 0), Vector3(500, 200, 0)]) {
        await h.swipeTo(p);
        await h.tap();
      }
      expect(h.drawing.isDrawing, isTrue);
      await h.press('done');
      await h.answered();
      expect(h.drawing.isDrawing, isFalse);
      expect(there().lines, hasLength(3));
      expect(find.textContaining(RegExp('walk|done', caseSensitive: false)), findsNothing);
    });

    testWidgets('the plus is there only after a number, and nothing moves for it, on a $device', (tester) async {
      final h = await open(tester, size: desk ? deskSize : phoneSize);
      expect(h.shows('walk'), isFalse);
      await h.towards(x);
      expect(h.shows('walk'), isFalse);
      final before = pad(tester);
      await h.type('6000');
      expect(h.shows('walk'), isTrue);
      expect(find.byTooltip('Add another distance before drawing'), findsOneWidget);
      expect(pad(tester), before);
      final plus = tester.getSize(find.descendant(of: find.byKey(const ValueKey('sketch3d-walk')), matching: find.byType(InkWell)));
      expect(plus.shortestSide, greaterThanOrEqualTo(44));
      for (var i = 0; i < 4; i++) {
        await h.press('key-<');
      }
      expect(h.shows('walk'), isFalse);
      await h.type('6000');
      await h.press('walk');
      expect(h.shows('walk'), isFalse);
      expect(h.shows('start-here'), isTrue);
      expect(server.calls, isEmpty);
      await h.towards(y);
      await h.type('1500');
      expect(h.shows('walk'), isTrue);
      await h.press('mode-turn');
      expect(h.shows('walk'), isFalse);
      await h.press('mode-draw');
      await h.press('line');
      await h.answered();
      expect(h.shows('walk'), isFalse);
      expect(linesOf(there()), pieces([([0, 0, 0], [6000, 1500, 0])]));
      expect({for (final s in there().sizes) s.value}, {6000, 1500});
      await h.type('70');
      await h.press('done');
      expect(h.shows('walk'), isFalse);
    });
  }

  testWidgets('the plus on a plane, with two numbers', (tester) async {
    final h = await open(tester);
    await h.press('plane');
    await h.towards(x);
    expect(h.shows('swap'), isTrue);
    final before = pad(tester);
    await h.type('1000');
    expect((h.shows('swap'), h.shows('walk')), (false, true));
    expect(pad(tester), before);
    await h.press('box-1');
    await h.type('30');
    expect(h.shows('walk'), isTrue);
    await h.press('walk');
    expect((h.shows('swap'), h.shows('walk')), (true, false));
    expect(h.drawing.walked.single.$2, near(Vector3(866.025, 500, 0), 0.01));
    await h.towards(y);
    await h.type('200');
    await h.press('line');
    await h.answered();
    expect(there().lines, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a double tap on the plus does not change what the numbers are', (tester) async {
    final h = await open(tester);
    await h.press('plane');
    await h.towards(x);
    await h.type('1000');
    final plus = tester.getCenter(find.byKey(const ValueKey('sketch3d-walk')));
    await tester.tapAt(plus);
    await tester.pump(const Duration(milliseconds: 80));
    expect(h.shows('swap'), isTrue);
    await tester.tapAt(plus);
    await tester.pump(const Duration(milliseconds: 80));
    expect(h.drawing.walked, hasLength(1));
    expect(find.text('Length'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await h.press('swap');
    expect(find.text('Across'), findsOneWidget);
  });

  testWidgets('a number is never cut off in its box', (tester) async {
    for (final size in [deskSize, phoneSize]) {
      final h = await open(tester, size: size);
      await h.press('plane');
      await h.towards(x);
      await h.type('6000');
      final number = find.descendant(of: find.byKey(const ValueKey('sketch3d-box-0')), matching: find.text('6000'));
      final text = tester.renderObject<RenderParagraph>(find.descendant(of: number, matching: find.byType(RichText)));
      expect(text.size.width, greaterThanOrEqualTo(text.getMaxIntrinsicWidth(double.infinity)));
      final box = tester.getRect(find.byKey(const ValueKey('sketch3d-box-0'))), at = tester.getRect(number);
      expect(box.contains(at.topLeft) && box.contains(at.bottomRight), isTrue);
    }
  });

  testWidgets('with large system text the number can still be read', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final size in [phoneSize, const Size(320, 700)]) {
      final h = await open(tester, size: size);
      await h.press('plane');
      await h.towards(x);
      await h.type('6000');
      final box = find.byKey(const ValueKey('sketch3d-box-0'));
      expect(tester.getRect(find.descendant(of: box, matching: find.text('6000'))).width, greaterThan(28));
      for (final e in find.descendant(of: box, matching: find.byType(RichText)).evaluate()) {
        final at = tester.getRect(find.byWidget(e.widget)), all = tester.getRect(box);
        expect(at.left >= all.left && at.right <= all.right, isTrue, reason: 'nothing sticks out of the box');
      }
      // The test font is twice as wide as the app's: the row with Draw, Select and Turn does not fit in it.
      expect(tester.takeException().toString(), contains('overflowed by ${480 - size.width.round()} pixels'));
    }
  });

  testWidgets('no plus in a tool, which has its own numbers', (tester) async {
    final h = await open(tester);
    await h.press('tool-box');
    await h.type('500');
    expect(h.shows('walk'), isFalse);
    await h.press('tool-cancel');
    await run(h, [(x, '600')]);
    await h.press('done');
    await h.press('tool-pull');
    await h.towards(-z);
    await h.type('500');
    expect(h.shows('walk'), isFalse);
  });

  testWidgets('Shift+Enter moves without drawing, by a number and by eye', (tester) async {
    final h = await open(tester, size: deskSize);
    Future<void> shiftEnter() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await h.strike(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    }

    await h.mouseTo(Vector3(200, 0, 0));
    await h.typeKeys('6000');
    await shiftEnter();
    expect(h.drawing.walked, hasLength(1));
    await h.mouseTo(h.drawing.base! + y * 900);
    await h.typeKeys('1500');
    await h.strike(LogicalKeyboardKey.enter);
    await h.answered();
    expect(linesOf(there()), pieces([([0, 0, 0], [6000, 1500, 0])]));
    await h.mouseTo(h.drawing.base! + x * 900);
    await shiftEnter();
    expect(h.drawing.walked, hasLength(1));
    expect(kCadShortcuts[CadShortcut.sketch3DWalk]!.label, 'Move without drawing (Enter draws)');
  });

  testWidgets('the plus draws one line to where it led, and Undo takes a move back', (tester) async {
    final h = await open(tester);
    await h.towards(x);
    await h.type('3000');
    await h.press('walk');
    expect(server.calls, isEmpty);
    await h.press('undo');
    expect(h.drawing.walked, isEmpty);
    await h.press('redo');
    expect(h.drawing.walked, hasLength(1));
    await h.towards(y);
    await h.type('1250');
    await h.press('line');
    await h.answered();
    expect(linesOf(there()), pieces([([0, 0, 0], [3000, 1250, 0])]));
  });

  testWidgets('Cancel puts the sketch back as it was', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600')]);
    await h.press('close');
    await h.isLeft();
    final kept = there().toJson();
    final again = await open(tester);
    await again.swipeTo(Vector3(600, 0, 0));
    await again.tap();
    await run(again, [(y, '300')]);
    await again.answered();
    expect(there().lines, hasLength(2));
    await again.press('cancel');
    await tester.tap(find.text('Go on drawing'));
    await again.settle();
    expect(again.left, isNull);
    await again.press('cancel');
    await tester.tap(find.text('Put it back'));
    await again.isLeft();
    expect(again.left, Sketch3DLeft.cancelled);
    expect(there().toJson(), kept);
  });

  testWidgets('Cancel with nothing done asks nothing and sends nothing', (tester) async {
    final h = await open(tester);
    await h.press('cancel');
    await h.isLeft();
    expect(h.left, Sketch3DLeft.cancelled);
    expect(server.calls, isEmpty);
  });

  testWidgets('Select: a line shows its length and can be deleted', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600'), (y, '300')]);
    await h.press('done');
    await h.press('mode-select');
    if (h.drawing.selection.isNotEmpty) await h.press('select-none');
    await h.swipeTo(Vector3(300, 0, 0));
    await h.tap();
    expect(h.says, 'A line along X, 600 mm');
    await h.press('delete');
    await h.answered();
    expect(linesOf(there()), pieces([([600, 0, 0], [600, 300, 0])]));
    await h.press('undo');
    await h.answered();
    expect(there().lines, hasLength(2));
  });

  testWidgets('Snap and Infer are remembered', (tester) async {
    final h = await open(tester);
    await h.press('snap');
    await h.press('infer');
    expect(h.drawing.snap, isFalse);
    expect(await Sketch3DPreferences.load(), (snap: false, infer: false, slopeAsRatio: false));
    await h.strike(LogicalKeyboardKey.keyS);
    expect(h.drawing.snap, isTrue);
    expect(await Sketch3DPreferences.load(), (snap: true, infer: false, slopeAsRatio: false));
  });

  testWidgets('what the server warns about stays in sight', (tester) async {
    server.warnings = [
      {'type': 'lost_reference', 'id': 'r1'}
    ];
    await open(tester);
    expect(find.textContaining('that this sketch follows is gone'), findsOneWidget);
  });

  testWidgets('the words speak of Pull and Mirror when there is something to copy', (tester) async {
    final h = await open(tester);
    await run(h, [(x, '600'), (y, '300')]);
    expect(h.shows('tool-pull'), isFalse);
    await h.press('done');
    await h.towards(z);
    expect(h.says, 'Pull or Mirror these, or move onto a point to draw more');
    expect(h.shows('tool-pull'), isTrue);
    expect(h.shows('tool-box'), isFalse);
  });
}
