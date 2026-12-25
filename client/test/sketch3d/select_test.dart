import 'dart:async';

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_preferences.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_session.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:didsa_cad_client/viewport3d/part_viewport.dart';
import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_http.dart';
import 'hand.dart' show near;
import 'portal.dart';
import 'screen_hand.dart';

/// Select, with a finger on a phone and with a mouse and keys on a desktop.
void main() {
  late FakeSketchHttp server;
  var n = 0;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = FakeSketchHttp()..add(portal());
  });
  tearDown(() => expect(server.broken, isNull));

  Future<ScreenHand> open(WidgetTester tester, {Size size = phoneSize}) async {
    final h = ScreenHand(tester);
    final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
    await h.open(api, 'p1', await api.get('p1', 's1'), size: size, newId: () => 'n${n++}');
    await h.press('mode-select');
    return h;
  }

  Sketch3DState there() => server.sketches['s1']!.state;
  final onLeft = Vector3(0, 130, 0), onBeam = Vector3(420, 400, 0), onRight = Vector3(600, 130, 0);

  /// [body] with a finger that taps what it wants, and with a mouse that clicks it.
  void both(String name, Future<void> Function(ScreenHand h, Future<void> Function(Vector3) pick, bool mouse) body) {
    testWidgets('$name, by touch', (tester) async {
      final h = await open(tester);
      await body(h, h.tapOn, false);
      expect(tester.takeException(), isNull);
    });
    testWidgets('$name, by mouse and keys', (tester) async {
      final h = await open(tester, size: deskSize);
      await body(h, (p) async {
        await h.mouseTo(p);
        await h.click();
      }, true);
      expect(tester.takeException(), isNull);
    });
  }

  Future<void> undo(ScreenHand h, bool mouse) => mouse ? h.control(LogicalKeyboardKey.keyZ) : h.press('undo');
  Future<void> typed(ScreenHand h, bool mouse, String digits) async {
    mouse ? await h.typeKeys(digits) : await h.type(digits);
    mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('size-set');
    await h.answered();
  }

  both('lines and points add up, and what they have is listed', (h, pick, mouse) async {
    await pick(onBeam);
    expect(h.drawing.selection, {'beam'});
    expect(h.says, 'A line along X, 600 mm');
    expect(await h.words('has-'), ['Length, 600 mm', 'Along X']);
    await pick(onLeft);
    expect(h.says, '2 lines, 1000 mm in all');
    await pick(Vector3(600, 0, 0));
    expect(h.drawing.selection, {'beam', 'left', 'd'});
    expect(h.says, '2 lines and 1 point');
    // Once more takes it off.
    await pick(onBeam);
    expect(h.drawing.selection, {'left', 'd'});
    await pick(Vector3(300, 200, 0));
    expect(h.drawing.selection, isEmpty);
    expect(h.shows('selection-bar'), isFalse);
  });

  both('a point goes with its lines, and Undo brings all back', (h, pick, mouse) async {
    final before = there().toJson();
    await pick(Vector3(600, 400, 0));
    expect(h.says, 'A point at X 600, Y 400, Z 0');
    mouse ? await h.strike(LogicalKeyboardKey.delete) : await h.press('delete');
    await h.answered();
    expect([for (final l in there().lines) l.id], ['left']);
    await undo(h, mouse);
    await h.answered();
    expect(there().toJson(), before);
  });

  both('a size and a relation are deleted from their labels', (h, pick, mouse) async {
    await pick(onBeam);
    await h.choose('Along X');
    expect(h.drawing.selection, {'level'});
    expect(h.says, 'Along X');
    mouse ? await h.strike(LogicalKeyboardKey.delete) : await h.press('delete');
    await h.answered();
    expect(there().relationById('level'), isNull);
    expect(there().lines, hasLength(3));
    await pick(onBeam);
    await h.choose('Length, 600 mm');
    mouse ? await h.strike(LogicalKeyboardKey.delete) : await h.press('delete');
    await h.answered();
    expect(there().sizeById('span'), isNull);
    expect(h.session.sizing, isNull);
  });

  both('a tap on a size in the drawing opens it, on the same pad', (h, pick, mouse) async {
    final label = h.session.notes.singleWhere((n) => n.id == 'span');
    expect(label.text, '600 mm');
    final corner = h.tester.getTopLeft(find.byType(PartViewport));
    final pad = h.tester.getRect(find.byKey(const ValueKey('sketch3d-key-7')));
    if (mouse) {
      await h.pull(corner + label.middle, corner + label.middle, mouse: true);
    } else {
      await h.tester.tapAt(corner + label.middle);
      await h.settle();
    }
    expect(h.session.sizing!.size.id, 'span');
    expect(h.tester.getRect(find.byKey(const ValueKey('sketch3d-key-7'))), pad);
    await typed(h, mouse, '750');
    expect(there().placeOf('c'), near(Vector3(750, 400, 0)));
    expect(there().placeOf('d'), near(Vector3(750, 0, 0)));
    expect(h.session.notes.singleWhere((n) => n.id == 'span').text, '750 mm');
    await undo(h, mouse);
    await h.answered();
    expect(there().placeOf('c'), near(Vector3(600, 400, 0)));
  });

  both('a relation is made and taken off by its mark', (h, pick, mouse) async {
    await pick(onLeft);
    await pick(onRight);
    expect(await h.words('add-'), contains('Equal length'));
    await h.choose('Equal length');
    await h.answered();
    final made = there().relations.singleWhere((r) => r.kind == 'equal');
    expect(made.lines, ['left', 'right']);
    expect(made.inferred, isFalse);
    mouse ? await h.strike(LogicalKeyboardKey.escape) : await h.press('select-none');
    final mark = h.session.notes.firstWhere((n) => n.id == made.id), corner = h.tester.getTopLeft(find.byType(PartViewport));
    if (mouse) {
      await h.pull(corner + mark.middle, corner + mark.middle, mouse: true);
    } else {
      await h.tester.tapAt(corner + mark.middle);
      await h.settle();
    }
    expect(h.drawing.selection, {made.id});
    expect(h.says, 'Equal length');
    mouse ? await h.strike(LogicalKeyboardKey.delete) : await h.press('delete');
    await h.answered();
    expect(there().relations.where((r) => r.kind == 'equal'), isEmpty);
  });

  both('typing on a selected line changes its length, and an angle or a distance is offered', (h, pick, mouse) async {
    await pick(onRight);
    // It has no length of its own yet.
    expect(await h.words('add-'), contains('Length'));
    await typed(h, mouse, '300');
    expect(there().placeOf('d')!.y, closeTo(100, 1e-3));
    expect(h.drawing.selection, {'right'});
    // Now it has, and the same typing changes that.
    await typed(h, mouse, '400');
    expect(there().sizes, hasLength(3));
    expect(there().placeOf('d')!.y, closeTo(0, 1e-3));
    mouse ? await h.strike(LogicalKeyboardKey.escape) : await h.press('select-none');
    await pick(onBeam);
    await pick(onRight);
    expect(await h.words('add-'), containsAll(['Angle', 'Square']));
    await h.choose('Angle');
    await h.choose('Angle');
    expect(h.session.sizing!.size.value, closeTo(90, 1e-6));
    mouse ? await h.strike(LogicalKeyboardKey.enter) : await h.press('size-set');
    await h.answered();
    // "Along" holds it at 90 already.
    expect(h.session.notice, contains('The sketch already fixes that: Angle, 90°'));
    expect(there().sizes, hasLength(3));
  });

  both('a drag of a point moves what is tied to it', (h, pick, mouse) async {
    await pick(onBeam);
    await h.choose('Length, 600 mm');
    await h.press('delete');
    await h.answered();
    await h.pull(h.at(Vector3(600, 0, 0)), h.at(Vector3(800, 0, 0)), mouse: mouse, halfway: () {
      // The corner above goes along before the server knows.
      expect(h.session.dragged, 'd');
      expect(h.session.shown.placeOf('c')!.x, h.session.shown.placeOf('d')!.x);
      expect(h.session.shown.placeOf('c')!.x, greaterThan(700));
    });
    await h.answered();
    expect(server.calls.last, 'edit');
    expect(there().placeOf('d')!.x, closeTo(800, 15));
    expect(there().placeOf('c')!.x, there().placeOf('d')!.x);
    expect(there().placeOf('c')!.y, closeTo(400, 1e-6));
    expect(h.session.isInStep, isTrue);
    await undo(h, mouse);
    await h.answered();
    expect(there().placeOf('d'), near(Vector3(600, 0, 0)));
  });

  both('construction and back', (h, pick, mouse) async {
    await pick(onBeam);
    await pick(onLeft);
    expect(h.session.isConstruction, isFalse);
    await h.press('construction');
    await h.answered();
    expect([for (final l in there().lines) l.construction], [true, true, false]);
    await pick(onRight);
    expect(h.session.isConstruction, isFalse, reason: 'not all of them');
    await h.press('construction');
    await h.press('construction');
    await h.answered();
    expect(there().lines.any((l) => l.construction), isFalse);
  });

  both('what the server blames is shown until the user goes on', (h, pick, mouse) async {
    server.before = (_) async {
      server.before = null;
      return json({
        'detail': {
          'type': 'cannot_solve',
          'index': 0,
          'blamed': ['high', 'up2']
        }
      }, 422);
    };
    await pick(onBeam);
    await typed(h, mouse, '750');
    expect(h.session.blamed, {'high', 'up2'});
    expect(h.session.notice, endsWith('Length, 400 mm; Along Y'));
    expect((await h.words('has-')).take(2), ['Length, 400 mm', 'Length, 600 mm']);
    expect(h.session.notes.map((n) => n.id), containsAll(['high', 'up2']));
    await h.tester.pump(const Duration(seconds: 30));
    expect(h.session.blamed, isNotEmpty);
    // The one to blame can be put right at once.
    await h.choose('Length, 400 mm');
    expect(h.session.blamed, isEmpty);
    expect(h.session.sizing!.size.id, 'high');
    expect(there().placeOf('c'), near(Vector3(600, 400, 0)));
  });

  testWidgets('going to Select starts with nothing selected, and the sketch is clear of the bar', (tester) async {
    final h = await open(tester);
    await h.press('mode-draw');
    h.drawing.selection = {'left', 'beam'};
    await h.press('mode-select');
    expect(h.drawing.selection, isEmpty);
    await h.tapOn(onBeam);
    final bar = tester.getRect(find.byKey(const ValueKey('sketch3d-selection-bar')));
    for (final p in there().places) {
      expect(bar.contains(h.at(p.value)), isFalse, reason: p.key);
    }
  });

  testWidgets('Backspace takes off a digit, and Delete the size', (tester) async {
    final h = await open(tester, size: deskSize);
    await h.mouseTo(onBeam);
    await h.click();
    await h.typeKeys('75');
    await h.strike(LogicalKeyboardKey.backspace);
    expect(h.session.sizing!.digits, '7');
    await h.strike(LogicalKeyboardKey.backspace);
    await h.strike(LogicalKeyboardKey.backspace);
    expect(server.calls, isEmpty);
    expect(h.drawing.selection, {'beam'});
    await h.strike(LogicalKeyboardKey.delete);
    await h.answered();
    expect(there().sizeById('span'), isNull);
    expect(there().lines, hasLength(3));
  });

  testWidgets('a finger that shakes a little still taps what it is on', (tester) async {
    final h = await open(tester);
    final finger = await tester.startGesture(h.at(onBeam));
    await finger.moveBy(const Offset(2, 1));
    await finger.moveBy(const Offset(-1, 1));
    await finger.up();
    await h.settle();
    expect(h.drawing.selection, {'beam'});
  });

  testWidgets('by way of Turn too, Select starts with nothing, but keeps its own selection', (tester) async {
    final h = await open(tester);
    await h.press('mode-draw');
    h.drawing.selection = {'left', 'beam'};
    await h.press('mode-turn');
    await h.press('mode-select');
    expect(h.drawing.selection, isEmpty);
    await h.tapOn(onBeam);
    await h.press('mode-turn');
    await h.press('mode-select');
    expect(h.drawing.selection, {'beam'});
  });

  testWidgets('while the server is slow: the point goes from under the finger', (tester) async {
    final gate = Completer<void>();
    final h = await open(tester);
    h.session.choose('right');
    await h.settle();
    server.before = (_) async {
      await gate.future;
      server.before = null;
      // It takes the loose end with the line, which the app does not know yet.
      server.sketches['s1']!.edit([delete(['d'])]);
      return json(server.feature('s1'));
    };
    await h.press('delete');
    expect(h.drawing.state.placeOf('d'), isNotNull);
    final finger = await tester.startGesture(h.at(Vector3(600, 0, 0)));
    await finger.moveBy(const Offset(20, 0));
    await tester.pump();
    gate.complete();
    await h.answered();
    expect(h.drawing.state.placeOf('d'), isNull);
    await finger.moveBy(const Offset(20, 0));
    await finger.up();
    await h.answered();
    expect(tester.takeException(), isNull);
    expect(h.session.notice, isEmpty);
    expect(server.calls, ['edit']);
  });

  testWidgets('while the server is slow: a refusal leaves the selection, and Set keeps what is there by then', (tester) async {
    Completer<void> gate = Completer();
    final h = await open(tester);
    server.before = (_) async {
      await gate.future;
      server.before = null;
      return json({'detail': {'type': 'cannot_solve', 'index': 0, 'blamed': <String>[]}}, 422);
    };
    await h.tapOn(onBeam);
    await h.type('750');
    await h.press('size-set');
    await h.press('select-none');
    h.session.choose('right');
    gate.complete();
    await h.answered();
    expect(h.session.notice, isNotEmpty);
    expect(h.drawing.selection, {'right'});

    gate = Completer();
    server.before = (_) async {
      await gate.future;
      server.before = null;
      return null;
    };
    await h.press('select-none');
    h.session.choose('beam');
    await h.settle();
    await h.type('750');
    await h.press('size-set');
    await h.press('select-none');
    h.session
      ..choose('left')
      ..choose('d');
    final to = h.session.sizesToAdd.single;
    expect(to.value, closeTo(600, 1e-6));
    h.session
      ..startSize(to)
      ..setSizing();
    expect(h.session.notice, contains('press Set again'));
    gate.complete();
    await h.answered();
    // Nothing went by itself. The open size is what it is since the answer.
    expect(server.steps.last['kind'], isNot('to_line'));
    expect(h.session.sizing!.size.value, closeTo(750, 1e-3));
    h.session.setSizing();
    await h.answered();
    expect(server.steps.last['kind'], 'to_line');
    expect(server.steps.last['value'], closeTo(750, 1e-3));
    expect(h.session.notice, 'The sketch already fixes that: Distance to a line, 750 mm');
  });

  testWidgets('while the server is slow: a refusal in Turn leaves the selection too', (tester) async {
    final gate = Completer<void>();
    final h = await open(tester);
    server.before = (_) async {
      await gate.future;
      server.before = null;
      return json({'detail': {'type': 'cannot_solve', 'index': 0, 'blamed': <String>[]}}, 422);
    };
    await h.tapOn(onBeam);
    await h.type('750');
    await h.press('size-set');
    await h.press('select-none');
    h.session.choose('right');
    await h.settle();
    await h.press('mode-turn');
    gate.complete();
    await h.answered();
    await h.press('mode-select');
    expect(h.drawing.selection, {'right'});
  });

  testWidgets('a size of 0 offers the relation that means the same', (tester) async {
    server.sketches['s1']!.state = Sketch3DState(
      points: [Sketch3DPoint('b', Vector3(600, 200, 0))],
      lines: const [Sketch3DLine('l', originId, 'b')],
    );
    final h = await open(tester);
    await h.tapOn(Vector3(300, 100, 0));
    expect(h.says, 'A sloping line, 632.46 mm');
    expect(await h.words('add-'), containsAll(['Length', 'Slope on XY', 'X from the origin', 'Y from the origin', 'Along X']));
    await h.choose('Slope on XY');
    await h.press('ratio');
    expect(await Sketch3DPreferences.load(), (snap: true, infer: true, slopeAsRatio: true));
    expect(find.text('Slope on XY: 1 in'), findsOneWidget);
    await h.type('5');
    await h.press('size-set');
    await h.answered();
    final b = there().placeOf('b')!;
    expect(b.y / b.x, closeTo(0.2, 1e-6));
    expect(there().sizes.single.value, closeTo(11.31, 0.01));
    expect(await h.words('has-'), ['Slope on XY, 1 in 5']);
    await h.choose('Slope on XY, 1 in 5');
    await h.press('ratio');
    expect(await h.words('has-'), ['Slope on XY, 11.31°']);
    await h.type('0');
    await h.press('size-set');
    await h.answered();
    expect(h.session.notice, 'A size can not say that. Use a relation instead');
    expect(find.byKey(const ValueKey('sketch3d-instead')), findsOneWidget);
    await h.press('instead');
    await h.answered();
    expect(there().sizes, isEmpty, reason: 'the relation took its place');
    expect(there().relations.single.axes, 'y');
    expect(there().placeOf('b')!.y, closeTo(0, 1e-6));
    await h.press('undo');
    await h.answered();
    expect(there().sizes, hasLength(1));
    expect(there().relations, isEmpty);
  });

  testWidgets('a box of the mouse takes what is in it, or from the right what it touches', (tester) async {
    final h = await open(tester, size: deskSize);
    Offset at(double x, double y) => h.at(Vector3(x, y, 0));
    await h.pull(at(-60, 460), at(60, -60), mouse: true, halfway: () => expect(h.session.box, isNotNull));
    expect(h.drawing.selection, {'left'});
    await h.strike(LogicalKeyboardKey.escape);
    await h.pull(at(60, 460), at(-60, 300), mouse: true);
    expect(h.drawing.selection, {'left', 'beam'});
    await h.control(LogicalKeyboardKey.keyA);
    expect(h.drawing.selection, {'left', 'beam', 'right'});
    await h.strike(LogicalKeyboardKey.escape);
    // No line in it: the points.
    await h.pull(at(560, 60), at(640, -60), mouse: true);
    expect(h.drawing.selection, {'d'});
    expect(server.calls, isEmpty);
  });

  testWidgets('a point that is held says so, and an empty swipe moves the cursor', (tester) async {
    server.sketches['s1']!.state = portal().withPinned('d');
    final h = await open(tester, size: deskSize);
    await h.pull(h.at(Vector3(600, 0, 0)), h.at(Vector3(700, 0, 0)), mouse: true);
    expect(h.session.notice, startsWith('That point can not move'));
    expect(server.calls, isEmpty);
    final phone = await open(tester);
    final cursor = phone.session.pointer!.at.clone();
    await phone.pull(phone.at(Vector3(300, 200, 0)), phone.at(Vector3(300, 100, 0)));
    expect(phone.session.pointer!.at.distanceTo(cursor), greaterThan(5));
    expect(server.calls, isEmpty);
  });

  testWidgets('after a swipe a tap anywhere is for what the cursor is on', (tester) async {
    final h = await open(tester);
    await h.swipeTo(onBeam);
    expect(h.session.pointed, 'beam');
    await h.tap();
    expect(h.drawing.selection, {'beam'});
  });

  testWidgets('a second finger during a drag takes the drag back', (tester) async {
    final h = await open(tester);
    final a = await tester.startGesture(h.at(Vector3(600, 0, 0)), pointer: 7);
    await a.moveBy(const Offset(30, 0));
    await tester.pump();
    await a.moveBy(const Offset(10, 0));
    await tester.pump();
    final b = await tester.startGesture(tester.getCenter(find.byType(PartViewport)), pointer: 8);
    await tester.pump();
    expect(h.session.dragged, isNull);
    await a.up();
    await b.up();
    await h.settle();
    expect(server.calls, isEmpty);
    expect(h.session.shown.placeOf('d'), near(Vector3(600, 0, 0)));
  });

  testWidgets('a digit in Draw or Turn does not touch a size', (tester) async {
    final h = await open(tester, size: deskSize);
    await h.mouseTo(onBeam);
    await h.click();
    await h.press('mode-turn');
    await h.typeKeys('75');
    expect(h.session.sizing, isNull);
    expect(h.session.mode, Sketch3DMode.turn);
    expect(server.calls, isEmpty);
  });

  for (final size in [const Size(320, 560), phoneSize, const Size(780, 390), deskSize]) {
    testWidgets('everything fits in Select at $size', (tester) async {
      final h = await open(tester, size: size);
      h.session.selectAll();
      await h.settle();
      expect(tester.takeException(), isNull);
      await h.press('select-none');
      h.session.choose('span');
      await h.settle();
      await h.type('123456.78');
      expect(tester.takeException(), isNull);
    });
  }
}

extension on Sketch3DState {
  Sketch3DState withPinned(String id) => Sketch3DState.fromJson({
        ...toJson(),
        'relations': [
          for (final r in relations) r.toJson(),
          Sketch3DRelation(id: 'pin', kind: 'pinned', points: [id]).toJson(),
        ],
      });
}
