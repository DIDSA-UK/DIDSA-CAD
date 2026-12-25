import 'dart:convert';

import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

Sketch3DRelation same(String id, String a, String b, String axes) => Sketch3DRelation(id: id, kind: 'same', points: [a, b], axes: axes);

void main() {
  const face = {'face_ref': {'body_id': 'b1', 'shape_type': 'face', 'index': 3}}, edge = {'body_id': 'b1', 'shape_type': 'edge', 'index': 4};
  final json = {
    'points': [
      {'id': 'a', 'x': 0.0, 'y': 1000.0, 'z': 0.0},
      {'id': 'b', 'x': 500.0, 'y': 1000.0, 'z': 0.0},
    ],
    'lines': [
      {'id': 'l1', 'a': 'origin', 'b': 'a', 'construction': false},
      {'id': 'l2', 'a': 'a', 'b': 'b', 'construction': true},
    ],
    'bends': [
      {'point_id': 'a', 'radius': 25.0}
    ],
    'relations': [
      {'id': 'r1', 'kind': 'same', 'points': ['origin', 'a'], 'lines': [], 'axes': 'xz', 'part': null, 'inferred': true},
      {'id': 'r2', 'kind': 'in_plane', 'points': ['b'], 'lines': [], 'axes': '', 'part': {'plane': face}, 'inferred': false},
      for (final key in ['edge', 'vertex', 'circle_centre', 'edge_middle'])
        {'id': 'r $key', 'kind': key == 'edge' ? 'on_edge' : 'follow', 'points': ['b'], 'lines': [], 'axes': '', 'part': {key: edge}, 'inferred': false},
    ],
    'sizes': [
      {'id': 's1', 'kind': 'length', 'points': [], 'lines': ['l1'], 'axis': '', 'plane': '', 'part': null, 'value': 1000.0, 'label': null},
      {'id': 's2', 'kind': 'to_plane', 'points': ['b'], 'lines': [], 'axis': '', 'plane': '', 'part': {'plane': face}, 'value': 12.5, 'label': {'x': 1}},
    ],
  };

  test('from JSON and back', () {
    final state = Sketch3DState.fromJson(jsonDecode(jsonEncode(json)) as Map<String, dynamic>);
    expect(state.toJson(), json);
    expect(state.placeOf(originId), Vector3.zero());
    expect(state.placeOf('nobody'), isNull);
    expect(Sketch3DState.fromJson(const {}).toJson(), Sketch3DState().toJson());
  });

  test('deleting takes what is on a deleted thing too', () {
    final state = Sketch3DState.fromJson(json);
    final left = withDrawn(state, [delete(['b'])])!;
    expect(left.points.map((p) => p.id), ['a']);
    expect(left.lines.map((l) => l.id), ['l1']);
    expect(left.relations.map((r) => r.id), ['r1']);
    expect(left.sizes.map((s) => s.id), ['s1']);
    expect(withDrawn(left, [delete(['a'])])!.bends, isEmpty);
    expect(withDrawn(state, [pull(['l1'], 'x', 100)]), isNull);
  });

  group('what holds what', () {
    Sketch3DState state({List<Sketch3DRelation> relations = const [], List<Sketch3DSize> sizes = const []}) => Sketch3DState(
          points: [for (final id in ['a', 'b', 'c', 'm']) Sketch3DPoint(id, Vector3.zero())],
          lines: const [Sketch3DLine('l', 'a', 'b'), Sketch3DLine('k', 'b', 'c')],
          relations: relations,
          sizes: sizes,
        );
    const length = Sketch3DSize(id: 's', kind: 'length', lines: ['l'], value: 100);

    test('shared coordinates go from point to point', () {
      final f = state(relations: [same('1', originId, 'a', 'xz'), same('2', 'a', 'b', 'yz')]).fixed;
      expect([for (var k = 0; k < 3; k++) f.shared(k, originId, 'b')], [false, false, true]);
      expect(f.known(2, 'b', originId), isTrue);
      expect(f.known(0, 'b', originId), isFalse);
    });

    test('a length on a line along an axis fixes that axis; on a free line it does not', () {
      final f = state(relations: [same('2', 'a', 'b', 'yz')], sizes: [length]).fixed;
      expect(f.known(0, 'a', 'b'), isTrue);
      expect(f.shared(0, 'a', 'b'), isFalse);
      expect([for (var k = 0; k < 3; k++) state(sizes: [length]).fixed.known(k, 'a', 'b')], [false, false, false]);
    });

    test('a length and a slope fix both ways; a slope and one of them the other', () {
      const slope = Sketch3DSize(id: 't', kind: 'slope', lines: ['l'], plane: 'front', value: 30);
      final z = same('2', 'a', 'b', 'z');
      expect(state(relations: [z], sizes: [length, slope]).fixed.known(1, 'a', 'b'), isTrue);
      expect(state(relations: [z], sizes: [slope]).fixed.known(1, 'a', 'b'), isFalse);
      const along = Sketch3DSize(id: 'u', kind: 'along', points: ['a', 'b'], axis: 'x', value: 30);
      expect(state(sizes: [slope, along]).fixed.known(1, 'a', 'b'), isTrue);
      expect(state(sizes: [slope, along]).fixed.known(2, 'a', 'b'), isFalse);
    });

    test('a point on a line shares what its ends share; the middle knows what they know', () {
      final yz = same('2', 'a', 'b', 'yz');
      final on = state(relations: [yz, const Sketch3DRelation(id: '3', kind: 'on_line', points: ['m'], lines: ['l'])], sizes: [length]).fixed;
      expect([for (var k = 0; k < 3; k++) on.known(k, 'm', 'a')], [false, true, true]);
      final middle = state(relations: [yz, const Sketch3DRelation(id: '3', kind: 'middle', points: ['m'], lines: ['l'])], sizes: [length]).fixed;
      expect(middle.known(0, 'm', 'a'), isTrue);
    });

    test('pinned, following and mirrored points', () {
      final f = state(relations: const [
        Sketch3DRelation(id: '1', kind: 'pinned', points: ['a']),
        Sketch3DRelation(id: '2', kind: 'follow', points: ['b']),
        Sketch3DRelation(id: '3', kind: 'mirror', points: ['a', 'c', 'm'], axes: 'x'),
      ]).fixed;
      expect(f.known(0, 'a', 'b'), isTrue);
      expect([for (var k = 0; k < 3; k++) f.shared(k, 'a', 'c')], [false, true, true]);
      expect(f.known(0, 'a', 'c'), isFalse);
      // With the original and the middle fixed, so is the copy.
      final fixed = state(relations: const [
        Sketch3DRelation(id: '1', kind: 'pinned', points: ['a']),
        Sketch3DRelation(id: '2', kind: 'follow', points: ['m']),
        Sketch3DRelation(id: '3', kind: 'mirror', points: ['a', 'c', 'm'], axes: 'x'),
      ]).fixed;
      expect(fixed.known(0, 'c', originId), isTrue);
    });
  });

  test('numbers', () {
    expect([0.07, 1.0, 1.4, 5.0, 7.0, 0.0].map(niceStep), [0.1, 1, 2, 5, 10, 1]);
    expect([1200.0, 0.5, 33.33, -0.01, 100.0].map(plainNumber), ['1200', '0.5', '33.3', '0', '100']);
    expect(roundTo(0.29, 0.1), 0.3);
  });
}
