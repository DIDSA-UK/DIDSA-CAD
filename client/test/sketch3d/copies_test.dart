import 'dart:async';
import 'dart:math' as math;

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/bends.dart';
import 'package:didsa_cad_client/sketch3d/drawing.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_geometry.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_screen.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_session.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/viewport3d/keyboard_shortcuts.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SingleActivator;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_http.dart';
import 'hand.dart' show near, piece, pieces, x, y, z;
import 'portal.dart';
import 'screen_hand.dart';

Set<String> _linesOf(Sketch3DState s) => {for (final l in s.lines) piece(s.placeOf(l.a)!, s.placeOf(l.b)!)};

/// Pull, Mirror, Box frame, Split and Bend, with a finger on a phone and with a mouse and keys on a desktop.
void main() {
  late FakeSketchHttp server;
  var n = 0;

  setUpAll(findThereIsNoGpu);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    server = FakeSketchHttp();
  });
  tearDown(() => expect(server.broken, isNull));

  Sketch3DState there() => server.sketches['s1']!.state;

  Future<ScreenHand> open(WidgetTester tester, bool mouse, Sketch3DState? state) async {
    server.add(state);
    final h = ScreenHand(tester);
    final api = Sketch3DApi(httpClient: MockClient((r) async => (await server.handle(r))!));
    await h.open(api, 'p1', await api.get('p1', 's1'), size: mouse ? deskSize : phoneSize, newId: () => 'n${n++}');
    return h;
  }

  /// [body] by touch, and by mouse and keys, on [state].
  void both(String name, Sketch3DState? Function() state, Future<void> Function(ScreenHand h, _Ways way) body) {
    for (final mouse in [false, true]) {
      testWidgets('$name, by ${mouse ? 'mouse and keys' : 'touch'}', (tester) async {
        final h = await open(tester, mouse, state());
        await body(h, _Ways(h, mouse));
        await h.answered();
        expect(h.session.notice, isEmpty);
        expect(_linesOf(h.drawing.state), _linesOf(there()));
        expect(tester.takeException(), isNull);
      });
    }
  }

  final onLeft = Vector3(0, 130, 0), onBeam = Vector3(420, 400, 0);
  const frame = [(0, 0), (0, 400), (600, 400), (600, 0)];
  List<(List<num>, List<num>)> frameAt(num z) => [for (var i = 1; i < 4; i++) ([frame[i - 1].$1, frame[i - 1].$2, z], [frame[i].$1, frame[i].$2, z])];

  both('Pull from Select: copies, joined corners, undo and redo', portal, (h, way) async {
    final before = there().toJson();
    await h.press('mode-select');
    await way.selectAll();
    await way.start(DrawTool.pull);
    expect(h.session.tool, DrawTool.pull);
    await way.aim(-z);
    await way.type('500');
    expect(h.says, '${way.click}: pull 3 lines along Z');
    expect(h.keeps, 'Will make 5 lines');
    await way.nextBox('box-1');
    await way.type('3');
    expect(h.keeps, 'Will make 15 lines');
    expect(h.session.look.preview.lines, hasLength(15));
    expect(h.drawing.state.lines, hasLength(3), reason: 'only shown');
    // All of it is in sight before it is made.
    for (final p in h.session.look.preview.places) {
      final at = h.session.view!.toScreen(p)!;
      expect(at.x, inInclusiveRange(0, h.session.view!.width));
      expect(at.y, inInclusiveRange(0, h.session.view!.height));
    }
    await way.enter();
    await h.answered();
    expect(server.steps.single, containsPair('copies', 3));
    expect(
        _linesOf(there()),
        pieces([
          for (var i = 0; i < 4; i++) ...frameAt(-500 * i),
          for (var i = 0; i < 3; i++)
            for (final x in [0, 600]) ([x, 400, -500 * i], [x, 400, -500 * (i + 1)]),
        ]));
    expect(h.session.mode, Sketch3DMode.select, reason: 'back where it was started');
    expect(h.drawing.selection, hasLength(18));
    await way.undo();
    await h.answered();
    expect(there().toJson(), before);
    expect(h.drawing.selection, hasLength(3));
    await way.redo();
    await h.answered();
    expect(there().lines, hasLength(18));
  });

  both('Pull right after a run, with loose corners and along a locked axis', () => null, (h, way) async {
    for (final (to, digits) in [(y, '400'), (x, '600')]) {
      await way.aim(to);
      await way.type(digits);
      await way.enter();
    }
    await way.done();
    await way.start(DrawTool.pull);
    await way.lock('Z');
    expect(h.drawing.lock, 2);
    await h.press('join');
    await way.aim(-z);
    await way.type('250');
    expect(h.keeps, 'Will make 2 lines');
    await way.enter();
    await h.answered();
    expect(there().lines, hasLength(4));
    expect(h.session.mode, Sketch3DMode.draw);
    expect(h.drawing.selection, hasLength(4));
    // What was just made can be pulled again; what is there already makes nothing.
    await way.start(DrawTool.pull);
    await way.aim(z);
    await way.type('0');
    expect(h.says, 'Type a length more than 0');
  });

  both('a pull over lines that are there makes nothing, and says so', portal, (h, way) async {
    await h.press('mode-select');
    await way.pick(onLeft);
    await way.start(DrawTool.pull);
    await way.aim(x);
    await way.type('600');
    expect(h.says, 'Nothing new there: the lines are there already');
    await way.enter();
    expect(server.calls, isEmpty);
    expect(h.session.tool, DrawTool.pull);
    await way.cancel();
    expect(h.session.tool, DrawTool.draw);
    expect(h.session.mode, Sketch3DMode.select);
    expect(h.drawing.selection, {'left'});
  });

  both('Mirror about a point, and about the middle of a line', portal, (h, way) async {
    final before = there().toJson();
    await h.press('mode-select');
    await way.pick(onLeft);
    await way.pick(onBeam);
    await way.start(DrawTool.mirror);
    await way.cursorTo(Vector3(600, 400, 0));
    expect(h.says, '${way.click}: mirror along X about an existing point');
    expect(h.keeps, 'Will make 2 lines');
    await way.enter();
    await h.answered();
    expect(_linesOf(there()), pieces([...frameAt(0), ([600, 400, 0], [1200, 400, 0]), ([1200, 400, 0], [1200, 0, 0])]));
    await way.undo();
    await h.answered();
    expect(there().toJson(), before);
    // The other way, by the lock.
    await way.start(DrawTool.mirror);
    await way.lock('Y');
    await way.cursorTo(Vector3(300, 400, 0));
    expect(h.says, '${way.click}: mirror along Y about the middle of a line');
    await way.enter();
    await h.answered();
    expect(there().lines, hasLength(4), reason: 'the beam is on the mirror');
    await way.undo();
    await h.answered();
    expect(there().toJson(), before);
  });

  both('Box frame from the origin: shown, turned round, made, and its width changed', () => null, (h, way) async {
    await way.start(DrawTool.box);
    expect(h.says, 'Type the width of the frame');
    await way.type('1200');
    expect(h.says, 'Next: the depth');
    expect(h.session.look.preview.lines, hasLength(1));
    await way.enter();
    await way.type('600');
    await way.enter();
    await way.type('750');
    expect(h.says, '${way.click}: box frame, 1200 by 600 by 750');
    expect(h.keeps, 'Will make 12 lines');
    await h.press('feet');
    expect(h.keeps, 'Will make 8 lines');
    expect(find.text('−Z'), findsOneWidget);
    await h.press('flip-Z');
    expect(find.text('−Z'), findsNothing);
    await way.enter();
    await h.answered();
    expect(server.steps.single, {'op': 'box', 'at': 'origin', 'width': 1200.0, 'depth': 600.0, 'height': 750.0, 'feet': false});
    expect(there().lines, hasLength(8));
    expect(there().points, hasLength(7));
    expect(h.drawing.selection, hasLength(8), reason: 'to Pull or Mirror');
    await way.undo();
    await h.answered();
    expect(there().points, isEmpty);
    expect(h.drawing.isDrawing, isTrue);
    await way.redo();
    await h.answered();
    await h.press('mode-select');
    expect(h.drawing.selection, isEmpty);
    final width = there().sizes.singleWhere((s) => s.axis == 'x');
    h.session.choose(width.id);
    await h.settle();
    await way.type('900');
    await (way.mouse ? way.enter() : h.press('size-set'));
    await h.answered();
    expect([for (final p in there().points) p.at.x.round()]..sort(), [0, 0, 0, 900, 900, 900, 900]);
  });

  both('Box frame from a point picked first, and not while a line is under way', portal, (h, way) async {
    expect(h.session.canStart(DrawTool.box), isFalse);
    await way.cursorTo(Vector3(600, 0, 0));
    await way.enter();
    expect(h.session.canStart(DrawTool.box), isTrue);
    await way.start(DrawTool.box);
    for (final digits in ['100', '200', '300']) {
      await way.type(digits);
      await way.enter();
    }
    await h.answered();
    expect(there().lines, hasLength(14), reason: 'the leg is there already');
    expect(there().placeOf('d'), near(Vector3(600, 0, 0)));
    await way.cursorTo(Vector3(0, 0, 0));
    await way.enter();
    await way.aim(-x);
    await way.type('50');
    await way.enter();
    expect(h.session.canStart(DrawTool.box), isFalse);
  });

  both('Split by bays and by the widest, and the new points are selected', portal, (h, way) async {
    final before = there().toJson();
    await h.press('mode-select');
    await way.pick(onBeam);
    await way.start(DrawTool.split);
    expect(h.says, 'Type how many bays, or how wide they may be');
    await way.type('4');
    expect(h.says, '${way.click}: split into 4 bays of 150 mm');
    expect(h.session.look.preview.points, hasLength(3));
    // One takes the place of the other.
    await way.nextBox('box-1');
    await way.type('250');
    expect(h.says, '${way.click}: split into 3 bays of 200 mm');
    expect(h.drawing.digits.first, isEmpty);
    await way.enter();
    await h.answered();
    final points = there().points.skip(3).toList();
    expect([for (final p in points) p.at.x], [closeTo(200, 1e-6), closeTo(400, 1e-6)]);
    expect(h.drawing.selection, {for (final p in points) p.id});
    expect(there().lines, hasLength(3), reason: 'the line stays whole');
    await way.undo();
    await h.answered();
    expect(there().toJson(), before);
    expect(h.drawing.selection, {'beam'});
    await way.start(DrawTool.split);
    await way.type('1');
    expect(h.says, 'Type 2 bays or more');
    await way.enter();
    expect(h.session.tool, DrawTool.split);
    await way.cancel();
  });

  both('a bend: made, changed, too large, taken off, and undone', portal, (h, way) async {
    final before = there().toJson();
    await h.press('mode-select');
    await way.pick(Vector3(600, 0, 0));
    expect(h.session.canStart(DrawTool.bend), isFalse, reason: 'one line ends there');
    await h.press('select-none');
    await way.pick(Vector3(600, 400, 0));
    await way.start(DrawTool.bend);
    expect(h.says, 'Type the radius of the bend');
    await way.type('450');
    expect(h.says, 'The lines are too short for that: 400 mm at most');
    await way.enter();
    expect(server.calls, isEmpty);
    await way.type('<<<100');
    expect(h.session.look.preview.lines, isNotEmpty);
    await way.enter();
    await h.answered();
    expect(bendRadius(there(), 'c'), 100);
    expect(h.drawing.selection, {'c'});
    expect(await h.words('has-bend'), ['Bend, radius 100 mm']);
    // The other end of the beam has less room now.
    expect(largestBend(there(), 'b'), closeTo(400, 1e-6));
    await way.start(DrawTool.bend);
    await way.type('150');
    await way.enter();
    await h.answered();
    expect(bendRadius(there(), 'c'), 150);
    await way.start(DrawTool.bend);
    await h.press('unbend');
    await h.answered();
    expect(there().bends, isEmpty);
    for (var i = 0; i < 3; i++) {
      expect(bendRadius(there(), 'c'), [null, 150, 100][i]);
      await way.undo();
      await h.answered();
    }
    expect(there().toJson(), before);
    await way.redo();
    await h.answered();
    expect(bendRadius(there(), 'c'), 100);
  });

  testWidgets('Turn leaves the tool as it is, Select and closing leave the tool', (tester) async {
    final h = await open(tester, false, portal());
    await h.press('mode-select');
    await h.press('select-all');
    await h.press('tool-pull');
    await h.press('mode-turn');
    expect(h.session.tool, DrawTool.pull);
    expect(find.text('Pull'), findsWidgets);
    await h.press('mode-draw');
    expect(h.session.tool, DrawTool.pull);
    expect(h.session.mode, Sketch3DMode.draw);
    await h.press('mode-select');
    expect(h.session.tool, DrawTool.draw);
    expect(h.drawing.selection, hasLength(3));
    await h.press('tool-mirror');
    await h.press('close');
    await h.isLeft();
    expect(h.left, Sketch3DLeft.kept);
    expect(server.calls, isEmpty);
  });

  testWidgets('Esc in Turn closes the tool and keeps what is selected', (tester) async {
    final h = await open(tester, true, portal());
    for (final (tool, id) in [(DrawTool.pull, 'left'), (DrawTool.mirror, 'left'), (DrawTool.split, 'left'), (DrawTool.bend, 'c')]) {
      await h.press('mode-select');
      h.session.clearSelection();
      h.session.choose(id);
      h.session.startTool(tool);
      await h.press('mode-turn');
      expect(h.session.tool, tool);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await h.settle();
      expect(h.session.tool, DrawTool.draw);
      expect(h.session.mode, Sketch3DMode.turn);
      expect(h.drawing.selection, {id});
      // Whatever else empties the selection takes the tool with it.
      await h.press('mode-select');
      h.session.startTool(tool);
      h.session.clearSelection();
      await h.settle();
      expect(h.session.tool, DrawTool.draw);
      expect(tester.takeException(), isNull);
    }
    expect(server.calls, isEmpty);
  });

  testWidgets('a bend whose corner has become straight can still be taken off', (tester) async {
    final h = await open(
        tester,
        false,
        Sketch3DState.fromJson({
          'points': [
            {'id': 'a', 'x': 0, 'y': 0, 'z': 0},
            {'id': 'b', 'x': 300, 'y': 0, 'z': 0},
            {'id': 'c', 'x': 600, 'y': 0, 'z': 0},
          ],
          'lines': [
            {'id': 'ab', 'a': 'a', 'b': 'b'},
            {'id': 'bc', 'a': 'b', 'b': 'c'},
          ],
          'bends': [
            {'point_id': 'b', 'radius': 50}
          ],
        }));
    await h.press('mode-select');
    h.session.choose('b');
    await h.settle();
    await h.press('has-bend');
    expect(h.session.tool, DrawTool.bend);
    await h.type('60');
    expect(h.session.look.says, contains('can only be taken off'));
    await h.press('tool-do');
    expect(server.calls, isEmpty);
    await h.press('unbend');
    await h.answered();
    expect(there().bends, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a run that was left for Select does not take the place of what is selected there', (tester) async {
    final h = await open(tester, false, null);
    for (final (to, digits) in [(y, '400'), (x, '600')]) {
      await h.towards(to);
      await h.type(digits);
      await h.press('line');
    }
    await h.press('mode-select');
    await h.tapOn(Vector3(0, 130, 0));
    final only = {...h.drawing.selection};
    expect(only, hasLength(1));
    await h.press('tool-pull');
    expect(h.drawing.selection, only);
    await h.towards(-z);
    await h.type('300');
    await h.press('tool-do');
    await h.answered();
    expect(there().lines, hasLength(3));
  });

  testWidgets('what the server refuses goes again; what it makes late does not take the selection', (tester) async {
    final h = await open(tester, false, portal());
    await h.press('mode-select');
    await h.press('select-all');
    server.before = (_) async {
      server.before = null;
      return json({'detail': {'type': 'sketch_too_large'}}, 422);
    };
    Future<void> pull() async {
      await h.press('tool-pull');
      await h.towards(-z);
      await h.type('500');
      await h.press('tool-do');
    }

    await pull();
    await h.answered();
    expect(h.session.notice, 'A 3D sketch can have 1,000 lines at most');
    expect(h.drawing.selection, hasLength(3));
    expect(h.session.canUndo, isFalse);
    expect(h.session.look.preview.isEmpty, isTrue);

    final gate = Completer<void>();
    server.before = (_) async {
      await gate.future;
      return null;
    };
    await pull();
    expect(h.drawing.making.single.lines, hasLength(5), reason: 'shown until the server has made it');
    await h.press('select-none');
    await h.tapOn(onLeft);
    gate.complete();
    await h.answered();
    expect(there().lines, hasLength(8));
    expect(h.drawing.selection, {'left'});
    expect(h.drawing.making, everyElement(predicate((p) => false)));
  });

  testWidgets('a line drawn from a bent corner takes the bend off, and the view says where', (tester) async {
    final h = await open(
        tester,
        false,
        Sketch3DState.fromJson({
          ...portal().toJson(),
          'bends': [
            {'point_id': 'c', 'radius': 100}
          ]
        }));
    server.warnings = [
      {'type': 'bend_removed', 'point_id': 'c'}
    ];
    await h.swipeTo(Vector3(600, 400, 0));
    await h.tap();
    await h.towards(x);
    await h.type('200');
    await h.press('line');
    expect(h.drawing.state.bends, isEmpty);
    await h.answered();
    expect(there().bends, isEmpty);
    expect(find.textContaining('A bend was taken off'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('each new key is in the list, and is its own', () {
    const mine = [CadShortcut.sketch3DPull, CadShortcut.sketch3DMirror, CadShortcut.sketch3DBox, CadShortcut.sketch3DSplit, CadShortcut.sketch3DBend];
    for (final one in mine) {
      final trigger = kCadShortcuts[one]!.activators.single as SingleActivator;
      final same = [
        for (final e in kCadShortcuts.entries)
          for (final a in e.value.activators)
            if (a is SingleActivator && a.trigger == trigger.trigger && !a.control && !a.shift && !a.alt) e.key,
      ];
      expect(same, [one]);
    }
  });

  group('round corners', () {
    Sketch3DState bent(Map<String, double> radii) => Sketch3DState(
        points: portal().points, lines: portal().lines, bends: [for (final e in radii.entries) Sketch3DBend(e.key, e.value)]);

    test('an arc touches both lines and keeps its radius', () {
      final c = roundCorners(bent({'c': 100})).single;
      expect(c.centre, near(Vector3(500, 300, 0), 1e-6));
      expect(c.arc.first, near(Vector3(500, 400, 0), 1e-6));
      expect(c.arc.last, near(Vector3(600, 300, 0), 1e-6));
      expect(c.middle, near(Vector3(500 + 100 * math.sqrt1_2, 300 + 100 * math.sqrt1_2, 0), 1e-6));
      for (final p in c.arc) {
        expect(p.distanceTo(c.centre), closeTo(100, 1e-6));
      }
    });

    test('two bends on one line need room for both', () {
      expect(largestBend(bent({'b': 350}), 'c'), closeTo(250, 1e-6));
      expect(roundCorners(bent({'b': 350, 'c': 250})), hasLength(2));
      expect([for (final c in roundCorners(bent({'b': 350, 'c': 251}))) c.pointId], ['b']);
    });

    test('a corner with a construction line stays sharp, as in a path and in what the server sends, and still takes its room', () {
      final state = bent({'b': 350, 'c': 251}), helper = Sketch3DState(points: state.points, bends: state.bends, lines: [
        for (final l in state.lines) l.id == 'left' ? Sketch3DLine(l.id, l.a, l.b, construction: true) : l,
      ]);
      expect(roundCorners(helper), isEmpty);
      expect(sketch3DGeometry(helper).lineCurves, isEmpty);
      final fits = Sketch3DState(points: helper.points, lines: helper.lines, bends: const [Sketch3DBend('b', 100), Sketch3DBend('c', 100)]);
      expect([for (final c in roundCorners(fits)) c.pointId], ['c']);
      expect(sketch3DGeometry(fits).lineCurves.keys, unorderedEquals(['beam', 'right']));
    });

    test('the part view draws them round, and still has each line from corner to corner', () {
      final g = sketch3DGeometry(bent({'c': 100}));
      expect(g.lineSegments, sketch3DGeometry(portal()).lineSegments);
      expect(g.lineCurves.keys, unorderedEquals(['beam', 'right']));
      final beam = g.lineCurves['beam']!;
      expect(beam.first.y, 400);
      expect(beam.first.x, 0);
      expect(beam.last.x, closeTo(500 + 100 * math.sqrt1_2, 1e-3));
      expect(g.drawnLine(g.lineIds.indexOf('beam')), hasLength(beam.length - 1));
      expect(g.drawnLine(g.lineIds.indexOf('left')), [g.lineSegments[g.lineIds.indexOf('left')]]);
      expect(g.lineCurves['right']!.first, beam.last);
    });
  });

  // The investigation (docs/fabrications-investigation.md, 4.1) counts 31 for the portal frame and 30 for the table.
  testWidgets('the taps for the portal frame', (tester) async {
    final h = await open(tester, false, null);
    h.actions = 0;
    await h.towards(y);
    await h.type('4000');
    await h.press('line');
    await h.towards(x);
    await h.type('6000');
    await h.press('walk');
    await h.towards(y);
    await h.type('1500');
    await h.press('line');
    await h.press('done');
    await h.press('tool-mirror');
    expect(h.says, 'Tap: mirror along X about an existing point');
    await h.press('tool-do');
    await h.answered();
    await h.press('tool-pull');
    await h.towards(-z);
    await h.type('5000');
    await h.press('box-1');
    await h.type('4');
    await h.press('tool-do');
    await h.answered();
    expect(there().lines, hasLength(32));
    expect(h.actions, 30);
  });

  testWidgets('the taps for the table: a box frame, and low rails', (tester) async {
    final h = await open(tester, false, null);
    h.actions = 0;
    await h.press('tool-box');
    await h.press('feet');
    for (final digits in ['1200', '600', '750']) {
      await h.type(digits);
      await h.press('tool-do');
    }
    await h.answered();
    expect(there().lines, hasLength(8));
    await h.swipeTo(Vector3(0, 160, 0));
    await h.type('150');
    await h.tap();
    for (final to in [Vector3(1200, 150, 0), Vector3(1200, 150, -600), Vector3(0, 150, -600), Vector3(0, 150, 0)]) {
      await h.swipeTo(to);
      await h.tap();
    }
    await h.answered();
    expect(there().lines, hasLength(12));
    expect(h.actions, 28);
  });
}

/// One user's way of doing things: a finger and the pad, or a mouse and the keyboard.
class _Ways {
  _Ways(this.h, this.mouse);

  final ScreenHand h;
  final bool mouse;

  String get click => mouse ? 'Click' : 'Tap';

  Future<void> pick(Vector3 p) async {
    if (!mouse) return h.tapOn(p);
    await h.mouseTo(p);
    await h.click();
  }

  Future<void> cursorTo(Vector3 p) => mouse ? h.mouseTo(p) : h.swipeTo(p);

  /// That way from where the line or the pull begins.
  Future<void> aim(Vector3 way) => mouse ? h.mouseTo(h.drawing.base! + way * (60 * h.session.view!.mmPerPixel)) : h.towards(way);

  Future<void> type(String digits) async {
    if (!mouse) return h.type(digits);
    for (final k in digits.split('')) {
      k == '<' ? await h.strike(LogicalKeyboardKey.backspace) : await h.typeKeys(k);
    }
  }

  /// What the big button does.
  Future<void> enter() => mouse ? h.strike(LogicalKeyboardKey.enter) : h.press(h.session.tool == DrawTool.draw ? 'line' : 'tool-do');

  Future<void> nextBox(String key) => mouse ? h.strike(LogicalKeyboardKey.tab) : h.press(key);
  Future<void> done() => mouse ? h.strike(LogicalKeyboardKey.escape) : h.press('done');
  Future<void> cancel() => mouse ? h.strike(LogicalKeyboardKey.escape) : h.press('tool-cancel');
  Future<void> undo() => mouse ? h.control(LogicalKeyboardKey.keyZ) : h.press('undo');
  Future<void> redo() => mouse ? h.control(LogicalKeyboardKey.keyY) : h.press('redo');
  Future<void> selectAll() => mouse ? h.control(LogicalKeyboardKey.keyA) : h.press('select-all');

  Future<void> lock(String axis) =>
      mouse ? h.strike({'X': LogicalKeyboardKey.arrowRight, 'Y': LogicalKeyboardKey.arrowUp, 'Z': LogicalKeyboardKey.arrowLeft}[axis]!) : h.press('lock-$axis');

  Future<void> start(DrawTool tool) => mouse
      ? h.strike({
          DrawTool.pull: LogicalKeyboardKey.keyE,
          DrawTool.mirror: LogicalKeyboardKey.keyM,
          DrawTool.box: LogicalKeyboardKey.keyB,
          DrawTool.split: LogicalKeyboardKey.keyK,
          DrawTool.bend: LogicalKeyboardKey.keyN,
        }[tool]!)
      : h.press('tool-${tool.name}');
}
