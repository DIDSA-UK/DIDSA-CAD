import 'dart:math' as math;

import 'package:didsa_cad_client/sketch3d/notes.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import 'portal.dart';

FlatView _view(double mmPerPixel) => FlatView(width: 390, height: 400, middle: Vector3(300, 200, 0), mmPerPixel: mmPerPixel);

void main() {
  setUpAll(TestWidgetsFlutterBinding.ensureInitialized);

  /// The corners and the middle of a label.
  List<Offset> places(Note n) => [
        for (final (i, j) in const [(0, 0), (1, 1), (1, -1), (-1, 1), (-1, -1)])
          n.middle +
              Offset(math.cos(n.angle), math.sin(n.angle)) * (n.half.dx * 0.95 * i) +
              Offset(-math.sin(n.angle), math.cos(n.angle)) * (n.half.dy * 0.95 * j),
      ];

  test('labels lie along their lines, read from the left, and never over each other', () {
    for (final mmPerPixel in [1.5, 2.5, 4.0, 8.0]) {
      final notes = placeNotes(portal(), _view(mmPerPixel));
      for (final n in notes) {
        expect(n.angle, inInclusiveRange(-math.pi / 2 - 1e-6, math.pi / 2 + 1e-6));
        for (final other in notes) {
          if (!identical(n, other)) expect(places(other).any((p) => n.contains(p)), isFalse, reason: '${n.text} and ${other.text} at $mmPerPixel');
        }
      }
    }
    final notes = placeNotes(portal(), _view(2));
    expect([for (final n in notes) if (n.isSize) n.text], ['400 mm', '600 mm']);
    expect({for (final n in notes) if (!n.isSize) n.id}, {'up1', 'level', 'up2'});
  });

  test('too small on the screen, they go; what is selected or to blame stays', () {
    expect(placeNotes(portal(), _view(60)), isEmpty);
    expect([for (final n in placeNotes(portal(), _view(60), keep: {'span', 'level'})) n.id], ['span', 'level']);
    expect(placeNotes(portal(), _view(2), sizes: true, relations: false).every((n) => n.isSize), isTrue);
  });

  test('every kind of size and relation has a place', () {
    final s = Sketch3DState(
      points: [
        Sketch3DPoint('a', Vector3(300, 200, 0)),
        Sketch3DPoint('b', Vector3(500, 0, 0)),
        Sketch3DPoint('c', Vector3(0, 300, 100)),
        Sketch3DPoint('d', Vector3(300, 400, 100)),
      ],
      lines: const [Sketch3DLine('one', originId, 'a'), Sketch3DLine('two', 'a', 'b'), Sketch3DLine('three', 'c', 'd')],
    );
    final sizes = [
      const Sketch3DSize(id: 'z', kind: 'length', lines: ['one'], value: 360),
      const Sketch3DSize(id: 'z', kind: 'along', points: [originId, 'a'], axis: 'x', value: 300),
      const Sketch3DSize(id: 'z', kind: 'slope', lines: ['one'], plane: 'front', value: 33.7),
      const Sketch3DSize(id: 'z', kind: 'angle', lines: ['one', 'two'], value: 80),
      const Sketch3DSize(id: 'z', kind: 'angle', lines: ['one', 'three'], value: 20),
      const Sketch3DSize(id: 'z', kind: 'to_line', points: ['c'], lines: ['two'], value: 200),
    ];
    for (final z in sizes) {
      final now = Sketch3DState(points: s.points, lines: s.lines, sizes: [z]);
      expect(placeNotes(now, _view(2)), hasLength(1), reason: '${z.kind} ${z.lines}');
    }
    for (final (kind, points, lines) in [
      ('same', ['a', 'd'], <String>[]),
      ('on_line', ['c'], ['two']),
      ('middle', ['c'], ['two']),
      ('parallel', <String>[], ['one', 'three']),
      ('square', <String>[], ['one', 'two']),
      ('in_line', <String>[], ['one', 'three']),
      ('equal', <String>[], ['one', 'three']),
      ('pinned', ['a'], <String>[]),
      ('mirror', ['a', 'b', 'c'], <String>[]),
      ('follow', ['b'], <String>[]),
    ]) {
      final r = Sketch3DRelation(id: 'r', kind: kind, points: points, lines: lines, axes: kind == 'same' || kind == 'mirror' ? 'x' : '');
      final now = Sketch3DState(points: s.points, lines: s.lines, relations: [r]);
      expect({for (final n in placeNotes(now, _view(2))) n.id}, {'r'}, reason: kind);
    }
  });

  test('a large sketch is placed fast enough for every frame', () {
    final s = Sketch3DState(
      points: [for (var i = 0; i < 1000; i++) Sketch3DPoint('p$i', Vector3(i % 40 * 50.0, i ~/ 40 * 50.0, 0))],
      lines: [for (var i = 0; i < 999; i++) if (i % 40 != 39) Sketch3DLine('l$i', 'p$i', 'p${i + 1}')],
      relations: [for (var i = 0; i < 999; i++) if (i % 40 != 39) Sketch3DRelation(id: 'r$i', kind: 'same', points: ['p$i', 'p${i + 1}'], axes: 'yz')],
      sizes: [for (var i = 0; i < 999; i++) if (i % 40 != 39) Sketch3DSize(id: 'z$i', kind: 'length', lines: ['l$i'], value: 50)],
    );
    placeNotes(s, _view(0.7));
    final watch = Stopwatch()..start();
    for (var i = 0; i < 10; i++) {
      placeNotes(s, _view(0.7 + i * 0.01));
    }
    // Far more than it takes, for a slow machine.
    expect(watch.elapsedMilliseconds / 10, lessThan(60));
  });
}
