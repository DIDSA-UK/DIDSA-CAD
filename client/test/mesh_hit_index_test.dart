import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/viewport3d/mesh_geometry.dart';
import 'package:didsa_cad_client/viewport3d/mesh_hit_index.dart';
import 'package:didsa_cad_client/viewport3d/selection_filter.dart';
import 'package:didsa_cad_client/viewport3d/selection_hit_test.dart';

/// The index must only ever make picking faster: every pick is compared with the plain loop over all the geometry.
void main() {
  const size = Size(900, 400);

  /// Scattered small triangles, some big ones over them, each its own face; their sides are the edges, their corners the vertices.
  MeshDto soup(math.Random random, {int triangles = 600}) {
    final vertices = <List<double>>[];
    final edges = <double>[];
    for (var i = 0; i < triangles; i++) {
      final reach = i % 50 == 0 ? 90.0 : 16.0;
      final at = [for (var k = 0; k < 3; k++) random.nextDouble() * 200 - 100];
      final corners = [
        for (var c = 0; c < 3; c++) [for (var k = 0; k < 3; k++) at[k] + (random.nextDouble() - 0.5) * reach],
      ];
      vertices.addAll(corners);
      for (var c = 0; c < 3; c++) {
        edges.addAll([...corners[c], ...corners[(c + 1) % 3]]);
      }
    }
    return MeshDto(
      vertices: vertices,
      normals: [for (final _ in vertices) [0, 0, 1]],
      triangleIndices: [for (var i = 0; i < triangles; i++) [i * 3, i * 3 + 1, i * 3 + 2]],
      faceIds: [for (var i = 0; i < triangles; i++) i],
      edges: edges,
      edgeIds: [for (var i = 0; i < triangles * 3; i++) i],
      topologyVertices: vertices,
      topologyVertexIds: [for (var i = 0; i < vertices.length; i++) i],
    );
  }

  List<vm.Ray> rays(math.Random random, int count) => [
        for (var i = 0; i < count; i++)
          () {
            final eye = vm.Vector3(random.nextDouble() - 0.5, random.nextDouble() - 0.5, random.nextDouble() - 0.5).normalized() * 400;
            final target = vm.Vector3.random(random) * 160 - vm.Vector3.all(80);
            return vm.Ray.originDirection(eye, target - eye);
          }(),
      ];

  void expectSameHit(HoverHit? actual, HoverHit? expected, String reason) {
    expect(actual?.entity, expected?.entity, reason: reason);
    if (expected != null) expect(actual!.rayT, closeTo(expected.rayT, 0.01), reason: reason);
  }

  for (final (view, halfHeight) in [('perspective', null), ('orthographic', 90.0)]) {
    test('picks the same vertex, edge and face as testing everything ($view)', () {
      final random = math.Random(7);
      final mesh = soup(random);
      const only = SelectionFilterState(vertex: false, edge: false, face: false, body: false);
      final found = {for (final kind in ['vertex', 'edge', 'face']) kind: 0};
      for (final ray in rays(random, 150)) {
        final expected = {
          'vertex': hitTestVertices(ray, size, topologyVerticesFromMesh(mesh), mesh.topologyVertexIds, orthographicHalfHeight: halfHeight),
          'edge': hitTestEdges(ray, size, edgeSegmentsFromMesh(mesh), mesh.edgeIds, orthographicHalfHeight: halfHeight),
          'face': hitTestFaces(ray, trianglesFromMesh(mesh), mesh.faceIds),
        };
        for (final MapEntry(key: kind, value: hit) in expected.entries) {
          final actual = hitTestMeshEntities(
            ray: ray,
            viewportSize: size,
            mesh: mesh,
            filter: only.copyWith(vertex: kind == 'vertex', edge: kind == 'edge', face: kind == 'face'),
            orthographicHalfHeight: halfHeight,
          );
          expectSameHit(actual, hit, '$kind, ray to ${ray.direction}');
          if (hit != null) found[kind] = found[kind]! + 1;
        }
      }
      expect(found.values, everyElement(greaterThan(20)), reason: 'the rays must actually hit things: $found');
    });
  }

  test('a placed part is picked where it is drawn, and the nearer of two placements wins', () {
    final random = math.Random(3);
    final mesh = soup(random, triangles: 200);
    AssemblyOccurrenceInstanceDto placed(String id, List<double> at, double degrees) => AssemblyOccurrenceInstanceDto(
          occurrencePath: [id],
          partId: 'p',
          worldTransform: RigidTransformDto(translation: at, rotationAxis: const [1, 2, 3], rotationAngleDegrees: degrees),
        );
    final instances = [placed('a', [30, 0, 0], 40), placed('b', [-40, 25, 10], 200)];
    var found = 0;
    for (final ray in rays(random, 200)) {
      HoverHit? expected;
      for (final instance in instances) {
        final at = matrix4FromRigidTransform(instance.worldTransform);
        final world = [
          for (final (a, b, c) in trianglesFromMesh(mesh)) (at.transformed3(a), at.transformed3(b), at.transformed3(c)),
        ];
        final hit = hitTestFaces(ray, world, mesh.faceIds);
        if (hit == null || (expected != null && expected.rayT <= hit.rayT)) continue;
        expected = HoverHit(
          entity: SelectionEntityRef(
            kind: SelectionEntityKind.face,
            bodyId: 'b',
            id: hit.entity.id,
            occurrenceId: instance.occurrencePath.single,
          ),
          rayT: hit.rayT,
        );
      }
      final actual = hitTestComponentInstanceEntities(
        ray: ray,
        viewportSize: size,
        instances: instances,
        geometry: [
          AssemblyBodyGeometryDto(partId: 'p', bodies: [BodyMeshDto(bodyId: 'b', source: 'computed', mesh: mesh)]),
        ],
        selectableOccurrencePaths: const {'a', 'b'},
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
      );
      expectSameHit(actual, expected, 'ray to ${ray.direction}');
      if (expected != null) found++;
    }
    expect(found, greaterThan(20));
  });

  test('looks at a small part of a big mesh, once built', () {
    final random = math.Random(11);
    final index = MeshHitIndex.of(soup(random, triangles: 5000));
    var looked = 0;
    final some = rays(random, 50);
    for (final ray in some) {
      final pick = PickRay(ray);
      index.triangles.visit((box) => index.triangles.rayMeetsBox(box, pick, double.infinity), (_) => looked++);
    }
    expect(looked / some.length, lessThan(5000 / 10));
  });

  test('one index per mesh, and an empty mesh is never hit', () {
    final mesh = soup(math.Random(1), triangles: 10);
    expect(identical(MeshHitIndex.of(mesh), MeshHitIndex.of(mesh)), isTrue);
    final empty = MeshDto(vertices: const [], normals: const [], triangleIndices: const []);
    final ray = vm.Ray.originDirection(vm.Vector3(0, 0, 50), vm.Vector3(0, 0, -1));
    expect(hitTestMeshEntities(ray: ray, viewportSize: size, mesh: empty), isNull);
  });
}
