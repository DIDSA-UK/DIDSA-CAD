import 'dart:math' as math;

import 'package:didsa_cad_client/sketch3d/drawing.dart';
import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'hand.dart';

void main() {
  // Each frame by finger with answers at once, by finger with late answers, and on a wide screen.
  for (final (name, late, width, height) in [('a phone', 0, 390.0, 600.0), ('a phone and a slow server', 2, 390.0, 600.0), ('a wide screen', 0, 1280.0, 800.0)]) {
    group('drawn by swipes on $name:', () {
      Hand hand() => Hand(late: late, width: width, height: height);

      void all(Hand h) => h.drawing.selection = {for (final l in h.state.lines) l.id};

      test('trestle', () {
        final h = hand(), d = h.drawing;
        d.togglePlane(h.pointer.aim);
        expect(d.plane, same(SketchPlane.front));
        h.towards(Vector3(1, 2, 0));
        h.type('900');
        d.tab(h.pointer.aim);
        h.type('75');
        h.tap();
        final foot = 900 * math.cos(75 * math.pi / 180), high = 900 * math.sin(75 * math.pi / 180);
        expect(d.base, near(Vector3(foot, high, 0)));
        // Down the other side: only the angle is typed, and it stops level with the first foot.
        h.swipeTo(Vector3(2 * foot + 4, 5, 0));
        d.setField(1);
        h.type('75');
        expect(h.pointer.says, 'Tap: line at 75°, level with a point');
        expect(h.pointer.keeps, 'Will keep: on the Front plane, level with the point, the angle');
        h.tap();
        expect(d.base, near(Vector3(2 * foot, 0, 0)));
        h.tap();
        expect(d.isDrawing, isFalse);
        expect(d.selection, hasLength(2));
        // The stretcher.
        final leg = Vector3(foot, high, 0).normalized();
        h.swipeTo(leg * 310);
        expect(h.pointer.says, startsWith('Tap: start '));
        h.type('300');
        expect(h.pointer.says, 'Tap: start 300 mm from the end of a line');
        h.tap();
        expect(d.base, near(leg * 300));
        h.swipeTo(Vector3(2 * foot - leg.x * 300, leg.y * 300, 0));
        expect(h.pointer.says, 'Tap: line along X, meets a line');
        h.tap();
        h.finish();
        all(h);
        h.pointer.startPull();
        h.towards(-z);
        h.type('1200');
        expect(h.pointer.says, 'Tap: pull 3 lines along Z');
        h.tap();
        h.answer();
        final a = leg * 300, b = Vector3(2 * foot - a.x, a.y, 0);
        List<(List<num>, List<num>)> end(double z) => [
              ([0, 0, z], [foot, high, z]),
              ([foot, high, z], [2 * foot, 0, z]),
              ([a.x, a.y, z], [b.x, b.y, z]),
            ];
        expect(h.lines, pieces([...end(0), ...end(-1200), ([foot, high, 0], [foot, high, -1200])]));
        expect(d.selection, hasLength(7));
      });

      test('table', () {
        final h = hand(), d = h.drawing;
        for (final (way, digits) in [(y, '750'), (x, '1200')]) {
          h.towards(way);
          h.type(digits);
          h.tap();
        }
        h.swipeTo(Vector3(1200, 6, 0));
        expect(h.pointer.says, 'Tap: line along Y, level with a point');
        expect(h.pointer.keeps, 'Will keep: along Y, level with the point');
        h.tap();
        h.finish();
        h.pointer.startPull();
        h.towards(-z);
        h.type('600');
        h.tap();
        h.answer();
        expect(h.state.lines, hasLength(8));
        expect(d.selection, hasLength(8));
        // Low rails, 150 up from the feet, all the way round.
        h.swipeTo(Vector3(0, 160, 0));
        h.type('150');
        h.tap();
        for (final to in [Vector3(1200, 150, 0), Vector3(1200, 150, -600), Vector3(0, 150, -600)]) {
          h.swipeTo(to);
          expect(h.pointer.says, endsWith('meets a line'));
          h.tap();
          expect(d.base, near(to));
        }
        h.swipeTo(Vector3(0, 150, 0));
        expect(h.pointer.says, 'Tap: line to an existing point');
        h.tap();
        expect(h.pointer.says, 'Closed. The lines you just drew are selected.');
        expect(d.isDrawing, isFalse);
        expect(d.selection, hasLength(4));
        h.answer();
        List<(List<num>, List<num>)> round(double y) => [
              ([0, y, 0], [1200, y, 0]),
              ([1200, y, 0], [1200, y, -600]),
              ([1200, y, -600], [0, y, -600]),
              ([0, y, -600], [0, y, 0]),
            ];
        expect(
            h.lines,
            pieces([
              ...round(150),
              ...round(750),
              for (final (x, z) in [(0, 0), (1200, 0), (1200, -600), (0, -600)]) ([x, 0, z], [x, 750, z]),
            ]));
      });

      test('portal frame', () {
        final h = hand(), d = h.drawing;
        h.towards(y);
        h.type('4000');
        h.tap();
        // A rafter from two plain numbers.
        h.towards(x);
        h.type('6000');
        h.walk();
        expect(d.walked, hasLength(1));
        h.towards(y);
        h.type('1500');
        expect(h.pointer.says, 'Tap: line sloping to here');
        expect(h.pointer.keeps, 'Will keep: on the Front plane, the distance');
        h.tap();
        expect(d.base, near(Vector3(6000, 5500, 0)));
        h.towards(x);
        h.type('6000');
        h.walk();
        h.swipeTo(Vector3(12000, 4010, 0));
        expect(h.pointer.keeps, 'Will keep: on the Front plane, level with the point, the distance');
        h.tap();
        h.swipeTo(Vector3(12000, 20, 0));
        h.tap();
        h.finish();
        expect(d.selection, hasLength(4));
        h.pointer.startPull();
        d.setCopies(4);
        h.towards(-z);
        h.type('5000');
        h.tap();
        h.answer();
        expect(h.state.lines, hasLength(32));
        const frame = [(0, 0), (0, 4000), (6000, 5500), (12000, 4000), (12000, 0)];
        expect(
            h.lines,
            pieces([
              for (var n = 0; n < 5; n++)
                for (var i = 0; i < 4; i++) ([frame[i].$1, frame[i].$2, -5000 * n], [frame[i + 1].$1, frame[i + 1].$2, -5000 * n]),
              for (var n = 0; n < 4; n++)
                for (final (x, y) in frame.sublist(1, 4)) ([x, y, -5000 * n], [x, y, -5000 * (n + 1)]),
            ]));
      });

      test('support platform', () {
        final h = hand();
        for (final (way, digits) in [(y, '2500'), (x, '3000')]) {
          h.towards(way);
          h.type(digits);
          h.tap();
        }
        h.swipeTo(Vector3(3000, 10, 0));
        h.tap();
        h.finish();
        h.pointer.startPull();
        h.towards(-z);
        h.type('2000');
        h.tap();
        h.answer();
        // Two joists, a third of the way from each end.
        for (final at in [1000.0, 2000.0]) {
          h.swipeTo(Vector3(at, 2500, 0));
          h.type('1000');
          h.tap();
          h.swipeTo(Vector3(at, 2500, -2000));
          h.tap();
          h.finish();
        }
        // Knee braces, 500 along the leg and 500 along the rail.
        for (final z in [0.0, -2000.0]) {
          for (final (x, side) in [(0.0, 1), (3000.0, -1)]) {
            h.swipeTo(Vector3(x, 2050, z));
            h.type('500');
            h.tap();
            expect(h.drawing.base, near(Vector3(x, 2000, z)));
            h.swipeTo(Vector3(x + side * 450, 2500, z));
            h.type('500');
            expect(h.pointer.says, 'Tap: line to 500 mm from the end of a line');
            expect(h.pointer.keeps, 'Will keep: on that line, the distance');
            h.tap();
            h.finish();
          }
        }
        h.answer();
        expect(
            h.lines,
            pieces([
              for (final z in [0, -2000]) ...[
                ([0, 0, z], [0, 2500, z]),
                ([3000, 0, z], [3000, 2500, z]),
                ([0, 2500, z], [3000, 2500, z]),
                ([0, 2000, z], [500, 2500, z]),
                ([3000, 2000, z], [2500, 2500, z]),
              ],
              for (final x in [0, 1000, 2000, 3000]) ([x, 2500, 0], [x, 2500, -2000]),
            ]));
      });
    });
  }

  test('a finished run stays selected, and Mirror copies it about a point', () {
    final h = Hand();
    h.towards(y);
    h.type('1000');
    h.tap();
    h.towards(x);
    h.type('400');
    h.tap();
    h.finish();
    h.drawing.startMirror();
    h.swipeTo(Vector3(400, 1000, 0));
    expect(h.pointer.says, 'Tap: mirror along X about an existing point');
    h.tap();
    expect(h.lines, pieces([([0, 0, 0], [0, 1000, 0]), ([0, 1000, 0], [400, 1000, 0]), ([800, 0, 0], [800, 1000, 0]), ([800, 1000, 0], [400, 1000, 0])]));
    expect(h.drawing.tool, DrawTool.draw);
  });
}
