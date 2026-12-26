import 'dart:math' as math;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/sketch3d/part_shapes.dart';
import 'package:didsa_cad_client/sketch3d/targets.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'box_mesh.dart';
import 'hand.dart' show near;

/// From the right, above and in front.
final FlatView view = FlatView(width: 400, height: 600, middle: Vector3(150, 100, 50), mmPerPixel: 1);

final PartShapes box = PartShapes([boxMesh(Vector3.zero(), Vector3(300, 200, 100))]);

void main() {
  test('a box is read', () {
    expect(box.points.where((p) => p.kind == PartPointKind.corner), hasLength(8));
    expect(box.points.where((p) => p.kind == PartPointKind.middle), hasLength(12));
    expect(box.edges, hasLength(12));
    expect(box.faces, hasLength(6));
    for (final f in box.faces) {
      expect(f.borders, hasLength(4));
      for (final p in f.corners) {
        expect((p - f.at).dot(f.normal).abs(), lessThan(1e-9));
      }
    }
    expect(box.faces[3].normal, near(Vector3(0, 1, 0)));
    expect(box.faces[3].covers(Vector3(300, 200, 100)), isTrue, reason: 'its very corner');
    expect(box.faces[3].covers(Vector3(300.1, 200, 50)), isFalse);
  });

  test('what the box hides is not caught', () {
    PartTargets at(Vector3 p) => box.near(view, view.aimAt(view.toScreen(p)));
    expect(at(Vector3(300, 200, 100)).points.first.at, near(Vector3(300, 200, 100)));
    expect(at(Vector3(0, 200, 0)).points.map((p) => p.at), contains(near(Vector3(0, 200, 0))));
    // The one corner behind it all.
    expect(at(Vector3.zero()).points.where((p) => p.at.length < 1), isEmpty);
    expect(at(Vector3(0, 50, 0)).edges.where((e) => e.a.length < 1 || e.b.length < 1), isEmpty);
    // The face in front, not the one behind.
    expect(at(Vector3(100, 80, 100)).faces.single.at.z, 100);
  });

  test('straight from the front the near one of two corners is caught', () {
    final front = FlatView(width: 400, height: 600, middle: Vector3(150, 100, 50), mmPerPixel: 1, yaw: 0, pitch: 0);
    final got = box.near(front, front.aimAt(front.toScreen(Vector3(300, 200, 0))));
    expect(got.points.first.at, near(Vector3(300, 200, 100)));
  });

  test('a face where the line will end is caught, though the cursor is off it', () {
    final from = Vector3(700, 100, 50), to = Vector3(304, 100, 50);
    final got = box.near(view, view.aimAt(view.toScreen(Vector3(310, 160, 50))), from: from, to: to);
    expect(got.faces.map((f) => f.normal.x), contains(1));
    final behind = box.near(view, view.aimAt(view.toScreen(Vector3(-10, 160, 50))), from: Vector3(-400, 100, 50), to: Vector3(-4, 100, 50));
    expect(behind.faces.where((f) => f.normal.x < 0), isEmpty, reason: 'that side can not be seen');
  });

  group('the centre of an edge', () {
    final c = Vector3(10, 20, 30);
    List<Vector3> arc(double degrees, int n, {double across = 7}) => [
          for (var i = 0; i <= n; i++) c + Vector3(7 * math.cos(i / n * degrees * math.pi / 180), across * math.sin(i / n * degrees * math.pi / 180), 0),
        ];
    test('round, and a part of one', () {
      expect(centreOf(arc(360, 24)), near(c, 1e-9));
      expect(centreOf(arc(90, 4)), near(c, 1e-9));
    });
    test('not of an ellipse, a wave or too few points', () {
      expect(centreOf(arc(360, 24, across: 6.99)), isNull);
      expect(centreOf([for (var i = 0; i < 9; i++) Vector3(i * 1.0, math.sin(i * 1.0), 0)]), isNull);
      expect(centreOf(arc(40, 2)), isNull);
      expect(centreOf([for (var i = 0; i < 9; i++) Vector3(i * 1.0, 0, 0)]), isNull);
    });
    test('three points are enough when it is known to be round', () {
      expect(centreOf(arc(40, 2), isRound: true), near(c, 1e-9));
      expect(centreOf(arc(20, 1), isRound: true), isNull);
      expect(centreOf([for (var i = 0; i < 3; i++) Vector3(i * 1.0, 0, 0)], isRound: true), isNull);
    });
  });

  test('the drawn edges of an imported mesh are not the part\'s', () {
    final m = boxMesh(Vector3.zero(), Vector3.all(10)).mesh;
    final read = PartShapes([
      BodyMeshDto(bodyId: 'm', source: 'computed', mesh: MeshDto(vertices: m.vertices, normals: m.normals, triangleIndices: m.triangleIndices, edges: m.edges, edgeIds: m.edgeIds)),
    ]);
    expect(read.edges, isEmpty);
    expect(read.faces, isEmpty);
  });

  group('what the mesh leaves in doubt is left out:', () {
    /// A box that says its high y side, face 3, is round. Its triangles do not show how.
    final m = boxMesh(Vector3.zero(), Vector3.all(10)).mesh;
    PartShapes withRound(int face, {Map<int, String> kinds = const {}}) => PartShapes([
          BodyMeshDto(
              bodyId: 'm',
              source: 'computed',
              mesh: MeshDto(
                vertices: m.vertices,
                normals: m.normals,
                triangleIndices: m.triangleIndices,
                edges: m.edges,
                edgeIds: m.edgeIds,
                faceIds: m.faceIds,
                topologyVertices: m.topologyVertices,
                topologyVertexIds: m.topologyVertexIds,
                faceEdgeIds: m.faceEdgeIds,
                faceIsPlanar: [for (var i = 0; i < 6; i++) i != face],
                edgeKinds: kinds,
              )),
        ]);
    test('edges that may be short arcs, or have another number at the server', () {
      final read = withRound(2);
      // Of the eight edges of the first two faces, two are along the round one.
      expect(read.edges.map((e) => e.ref.index), unorderedEquals([...m.faceEdgeIds[0], ...m.faceEdgeIds[1]].where((e) => !m.faceEdgeIds[2].contains(e))));
      expect(read.points.where((p) => p.kind == PartPointKind.middle), hasLength(6));
      expect(read.points.where((p) => p.kind == PartPointKind.corner), hasLength(8));
      expect(read.faces, hasLength(5));
    });
    test('all of them when the first face is in doubt', () => expect(withRound(0).edges, isEmpty));
    test('none of them when the server says what each edge is', () {
      final read = withRound(0, kinds: {for (var e = 0; e < 12; e++) e: e == 3 ? 'circle' : e == 7 ? 'other' : 'line'});
      // Edge 3 is a short arc: two points, no centre.
      expect(read.edges.map((e) => e.ref.index), unorderedEquals([for (var e = 0; e < 12; e++) if (e != 3 && e != 7) e]));
      expect(read.points.where((p) => p.kind == PartPointKind.middle), hasLength(10));
      expect(read.points.where((p) => p.kind == PartPointKind.centre), isEmpty);
    });
  });

  test('a plane is picked in front of a face, and not behind it', () {
    PartPlane level(double y) => PartPlane(at: Vector3(150, y, 50), normal: Vector3(0, 1, 0), ref: const PlaneRefDto(planeFeatureId: 'f'));
    final aim = view.aimAt(view.toScreen(Vector3(150, 200, 50)));
    expect(planeAt(box, [level(230)], aim, 80)!.plane, isNotNull);
    expect(planeAt(box, [level(200)], aim, 80)!.plane, isNotNull, reason: 'right on the face');
    expect(planeAt(box, [level(150)], aim, 80)!.face!.normal.y, 1);
    expect(planeAt(box, [level(230)], view.aimAt(Vector2(5, 5)), 80), isNull);
  });

  test('a part of 5,000 edges takes less than 8 ms a move', () {
    final many = PartShapes([
      boxesMesh([for (var i = 0; i < 21; i++) for (var j = 0; j < 20; j++) (Vector3(i * 40.0, 0, j * 40.0), Vector3(i * 40.0 + 30, 50, j * 40.0 + 30))]),
    ]);
    expect(many.edges.length, greaterThan(5000));
    final close = FlatView(width: 400, height: 600, middle: Vector3(400, 25, 400), mmPerPixel: 1), far = close.at(mmPerPixel: 6);
    for (final (view, name) in [(close, 'close'), (far, 'far')]) {
      final times = <int>[];
      for (var i = 0; i < 60; i++) {
        final aim = view.aimAt(Vector2(100 + i * 3, 200 + i * 3)), clock = Stopwatch()..start();
        many.near(view, aim, from: Vector3(400, 300, 400), to: Vector3(400, 60 + i * 2, 400));
        times.add(clock.elapsedMicroseconds);
      }
      times.sort();
      // ignore: avoid_print
      print('$name: ${times[30]} microseconds');
      expect(times[30], lessThan(8000));
    }
  });
}
