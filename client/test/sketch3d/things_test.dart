import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/things.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'portal.dart';

/// Lines from place to place: `l0`, `l1` ... with the ends `p0a`, `p0b` ...
Sketch3DState _loose(List<(Vector3, Vector3)> lines) => Sketch3DState(
      points: [for (final (i, (a, b)) in lines.indexed) ...[Sketch3DPoint('p${i}a', a), Sketch3DPoint('p${i}b', b)]],
      lines: [for (final i in Iterable<int>.generate(lines.length)) Sketch3DLine('l$i', 'p${i}a', 'p${i}b')],
    );

void main() {
  final skew = _loose([(Vector3(0, 0, 0), Vector3(300, 400, 0)), (Vector3(0, 0, 100), Vector3(0, 500, 100))]);

  List<String> sizes(Sketch3DState s, List<String> chosen) => [for (final z in offeredSizes(s, chosen)) sizeWords(z)];
  List<String> relations(Sketch3DState s, List<String> chosen) => [for (final r in offeredRelations(s, chosen)) relationWords(s, r)];

  test('what a sloping line can be given', () {
    expect(sizes(skew, ['l0']), ['Length, 500 mm', 'Slope on XY, 53.13°', 'Distance along X, 300 mm', 'Distance along Y, 400 mm']);
    expect(relations(skew, ['l0']), ['Along X', 'Along Y', 'On the XY plane', 'Parallel to the YZ plane', 'Parallel to the XZ plane']);
    // Its two ends say the same.
    expect(sizes(skew, ['p0a', 'p0b']), sizes(skew, ['l0']));
  });

  test('what is there already is not offered again', () {
    final p = portal();
    expect(sizes(p, ['beam']), isEmpty);
    expect(relations(p, ['beam']), isEmpty);
    expect(sizes(p, ['right']), ['Length, 400 mm']);
    expect(sizes(p, ['beam', 'right']), ['Angle, 90°']);
  });

  test('what points, and lines and points, can be given', () {
    expect(sizes(skew, ['p0b']), ['X from the origin, 300 mm', 'Y from the origin, 400 mm', 'Z from the origin, 0 mm']);
    expect(relations(skew, ['p0b']), ['Pinned']);
    expect([for (final r in offeredRelations(skew, ['p0b'], isFree: (_) => false)) r.kind], isEmpty);
    expect(relations(skew, ['p0b', 'p1b']), ['Joined', 'Same X', 'Same Y', 'Same Z']);
    expect(relations(skew, ['p0b', 'p1b', 'p1a']), ['Halfway between two points', 'Mirrored along Y']);
    expect(sizes(skew, ['p1b', 'l0']), hasLength(1));
    expect(relations(skew, ['p1b', 'l0']), ['On a line', 'On the middle of a line']);
    expect(relations(skew, ['p0a', 'l0']), isEmpty, reason: 'its own end');
    expect(relations(skew, ['l0', 'l1']), ['Parallel', 'Square', 'In one line', 'Equal length']);
    expect(offeredSizes(skew, ['origin']), isEmpty);
    expect(offeredRelations(skew, ['origin']), isEmpty);
    expect(offeredSizes(skew, ['gone']), isEmpty);
  });

  test('the middle of a mirror is only held along its axis', () {
    final s = Sketch3DState(points: [
      Sketch3DPoint('a', Vector3(0, 400, 0)),
      Sketch3DPoint('b', Vector3(600, 400, 0)),
      Sketch3DPoint('m', Vector3(300, 0, 0)),
    ], relations: const [
      Sketch3DRelation(id: 'r', kind: 'mirror', points: ['a', 'b', 'm'], axes: 'x'),
    ]);
    expect(relations(s, ['a', 'm']), contains('Same Y'));
    expect(sizes(s, ['a', 'm']), contains('Distance along Y, 400 mm'));
    expect(relations(s, ['a', 'b']), isNot(contains('Same Y')));
  });

  test('two parallel lines get the distance between them', () {
    final s = _loose([(Vector3(0, 0, 0), Vector3(300, 0, 0)), (Vector3(50, 80, 0), Vector3(350, 80, 0))]);
    expect(sizes(s, ['l0', 'l1']), ['Distance to a line, 80 mm']);
  });

  test('a slope is told both ways', () {
    const z = Sketch3DSize(id: 'z', kind: 'slope', lines: ['l0'], plane: 'front', value: 11.309932);
    expect(sizeWords(z), 'Slope on XY, 11.31°');
    expect(sizeWords(z, ratio: true), 'Slope on XY, 1 in 5');
    expect(degreesOf(ratioOf(30)), closeTo(30, 1e-9));
  });

  test('the angle at a corner is that between the lines as they leave it', () {
    final s = Sketch3DState(points: [
      Sketch3DPoint('a', Vector3(100, 0, 0)),
      Sketch3DPoint('b', Vector3(100, 0, 0) + Vector3(-50, 86.6025, 0)),
    ], lines: const [
      Sketch3DLine('one', originId, 'a'),
      Sketch3DLine('two', 'a', 'b'),
    ]);
    expect(offeredSizes(s, ['one', 'two']).single.value, closeTo(60, 1e-3));
  });

  test('the relation in place of a size of 0', () {
    Sketch3DRelation? instead(Sketch3DSize z, [double value = 0]) => relationInstead(skew, z, value);
    expect(instead(const Sketch3DSize(kind: 'length', lines: ['l0'], value: 1)), isNull);
    expect(instead(const Sketch3DSize(kind: 'along', points: ['p0a', 'p0b'], axis: 'x', value: 1))!.axes, 'x');
    expect(instead(const Sketch3DSize(kind: 'slope', lines: ['l0'], plane: 'front', value: 1))!.axes, 'y');
    expect(instead(const Sketch3DSize(kind: 'slope', lines: ['l0'], plane: 'front', value: 1), 90)!.axes, 'x');
    expect(instead(const Sketch3DSize(kind: 'angle', lines: ['l0', 'l1'], value: 1))!.kind, 'parallel');
    expect(instead(const Sketch3DSize(kind: 'to_line', points: ['p1a'], lines: ['l0'], value: 1))!.kind, 'on_line');
    // Both ends at one height would leave the leg no length.
    expect(relationInstead(portal(), const Sketch3DSize(kind: 'along', points: ['c', 'd'], axis: 'y', value: 1), 0), isNull);
  });

  test('every kind of relation and size has words of its own', () {
    for (final kind in ['on_line', 'middle', 'parallel', 'square', 'in_line', 'equal', 'in_plane', 'beside', 'square_to', 'on_edge', 'follow', 'pinned', 'mirror']) {
      expect(relationWords(skew, Sketch3DRelation(kind: kind, points: const ['p0a'], lines: const ['l0'], axes: 'x')), isNot(contains('_')), reason: kind);
    }
    for (final kind in ['length', 'along', 'slope', 'angle', 'to_line', 'to_plane']) {
      expect(sizeName(Sketch3DSize(kind: kind, points: const ['p0a', 'p0b'], axis: 'x', plane: 'top', value: 1)), isNot(contains('_')), reason: kind);
    }
  });
}
