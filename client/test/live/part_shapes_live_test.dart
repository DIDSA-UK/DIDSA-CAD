// What the 3D sketcher reads from a mesh against what a REAL backend says is there. Run as `sketch_3d_live_test.dart`; NOT run by CI.
import 'dart:math' as math;

import 'package:didsa_cad_client/api/sketch_3d_api.dart';
import 'package:didsa_cad_client/sketch3d/part_shapes.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:didsa_cad_client/sketch3d/targets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:vector_math/vector_math_64.dart';

import 'live_part.dart';

void main() {
  /// Puts a point on everything that is read from [part], and compares.
  Future<PartShapes> agrees(LivePart part, Sketch3DApi api) async {
    final shapes = PartShapes(await part.bodies());

    final steps = <Sketch3DStep>[], want = <(String, Vector3, String)>[];
    var n = 0;
    void check(Vector3 near, Vector3 at, String what, Sketch3DRelation Function(List<String>) relation) {
      final id = 'p${n++}';
      steps.addAll([addPoint(id, near), addRelation(relation([id]).named('r$id', (i) => i))]);
      want.add((id, at, what));
    }

    final off = Vector3(3, 2, 1);
    for (final p in shapes.points) {
      check(p.at + off, p.at, '${p.kind}', (points) => Sketch3DRelation(kind: 'follow', points: points, part: p.part));
    }
    for (final e in shapes.edges) {
      final at = e.a + (e.b - e.a) * 0.3;
      check(at, at, 'edge', (points) => Sketch3DRelation(kind: 'on_edge', points: points, part: Sketch3DPart(edge: e.ref)));
    }
    for (final f in shapes.faces) {
      check(f.at, f.at, 'face', (points) => Sketch3DRelation(kind: 'in_plane', points: points, part: Sketch3DPart(plane: f.plane)));
    }
    final got = await api.edit(part.id, (await api.create(part.id)).id, steps);
    var worst = 0.0;
    for (final (id, at, what) in want) {
      final apart = got.state.placeOf(id)!.distanceTo(at);
      expect(apart, lessThan(1e-6), reason: '$what $at');
      if (apart > worst) worst = apart;
    }
    // ignore: avoid_print
    print('${want.length} things, the worst $worst mm off');
    return shapes;
  }

  /// Rounds the straight edges between [ends].
  Future<void> round(LivePart part, double radius, List<(Vector3, Vector3)> ends) async {
    final edges = PartShapes(await part.bodies()).edges;
    bool at(Vector3 a, Vector3 b) => (a - b).length < 1e-6;
    await part.post('fillet-features', {
      'edge_refs': [for (final (a, b) in ends) edges.firstWhere((e) => at(e.a, a) && at(e.b, b) || at(e.a, b) && at(e.b, a)).ref.toJson()],
      'radius': radius,
    });
  }

  void live(String name, Future<void> Function(LivePart part, Sketch3DApi api) body) => test(name, () async {
        await LivePart.configure();
        final client = http.Client(), part = LivePart(client);
        await part.start();
        await body(part, Sketch3DApi(httpClient: client));
        client.close();
      }, skip: liveServer == null);

  live('corners, middles, centres, edges and faces are where the server has them', (part, api) async {
    // A block with a sloping side, a round hole and a rounded edge.
    final block = await part.outline(const [(0, 0), (200, 0), (170, 100), (0, 100)], circle: (60, 50), radius: 15.5);
    await part.extrude(block.feature, 80);
    await round(part, 12.3, [(Vector3(0, 0, 80), Vector3(0, 100, 80))]);
    final shapes = await agrees(part, api);
    expect({for (final p in shapes.points) p.kind}, PartPointKind.values.toSet());
    // The hole's two rims, and the two ends of the rounded edge.
    expect(shapes.points.where((p) => p.kind == PartPointKind.centre), hasLength(4));
    expect(shapes.faces, hasLength(6));
    expect(shapes.faces.any((f) => f.covers(Vector3(60, 50, 80))), isFalse, reason: 'the hole');
  });

  live('all is read, and right, after three rounded edges that meet', (part, api) async {
    final box = await part.outline(const [(0, 0), (100, 0), (100, 60), (0, 60)]);
    await part.extrude(box.feature, 20);
    final corner = Vector3(100, 60, 20);
    await round(part, 5, [(corner, Vector3(0, 60, 20)), (corner, Vector3(100, 0, 20)), (corner, Vector3(100, 60, 0))]);
    final shapes = await agrees(part, api);
    expect(shapes.edges, hasLength(15));
    // Of the arcs at both ends of the three rounds.
    expect(shapes.points.where((p) => p.kind == PartPointKind.centre), hasLength(6));
  });

  live('all is read, and right, when every edge is rounded', (part, api) async {
    final box = await part.outline(const [(0, 0), (100, 0), (100, 60), (0, 60)]);
    await part.extrude(box.feature, 20);
    await round(part, 3, [for (final e in PartShapes(await part.bodies()).edges) (e.a, e.b)]);
    final shapes = await agrees(part, api);
    expect(shapes.edges, hasLength(24));
    expect(shapes.points.where((p) => p.kind == PartPointKind.centre), hasLength(24));
  });

  live('a short arc is not taken for a straight edge', (part, api) async {
    // The corner at (100, 0) is 170 degrees.
    final block = await part.outline([(0, 0), (100, 0), (200, 100 * math.tan(10 * math.pi / 180)), (200, 100), (0, 100)]);
    await part.extrude(block.feature, 30);
    await round(part, 5, [(Vector3(100, 0, 0), Vector3(100, 0, 30))]);
    final shapes = await agrees(part, api);
    expect(shapes.edges.where((e) => (e.a - e.b).length < 2), isEmpty);
    // Five upright edges less one, two along the round, and five at each end.
    expect(shapes.edges, hasLength(16));
  });
}
