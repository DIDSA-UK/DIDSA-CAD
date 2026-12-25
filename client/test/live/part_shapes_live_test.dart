// What the 3D sketcher reads from a mesh against what a REAL backend says is there. Run as `sketch_3d_live_test.dart`; NOT run by CI.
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
  test('corners, middles, centres, edges and faces are where the server has them', () async {
    await LivePart.configure();
    final client = http.Client(), part = LivePart(client), api = Sketch3DApi(httpClient: client);
    await part.start();
    // A block with a sloping side, a round hole and a rounded edge.
    final block = await part.outline(const [(0, 0), (200, 0), (170, 100), (0, 100)], circle: (60, 50), radius: 15.5);
    await part.extrude(block.feature, 80);
    final first = PartShapes(await part.bodies());
    final top = first.edges.firstWhere((e) => (e.a - Vector3(0, 0, 80)).length < 1e-6 && (e.b - Vector3(0, 100, 80)).length < 1e-6 || (e.b - Vector3(0, 0, 80)).length < 1e-6 && (e.a - Vector3(0, 100, 80)).length < 1e-6);
    await part.post('fillet-features', {'edge_refs': [top.ref.toJson()], 'radius': 12.3});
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
    expect({for (final p in shapes.points) p.kind}, PartPointKind.values.toSet());
    // The hole's two rims, and the two ends of the rounded edge.
    expect(shapes.points.where((p) => p.kind == PartPointKind.centre), hasLength(4));
    expect(shapes.faces, hasLength(6));
    expect(shapes.faces.any((f) => f.covers(Vector3(60, 50, 80))), isFalse, reason: 'the hole');
    client.close();
  }, skip: liveServer == null);
}
