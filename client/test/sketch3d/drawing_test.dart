import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/sketch3d/drawing.dart';
import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:didsa_cad_client/sketch3d/targets.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'hand.dart';

/// Lines with nothing held between them.
Sketch3DState loose(Map<String, List<num>> points, [List<(String, String)> lines = const []]) => Sketch3DState(
      points: [for (final e in points.entries) Sketch3DPoint(e.key, Vector3(e.value[0].toDouble(), e.value[1].toDouble(), e.value[2].toDouble()))],
      lines: [for (final (i, (a, b)) in lines.indexed) Sketch3DLine('l$i', a, b)],
    );

void draw(Hand h, Vector3 way, String digits) {
  h.towards(way);
  h.type(digits);
  h.tap();
}

void main() {
  group('the view', () {
    test('a blank sketch has no scale: the first typed length sets it', () {
      for (final length in ['8', '1200', '45000']) {
        final h = Hand(), before = h.pointer.view.mmPerPixel;
        draw(h, x, length);
        final end = h.screen(Vector3(double.parse(length), 0, 0)), start = h.screen(Vector3.zero());
        // 1200 already looks right in the blank view.
        if (length != '1200') expect(h.pointer.view.mmPerPixel, isNot(closeTo(before, before / 10)));
        // It fills a good part of the view and is all in it.
        expect(end.distanceTo(start), inInclusiveRange(150, 330), reason: length);
      }
    });

    test('the cursor moves with the view while it zooms, so a quick next swipe goes the right way', () {
      final h = Hand();
      h.towards(x);
      h.type('9000');
      h.send(h.pointer.tap());
      // Half way through another zoom.
      final from = h.pointer.view as FlatView;
      h.pointer.view = from.at(mmPerPixel: from.mmPerPixel * 1.7, middle: from.middle + Vector3(700, -300, 0));
      expect(h.pointer.at.distanceTo(h.screen(Vector3(9000, 0, 0))), lessThan(0.01));
      h.towards(y, 40);
      expect(h.pointer.says, 'Tap: line along Y');
      // And while a swipe is under way.
      final off = h.pointer.at - h.screen(Vector3(9000, 0, 0));
      h.pointer.view = from;
      expect((h.pointer.at - h.screen(Vector3(9000, 0, 0))).distanceTo(off), lessThan(0.01));
      expect(h.pointer.says, 'Tap: line along Y');
    });

    test('it opens turned a little to one side, so no two corners of a cube are in one place', () {
      final view = FlatView(width: 390, height: 600, middle: Vector3.all(500), mmPerPixel: 5);
      final corners = [for (var i = 0; i < 8; i++) view.toScreen(Vector3((i & 1) * 1000.0, (i >> 1 & 1) * 1000.0, (i >> 2 & 1) * 1000.0))];
      for (var i = 0; i < 8; i++) {
        for (var j = 0; j < i; j++) {
          expect(corners[i].distanceTo(corners[j]), greaterThan(reachPixels), reason: '$i $j');
        }
      }
    });

    test('it stays when the sketch still fits, and moves when it does not', () {
      final view = FlatView(width: 400, height: 600, middle: Vector3.zero(), mmPerPixel: 5);
      final corners = [Vector3(-400, -400, 0), Vector3(400, 400, 0)];
      expect(fitView(view, corners), isNull);
      expect(fitView(view, corners, always: true), isNotNull);
      final to = fitView(view, [...corners, Vector3(3000, 0, 0)])!;
      final then = view.at(middle: to.middle, mmPerPixel: to.mmPerPixel);
      expect(fitView(then, [...corners, Vector3(3000, 0, 0)]), isNull);
      // Small in the view: closer.
      expect(fitView(view, [Vector3.zero(), Vector3(50, 0, 0)])!.mmPerPixel, lessThan(1));
      expect(fitView(view, [Vector3.zero()]), isNull);
      // On a part: never closer, and one point out of sight is brought into view.
      expect(fitView(view, [Vector3.zero(), Vector3(50, 0, 0)], closer: false), isNull);
      expect(fitView(view, [Vector3.zero()], closer: false), isNull);
      final one = fitView(view, [Vector3(3000, 0, 0)], closer: false)!;
      expect(one.middle, near(Vector3(3000, 0, 0)));
      expect(one.mmPerPixel, 5);
    });

    test('a typed length whose end is out of sight moves the view, and keeps its direction', () {
      final h = Hand();
      h.mouseTo(Vector3(700, 0, 0));
      h.type('90000');
      final end = h.screen(Vector3(90000, 0, 0));
      expect(end.x, inInclusiveRange(0, 390));
      // The mouse did not move, but the sketch did under it.
      h.pointer.mouseTo(h.pointer.at.x + 1, h.pointer.at.y);
      expect(h.pointer.says, 'Click: line along X');
      h.tap();
      expect(h.state.points.single.at, near(Vector3(90000, 0, 0)));
    });
  });

  group('finger and mouse', () {
    test('back on a finger the cursor sits at the end of the line', () {
      final h = Hand();
      draw(h, x, '1000');
      h.mouseTo(Vector3(300, 700, 0));
      h.pointer.fingerDown();
      expect(h.pointer.at.distanceTo(h.screen(Vector3(1000, 0, 0))), lessThan(0.01));
      h.towards(y);
      expect(h.pointer.says, 'Tap: line along Y');
    });

    test('changing half way through a line keeps the line and the digits', () {
      final h = Hand();
      h.mouseTo(Vector3(0, 700, 0));
      h.type('25');
      h.pointer.fingerDown();
      h.type('0');
      expect(h.drawing.digits, ['250', '']);
      expect(h.pointer.says, 'Tap: line along Y');
      h.tap();
      expect(h.state.points.single.at, near(Vector3(0, 250, 0)));
    });

    test('with a mouse, a click before it has moved means finish, wherever the view has gone', () {
      final h = Hand();
      h.mouseTo(Vector3(700, 0, 0));
      h.type('9000');
      h.tap();
      expect(h.pointer.at.distanceTo(h.screen(Vector3(9000, 0, 0))), greaterThan(reachPixels));
      expect(h.pointer.says, 'Click: finish here');
      h.pointer.mouseTo(h.pointer.at.x + 2, h.pointer.at.y);
      expect(h.pointer.says, 'Click: finish here');
      h.tap();
      expect(h.state.lines, hasLength(1));
      expect(h.drawing.isDrawing, isFalse);
      expect(h.drawing.selection, hasLength(1));
    });

    test('digits typed before the mouse has moved wait for a direction', () {
      final h = Hand();
      h.mouseTo(Vector3(700, 0, 0));
      h.type('900');
      h.tap();
      h.type('400');
      expect(h.pointer.says, 'Now move in a direction');
      h.tap();
      expect(h.pointer.says, 'Move in a direction first');
      h.mouseTo(Vector3(900, 300, 0));
      h.tap();
      expect(h.state.points.last.at, near(Vector3(900, 400, 0)));
    });

    test('a small move keeps the direction that was typed for, a larger one takes a new one', () {
      final h = Hand();
      h.towards(x);
      h.type('300');
      h.pointer.swipe(0, -8);
      expect(h.pointer.says, 'Tap: line along X');
      h.pointer.swipe(-70, -80);
      expect(h.pointer.says, 'Tap: line along Y');
      expect(h.drawing.digits.first, '300');
    });
  });

  group('runs', () {
    test('a chain through four points on different planes is one run', () {
      final h = Hand(state: loose({'a': [800, 200, -500], 'b': [1500, 900, 300], 'c': [300, 1400, -900], 'd': [2000, 300, 700]}));
      h.swipeTo(Vector3.zero());
      h.tap();
      h.drawing.setPlane(SketchPlane.front);
      for (final p in [...h.state.points]) {
        h.swipeTo(p.at);
        expect(h.pointer.says, 'Tap: line to a point off the plane');
        expect(h.pointer.keeps, 'Will keep: joined');
        h.tap();
        // The plane goes there too.
        expect(h.drawing.planeAt, near(p.at));
        expect(h.drawing.isDrawing, isTrue);
      }
      expect(h.state.lines, hasLength(4));
      expect(h.state.points, hasLength(4));
      h.tap();
      expect(h.drawing.selection, hasLength(4));
    });

    test('it goes on through its own middle points and ends on its first', () {
      final h = Hand();
      draw(h, x, '1000');
      draw(h, y, '800');
      h.swipeTo(Vector3.zero());
      h.tap();
      expect(h.pointer.says, startsWith('Closed'));
      expect(h.drawing.isDrawing, isFalse);
      expect(h.state.lines, hasLength(3));
    });

    test('there and back again is not a closed run, and lays no second line', () {
      final h = Hand();
      draw(h, x, '1000');
      h.swipeTo(Vector3.zero());
      expect(h.pointer.says, 'Tap: carry on to the origin: a line is already there');
      h.tap();
      expect(h.state.lines, hasLength(1));
      expect(h.drawing.isDrawing, isTrue);
      expect(h.drawing.base, near(Vector3.zero()));
    });

    test('a start with no line drawn from it is taken away', () {
      final h = Hand();
      draw(h, x, '1000');
      h.finish();
      h.swipeTo(Vector3(400, 0, 0));
      h.tap();
      expect(h.state.points, hasLength(2));
      h.tap();
      expect(h.state.points, hasLength(1));
      expect(h.state.relations, hasLength(1));
      expect(h.server.state.points, hasLength(1));
    });

    test('walk, then start here: away from the origin, and measured from it', () {
      final h = Hand(), d = h.drawing;
      h.towards(x);
      h.type('1000');
      h.walk();
      h.towards(-z);
      h.type('600');
      h.walk();
      expect(d.walked, hasLength(2));
      h.send(d.startHere());
      h.pointer.drawingChanged();
      expect(d.walked, isEmpty);
      draw(h, y, '700');
      h.finish();
      expect(h.lines, pieces([([1000, 0, -600], [1000, 700, -600])]));
      // Nothing is free: two distances, level with the origin, and the line.
      expect(h.server.freedoms, 0);
      expect({for (final s in h.state.sizes) '${s.kind} ${s.axis} ${s.value}'}, {'along x 1000.0', 'along z 600.0', 'length  700.0'});
    });

    test('a point the next start is measured from stays when the run ends', () {
      final h = Hand(), d = h.drawing;
      draw(h, y, '1000');
      h.finish();
      h.swipeTo(Vector3(0, 400, 0));
      h.tap();
      h.towards(x);
      h.type('500');
      h.walk();
      h.send(d.startHere());
      h.pointer.drawingChanged();
      draw(h, x, '300');
      h.finish();
      expect(h.state.points, hasLength(4));
      expect(h.state.sizes.where((s) => s.kind == 'along'), hasLength(1));
    });

    test('walk to the middle of a line, then start here: it stays on the middle', () {
      final h = Hand();
      draw(h, x, '1000');
      h.finish();
      h.swipeTo(Vector3.zero());
      h.tap();
      h.swipeTo(Vector3(500, 0, 0));
      h.walk();
      h.send(h.drawing.startHere());
      h.pointer.drawingChanged();
      draw(h, y, '700');
      expect(h.state.relations.map((r) => r.kind), contains('middle'));
      expect(h.lines, contains(piece(Vector3(500, 0, 0), Vector3(500, 700, 0))));
    });

    test('walk to the middle of a line that is then made longer: nothing says it is the middle', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      final id = h.state.points.single.id, before = h.state;
      h.finish();
      h.swipeTo(Vector3.zero());
      h.tap();
      h.swipeTo(Vector3(500, 0, 0));
      h.walk();
      d.replaced(Sketch3DState(points: [Sketch3DPoint(id, Vector3(1500, 0, 0))], lines: before.lines, relations: before.relations));
      final edit = d.startHere()!;
      expect(edit.steps.map((s) => s['kind']), isNot(contains('middle')));
      expect(d.base, near(Vector3(500, 0, 0)));
    });

    test('start here, then done: the plane is where the user was drawing', () {
      final h = Hand(), d = h.drawing;
      draw(h, y, '1000');
      d.setPlane(SketchPlane.front);
      h.towards(x);
      h.type('500');
      h.walk();
      h.send(d.startHere());
      h.pointer.drawingChanged();
      h.finish();
      expect(h.state.points, hasLength(1));
      expect(d.planeAt, near(Vector3(0, 1000, 0)));
    });

    test('two points in one place: no line of no length', () {
      final h = Hand(state: loose({'a': [500, 0, 0], 'b': [500, 0, 0], 'c': [500, 800, 0]}, [('b', 'c')])), d = h.drawing;
      h.swipeTo(Vector3(500, 800, 0));
      h.tap();
      // Down to that place; it takes the first of the two, over the line that is there.
      h.swipeTo(Vector3(500, 0, 0));
      h.tap();
      h.towards(x);
      h.walk();
      h.swipeTo(Vector3(500, 0, 0));
      h.tap();
      expect(d.note, 'Move in a direction first');
      expect(h.state.lines, hasLength(1));
    });

    test('a typed distance to a point that is there is kept when nothing fixes it', () {
      final h = Hand(state: loose({'a': [0, 200, 0], 'b': [0, 1200, 0]}, [('a', 'b')]));
      h.swipeTo(Vector3(0, 500, 0));
      h.type('1000');
      h.tap();
      expect(h.drawing.startId, 'b');
      expect(h.state.sizes.single.toJson(), containsPair('value', 1000.0));
    });

    test('going back over two lines lays no third, and closes nothing', () {
      final h = Hand();
      draw(h, x, '1000');
      draw(h, x, '1000');
      h.swipeTo(Vector3.zero());
      h.tap();
      expect(h.state.lines, hasLength(2));
      expect(h.drawing.isDrawing, isTrue);
      expect(h.drawing.note, '');
    });

    test('a line over part of another is not drawn, and the view says why', () {
      final h = Hand();
      draw(h, x, '1000');
      h.finish();
      h.swipeTo(Vector3.zero());
      h.tap();
      h.towards(x);
      h.type('1500');
      expect(h.pointer.says, 'A line is already there part of the way. Go to its end first');
      h.tap();
      expect(h.state.lines, hasLength(1));
    });

    test('walk onto a point: what follows is measured from that one', () {
      final h = Hand(state: loose({'a': [900, 300, -400]}));
      h.swipeTo(Vector3.zero());
      h.tap();
      h.swipeTo(Vector3(900, 300, -400));
      h.walk();
      h.towards(y);
      h.type('500');
      expect(h.pointer.keeps, 'Will keep: in line with the point, the distance');
      h.tap();
      expect(h.state.relations.single.points.first, 'a');
      expect(h.state.sizes.single.points.first, 'a');
    });

    test('an axis lock lasts one line', () {
      final h = Hand(), d = h.drawing;
      d.setLock(1);
      h.towards(x + y * 0.5);
      expect(h.pointer.says, 'Tap: line along Y');
      h.tap();
      expect(d.lock, isNull);
    });
  });

  group('the plane', () {
    test('Tab turns on the one that faces the user, goes round, and turns it off', () {
      final h = Hand(), d = h.drawing;
      final seen = <String?>[];
      for (var i = 0; i < 5; i++) {
        d.tab(h.pointer.aim);
        seen.add(d.plane?.name);
      }
      expect(seen, ['XY', 'YZ', 'XZ', null, 'XY']);
      h.towards(x + y);
      h.type('5');
      d.tab(h.pointer.aim);
      expect(d.field, 1);
      expect(d.plane!.name, 'XY');
    });

    test('after a Pull it is still where the user was drawing', () {
      final h = Hand(), d = h.drawing;
      d.setPlane(SketchPlane.front);
      draw(h, y, '1000');
      draw(h, x, '800');
      h.finish();
      final at = d.planeAt;
      expect(at.z, 0);
      h.pointer.startPull();
      d.setCopies(3);
      h.towards(-z);
      h.type('900');
      h.tap();
      expect(d.plane, same(SketchPlane.front));
      expect(d.planeAt, near(at));
      // So the front of the frame can be drawn on.
      h.swipeTo(Vector3(330, 250, 0));
      expect(h.pointer.says, 'Pull or Mirror these, or tap to start here');
      h.tap();
      expect(d.base!.z, closeTo(0, 0.01));
      expect(h.state.relations.last.axes, 'z');
    });

    test('G stays on the plane in line with the point, for that one point', () {
      final h = Hand(state: loose({'a': [900, 500, -400], 'b': [200, 1200, -700]})), d = h.drawing;
      h.swipeTo(Vector3.zero());
      h.tap();
      d.setPlane(SketchPlane.front);
      h.swipeTo(Vector3(900, 500, -400));
      expect(d.otherWords(h.pointer.proposal), 'Stay on the plane');
      d.toggleOther();
      expect(h.pointer.says, 'Tap: line in line with a point off the plane');
      expect(d.otherWords(h.pointer.proposal), 'Go to the point');
      h.swipeTo(Vector3(200, 1200, -700));
      expect(h.pointer.says, 'Tap: line to a point off the plane');
    });

    test('a flat face is drawn on where it is; between runs it goes with the drawing', () {
      final ref = PlaneRefDto(faceRef: const SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 3));
      final h = Hand(parts: {'{"face_ref":{"body_id":"b","shape_type":"face","index":3}}': [Vector3(0, 0, 250), Vector3(0, 0, 1)]});
      final d = h.drawing;
      draw(h, x, '1000');
      h.finish();
      d.setPlane(SketchPlane.picked(at: Vector3(0, 0, 250), normal: Vector3(0, 0, 1), ref: ref));
      expect(d.planeAt, near(Vector3(0, 0, 250)));
      // A start that comes to nothing leaves it there.
      h.swipeTo(Vector3(300, 400, 250));
      h.tap();
      expect(d.base!.z, 250);
      expect(h.state.relations.last.kind, 'in_plane');
      h.tap();
      expect(d.isDrawing, isFalse);
      expect(d.planeAt, near(Vector3(0, 0, 250)));
      // XY goes back to where the user was drawing.
      d.setPlane(SketchPlane.front);
      expect(d.planeAt, near(Vector3(1000, 0, 0)));
    });

    test('digits for a first point on a line are the distance from its end, with a plane on too', () {
      final h = Hand(), d = h.drawing;
      draw(h, y, '1000');
      h.finish();
      d.setPlane(SketchPlane.front);
      h.swipeTo(Vector3(0, 200, 0));
      h.type('150');
      expect(d.hasTwoFields, isFalse);
      h.tap();
      expect(d.base, near(Vector3(0, 150, 0)));
      expect(d.hasTwoFields, isTrue);
    });

    test('digits for a first point elsewhere are across and up', () {
      final h = Hand(), d = h.drawing;
      draw(h, y, '1000');
      h.finish();
      d.setPlane(SketchPlane.front);
      h.swipeTo(Vector3(500, 300, 0));
      h.type('600');
      d.tab(h.pointer.aim);
      h.type('250');
      expect(d.acrossUp, isTrue);
      h.tap();
      // From where the last run ended.
      expect(d.base, near(Vector3(600, 1000 - 250, 0)));
    });
  });

  group('the server', () {
    test('a refusal goes back to before the line, and says why', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      h.towards(y);
      final edit = h.pointer.tap()!;
      expect(d.state.lines, hasLength(2));
      expect(d.waiting, 1);
      d.refused(edit, 'That does not fit');
      expect(d.state.lines, hasLength(1));
      expect(d.base, near(Vector3(1000, 0, 0)));
      expect(d.say(h.pointer.aim), 'That does not fit');
      expect(d.waiting, 0);
    });

    test('an answer keeps the lines drawn since it was asked', () {
      final h = Hand(late: 3);
      draw(h, x, '1000');
      draw(h, y, '700');
      draw(h, -z, '300');
      expect(h.server.state.lines, isEmpty);
      h.answer(1);
      expect(h.server.state.lines, hasLength(2));
      expect(h.state.lines, hasLength(3));
      h.answer();
      expect(h.state.toJson(), h.server.state.toJson());
    });

    test('undo puts back the sketch and the run', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      draw(h, y, '700');
      h.undo();
      expect(d.base, near(Vector3(1000, 0, 0)));
      expect(h.pointer.at.distanceTo(h.screen(Vector3(1000, 0, 0))), lessThan(0.01));
      h.undo();
      expect(h.state.lines, isEmpty);
      expect(d.startId, originId);
      draw(h, y, '500');
      expect(h.lines, pieces([([0, 0, 0], [0, 500, 0])]));
    });

    test('a sketch emptied some other way starts from the origin again', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      h.finish();
      expect(d.isDrawing, isFalse);
      d.replaced(Sketch3DState());
      expect(d.startId, originId);
      expect(d.selection, isEmpty);
    });

    test('the steps of one line', () {
      final h = Hand();
      draw(h, x, '1000');
      expect(h.edits.single.steps, [
        {'op': 'add_point', 'id': 'n0', 'x': 1000.0, 'y': 0.0, 'z': 0.0},
        {'op': 'add_line', 'id': 'n1', 'a': 'origin', 'b': 'n0', 'construction': false},
        {'op': 'add_relation', 'id': 'n2', 'kind': 'same', 'points': ['origin', 'n0'], 'lines': [], 'axes': 'yz', 'part': null, 'inferred': true},
        {'op': 'add_size', 'id': 'n3', 'kind': 'length', 'points': [], 'lines': ['n1'], 'axis': '', 'plane': '', 'part': null, 'value': 1000.0, 'label': null},
      ]);
    });

    test('a line drawn before a Pull is answered: undoing it leaves the copies', () {
      final h = Hand(late: 5), d = h.drawing;
      draw(h, y, '1000');
      draw(h, x, '400');
      h.finish();
      h.answer();
      h.pointer.startPull();
      h.towards(-z);
      h.type('500');
      h.tap();
      h.swipeTo(Vector3.zero());
      h.tap();
      draw(h, x, '300');
      expect(h.state.lines, hasLength(3));
      h.answer();
      expect(h.state.lines, hasLength(6));
      expect(h.edits.last.before.state.lines, hasLength(5));
      d.undo(h.edits.last);
      expect(h.state.lines, hasLength(5));
    });

    test('undoing a line does not lose a Pull that is not answered yet', () {
      final h = Hand(late: 5), d = h.drawing;
      draw(h, y, '1000');
      draw(h, x, '400');
      h.finish();
      h.answer();
      h.pointer.startPull();
      h.towards(-z);
      h.type('500');
      h.tap();
      h.swipeTo(Vector3.zero());
      h.tap();
      draw(h, x, '300');
      h.undo();
      expect(d.waiting, 1);
      expect(h.state.lines, hasLength(2));
      h.answer();
      expect(d.waiting, 0);
      expect(h.state.lines, hasLength(5));
    });

    test('a refusal after the sketch changed: the run goes on from where its point is now', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      final id = h.state.points.single.id, before = h.state;
      h.towards(y);
      final edit = h.pointer.tap()!;
      d.replaced(Sketch3DState(points: [Sketch3DPoint(id, Vector3(1200, 0, 0))], lines: before.lines, relations: before.relations));
      d.refused(edit, 'No');
      expect(d.base, near(Vector3(1200, 0, 0)));
      expect(d.cursorPlace, near(Vector3(1200, 0, 0)));
      expect(d.note, 'No');
    });

    test('a line whose point was taken away meanwhile is not shown', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      h.towards(y);
      h.pointer.tap();
      d.finish();
      d.replaced(Sketch3DState());
      expect(h.state.lines, isEmpty);
      expect(d.selection, isEmpty);
      h.pointer.startPull();
      expect(d.tool, DrawTool.draw);
    });

    test('an answer to an edit that was undone changes nothing', () {
      final h = Hand(), d = h.drawing;
      h.towards(x);
      h.type('1000');
      final first = h.pointer.tap()!;
      final late = h.server.edit(first.steps);
      d.undo(first);
      h.pointer.drawingChanged();
      h.towards(y);
      h.type('700');
      final second = h.pointer.tap()!;
      d.accepted(first, late.state, made: late.made);
      expect(d.waiting, 1);
      expect(d.base, near(Vector3(0, 700, 0)));
      d.refused(first, 'Too late');
      expect(d.note, '');
      d.accepted(second, d.state);
      expect(d.waiting, 0);
      expect(h.lines, pieces([([0, 0, 0], [0, 700, 0])]));
    });

    test('Pull and Mirror in the middle of a run give the edit that ends it', () {
      for (final mirror in [false, true]) {
        final h = Hand(), d = h.drawing;
        draw(h, x, '1000');
        h.finish();
        h.swipeTo(Vector3(400, 0, 0));
        h.tap();
        d.selection = {h.state.lines.single.id};
        final edit = mirror ? d.startMirror() : h.pointer.startPull();
        expect(edit!.steps.single['op'], 'delete');
        h.send(edit);
        expect(d.waiting, 0);
        expect(d.tool, mirror ? DrawTool.mirror : DrawTool.pull);
        expect(h.server.state.points, hasLength(1));
      }
    });

    test('a change of another kind keeps the lines still waiting, and the end goes where its point goes', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      final id = h.state.points.single.id, before = h.state;
      Sketch3DState longer(double to) => Sketch3DState(
          points: [Sketch3DPoint(id, Vector3(to, 0, 0))], lines: before.lines, relations: before.relations, sizes: before.sizes);
      d.replaced(longer(1500));
      expect(d.base, near(Vector3(1500, 0, 0)));
      // The finger's cursor went with it, so a tap finishes.
      expect(h.pointer.at.distanceTo(h.screen(Vector3(1500, 0, 0))), lessThan(0.01));
      expect(h.pointer.says, 'Tap: finish here');

      h.towards(y);
      h.type('300');
      final edit = h.pointer.tap()!;
      d.replaced(longer(1200));
      expect(h.state.lines, hasLength(2));
      expect(d.isDrawing, isTrue);
      expect(edit.before.state.points.single.at.x, 1200);
    });

    test('a walk goes with the point it is measured from', () {
      final h = Hand(), d = h.drawing;
      draw(h, x, '1000');
      final id = h.state.points.single.id, before = h.state;
      h.towards(x);
      h.type('500');
      h.walk();
      d.replaced(Sketch3DState(points: [Sketch3DPoint(id, Vector3(1400, 0, 0))], lines: before.lines, relations: before.relations));
      expect(d.base, near(Vector3(1900, 0, 0)));
      expect(d.walked.single.$1, near(Vector3(1400, 0, 0)));
      expect(d.walked.single.$2, near(Vector3(1900, 0, 0)));
      d.replaced(Sketch3DState());
      expect(d.startId, originId);
      expect(d.walked, isEmpty);
    });

    test('Pull and Mirror are one step each', () {
      final h = Hand(), d = h.drawing;
      draw(h, y, '1000');
      draw(h, x, '400');
      h.finish();
      final lines = d.selection.toList();
      h.pointer.startPull();
      d.setCopies(2);
      d.toggleJoin();
      h.towards(-z);
      h.type('500');
      h.tap();
      expect(h.edits.last.steps, [pull(lines, 'z', -500, copies: 2, join: false)]);
      expect(h.edits.last.steps.single, {'op': 'pull', 'line_ids': lines, 'axis': 'z', 'distance': -500.0, 'copies': 2, 'join': false});
      expect(d.selection, hasLength(6));
      d.startMirror();
      h.swipeTo(Vector3(200, 1000, 0));
      expect(h.pointer.says, 'Tap: mirror along X about the middle of a line');
      h.tap();
      expect(h.edits.last.steps.single, {'op': 'mirror', 'line_ids': isA<List<String>>(), 'axis': 'x', 'line_id': lines[1]});
    });
  });

  test('Snap off: nothing catches, the axes, the plane and typed sizes still hold', () {
    final h = Hand(state: loose({'a': [900, 500, 0], 'b': [900, 1100, 0]}, [('a', 'b')])), d = h.drawing;
    h.swipeTo(Vector3.zero());
    h.tap();
    d.toggleSnap();
    expect(h.pointer.says, 'Snap off. Lines still follow the axes or the plane');
    h.swipeTo(Vector3(905, 505, 0));
    expect(h.pointer.says, 'Tap: line along Z');
    d.setPlane(SketchPlane.front);
    h.swipeTo(Vector3(900, 800, 0));
    expect(h.pointer.keeps, 'Will keep: on the XY plane');
    h.type('700');
    expect(h.pointer.keeps, 'Will keep: on the XY plane, the length');
    h.tap();
    expect(h.state.points.last.at.length, closeTo(700, 0.01));
    d.finish();
    h.swipeTo(Vector3(900, 800, 0));
    expect(h.pointer.says, 'Pull or Mirror these, or tap to start here');
  });

  test('Infer off: only what is typed is kept', () {
    final h = Hand(), d = h.drawing;
    d.toggleInfer();
    draw(h, x, '1000');
    h.towards(y);
    h.tap();
    expect(h.state.relations, isEmpty);
    expect(h.state.sizes, hasLength(1));
  });

  test('Infer off: a distance that lands on the end of a sized line is not a second size', () {
    final h = Hand(), d = h.drawing;
    d.toggleInfer();
    draw(h, y, '1000');
    h.finish();
    h.swipeTo(Vector3(0, 300, 0));
    h.type('1000');
    h.tap();
    expect(d.base, near(Vector3(0, 1000, 0)));
    expect(h.edits, hasLength(1));
  });

  test('digits go into the box that shows', () {
    final h = Hand(), d = h.drawing;
    draw(h, y, '1000');
    h.finish();
    d.setPlane(SketchPlane.front);
    h.swipeTo(Vector3(500, 600, 0));
    h.type('300');
    d.tab(h.pointer.aim);
    h.type('250');
    expect(d.field, 1);
    h.swipeTo(Vector3(0, 300, 0));
    expect(d.hasTwoFields, isFalse);
    expect(d.field, 0);
    h.type('<');
    expect(d.digits.first, '30');
  });

  test('digits: seven at most, one point, and taken off again', () {
    final h = Hand(), d = h.drawing;
    h.towards(x);
    h.type('.5.');
    expect(d.digits.first, '0.5');
    h.type('<<<');
    expect(d.hasDigits, isFalse);
    h.type('123456789');
    expect(d.digits.first, '1234567');
    h.pointer.key('x');
    expect(d.digits.first, '1234567');
  });

  test('every sentence the view can say', () {
    const corner = SubShapeRefDto(bodyId: 'b', shapeType: 'vertex', index: 1), edge = SubShapeRefDto(bodyId: 'b', shapeType: 'edge', index: 2);
    final part = PartTargets(points: [
      PartPoint(Vector3(3000, 0, 0), corner, PartPointKind.corner),
      PartPoint(Vector3(3000, 700, 0), edge, PartPointKind.middle),
      PartPoint(Vector3(3000, 1400, 0), edge, PartPointKind.centre),
    ], edges: [
      PartEdge(Vector3(4000, 0, 0), Vector3(4000, 1400, 0), edge)
    ], faces: [
      PartFace(at: Vector3(5000, 0, 0), normal: Vector3(1, 0, 0), ref: const SubShapeRefDto(bodyId: 'b', shapeType: 'face', index: 3), outline: [
        Vector3(5000, 0, 0), Vector3(5000, 900, 0), Vector3(5000, 900, -900), Vector3(5000, 0, -900) //
      ])
    ]);
    final said = <String>{};

    // Drawing from nothing.
    var h = Hand();
    void hear() => said.add(h.pointer.says);
    hear();
    h.pointer.mouseTo(h.pointer.at.x, h.pointer.at.y);
    hear();
    h.drawing.pointing = Pointing.controller;
    hear();
    h.towards(x);
    hear();
    h.type('0');
    hear();
    h.type('<800');
    h.tap();
    hear();
    h.type('4');
    hear();
    h.tap();
    hear();
    h.type('<');
    h.drawing.toggleInfer();
    hear();
    h.drawing.toggleInfer();
    hear();
    h.drawing.toggleSnap();
    hear();
    h.drawing.toggleSnap();
    hear();
    h.finish();
    hear();
    h.swipeTo(Vector3.zero());
    h.tap();
    h.towards(x);
    h.type('900');
    hear();
    h.type('<<<');
    h.finish();
    h.drawing.selection = {h.state.lines.single.id};
    h.swipeTo(Vector3(300, 900, 0));
    hear();
    h.drawing.setPlane(SketchPlane.front);
    hear();
    h.drawing.setPlane(null);
    h.drawing.selection = {};
    hear();
    h.tap();
    hear();
    h.drawing.selection = {h.state.lines.single.id};
    h.drawing.startMirror();
    h.swipeTo(Vector3(300, 900, 0));
    hear();
    h.tap();
    hear();
    h.swipeTo(Vector3(400, 0, 0));
    hear();
    h.tap();
    hear();
    // About its own middle a line is its own copy.
    h.swipeTo(Vector3.zero());
    hear();
    h.tap();
    hear();
    h.pointer.startPull();
    hear();
    h.tap();
    hear();
    h.towards(-z);
    hear();
    h.type('500');
    h.tap();
    hear();

    // Aimed at one thing after another.
    h = Hand(
        part: part,
        state: loose({'a': [900, 500, -400], 'b': [900, 1400, -400], 'c': [1600, 300, -600], 'd': [1600, 300, 3000], 'e': [5200, -600, 0]}, [('a', 'b'), ('c', 'd')]));
    void at(Vector3 p) {
      h.swipeTo(p);
      hear();
    }

    h.see(always: true);
    final places = [
      Vector3.zero(), Vector3(900, 500, -400), Vector3(900, 950, -400), Vector3(900, 700, -400), Vector3(3000, 0, 0), Vector3(3000, 700, 0), //
      Vector3(3000, 1400, 0), Vector3(4000, 400, 0), Vector3(5000, 450, -450), Vector3(300, 2300, 0)
    ];
    places.forEach(at);
    h.swipeTo(Vector3(900, 700, -400));
    h.type('200');
    hear();
    h.type('<<<');
    h.swipeTo(Vector3(4000, 400, 0));
    h.type('99999');
    hear();
    h.type('<<<<<');
    h.drawing.setPlane(SketchPlane.front);
    at(Vector3(300, 2300, 0));
    h.drawing.setPlane(null);
    at(Vector3.zero());
    h.tap();
    places.forEach(at);
    at(Vector3(1600, 0, 0));
    h.drawing.setPlane(SketchPlane.front);
    at(Vector3(1600, 300, 0));
    at(Vector3(900, 500, -400));
    h.drawing.toggleOther();
    hear();
    at(Vector3(900, 950, -400));
    at(Vector3(300, 1210, 0));
    h.type('300');
    h.drawing.tab(h.pointer.aim);
    h.type('400');
    hear();
    h.drawing.setPlane(null);
    h.drawing.setLock(0);
    at(Vector3(900, 500, -400));
    h.drawing.toggleOther();
    hear();
    h.drawing.setLock(null);
    at(Vector3(5000, 0, 0));
    h.swipeTo(Vector3(0, 700, 0));
    h.walk();
    h.towards(x);
    hear();
    h.drawing.setPlane(SketchPlane.right);
    h.pointer.view = (h.pointer.view as FlatView).at(yaw: 0, pitch: 0);
    h.pointer.drawingChanged();
    hear();
    h.drawing.setPlane(null);
    h.drawing.setLock(2);
    h.pointer.swipe(60, -30);
    hear();
    h.drawing.setLock(0);
    h.pointer.drawingChanged();
    h.pointer.swipe(0, -60);
    hear();

    // Every one of them is one of these: any other wording is a mistake.
    const place = r'(the origin|an existing point|the middle of a line|a line|a corner of the part|the middle of an edge|the centre of a hole|an edge|a flat face)';
    final known = [
      r'^(Swipe|Move|Point) in a direction, then type a length$',
      r'^Now move in a direction$',
      r'^Move in a direction first$',
      r'^(Tap|Click|Pull the trigger): finish here$',
      r'^Type a length more than 0$',
      r'^Type an angle less than 360$',
      r'^Infer (on|off\. Only what you type is kept)$',
      r'^Snap (on|off\. Lines still follow the axes or the plane)$',
      r'^Pull or Mirror these, or move onto a point to draw more$',
      r'^Pull or Mirror these, or tap to start here$',
      r'^Move onto a point or a line to start$',
      r'^Nothing here yet\. Move onto a point or a line to start from\.$',
      r'^Move onto the point to mirror about$',
      r'^Move onto a point to mirror about$',
      r'^Swipe the way to pull$',
      r'^(Pulled|Mirrored)$',
      r'^Nothing new there: the lines are there already$',
      '^Tap: mirror along [XYZ] about $place\$',
      r'^Tap: pull (1 line|\d+ lines) along [XYZ](, level with a point)?$',
      '^Tap: start (at $place|on a flat face|at this place on the plane|\\d+ mm from the end of (a line|an edge))\$',
      r'^That (line|edge) is only \d+ mm long$',
      '^(Tap|Click|Pull the trigger): line (to $place|to \\d+ mm from the end of (a line|an edge)|along [XYZ](, level with a point|, meets $place)?|sloping to here)\$',
      r'^Tap: line to (a point|the middle of a line) off the plane$',
      r'^Tap: line in line with a point off the plane$',
      r'^Tap: line to where a line passes through the plane$',
      r'^Tap: line at [\d.]+°(, level with a point)?$',
      r'^Tap: line along X, in line with a point off the axis$',
      r'^Tap: line to a point off the axis$',
      r'^The YZ plane is edge on\. Turn the view, or pick another plane\.$',
      r'^Z points at you\. Turn the view to draw along it\.$',
      r'^Point along X, or take the lock off$',
      r'^A line is already there part of the way\. Go to its end first$',
    ];
    final used = <String>{};
    for (final s in said) {
      final k = known.where((k) => RegExp(k).hasMatch(s));
      expect(k, isNotEmpty, reason: 'nobody expected: "$s"');
      used.addAll(k);
    }
    expect({...known}.difference(used), isEmpty, reason: 'never said');
  });
}
