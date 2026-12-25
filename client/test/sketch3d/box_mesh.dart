import 'dart:convert';

import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:vector_math/vector_math_64.dart';

Map<String, dynamic> shapeRef(String type, int index, [String body = 'box']) => {'body_id': body, 'shape_type': type, 'index': index};

/// A box as `/mesh` gives it. Corner i is at x, y, z of the bits of i (1, 2, 4). The faces: 0 and 1 are low and high x, 2 and 3 y, 4 and 5 z. The
/// edges along x are 0 to 3, y 4 to 7, z 8 to 11, each four by the bits of the other two coordinates.
BodyMeshDto boxMesh(Vector3 low, Vector3 high, {String id = 'box'}) => boxesMesh([(low, high)], id: id);

BodyMeshDto boxesMesh(List<(Vector3, Vector3)> boxes, {String id = 'box'}) {
  final vertices = <List<double>>[], normals = <List<double>>[], triangles = <List<int>>[], faceIds = <int>[];
  final edges = <double>[], edgeIds = <int>[], corners = <List<double>>[], faceEdges = <List<int>>[];
  for (final (n, (low, high)) in boxes.indexed) {
    Vector3 at(int i) => Vector3((i & 1 == 0 ? low : high).x, (i & 2 == 0 ? low : high).y, (i & 4 == 0 ? low : high).z);
    corners.addAll([for (var i = 0; i < 8; i++) at(i).storage.toList()]);
    final ends = <(int, int)>[];
    for (var k = 0; k < 3; k++) {
      final a = 1 << [1, 0, 0][k], b = 1 << [2, 2, 1][k];
      for (final from in [0, a, b, a | b]) {
        ends.add((from, from | 1 << k));
      }
    }
    for (final (i, (a, b)) in ends.indexed) {
      edges.addAll([...at(a).storage, ...at(b).storage]);
      edgeIds.add(12 * n + i);
    }
    for (var k = 0; k < 3; k++) {
      final a = 1 << [1, 2, 0][k], b = 1 << [2, 0, 1][k];
      for (final side in [0, 1 << k]) {
        final way = Vector3.zero()..[k] = side == 0 ? -1 : 1;
        final round = [side, side | a, side | a | b, side | b];
        for (final t in side == 0 ? const [[0, 2, 1], [0, 3, 2]] : const [[0, 1, 2], [0, 2, 3]]) {
          triangles.add([vertices.length, vertices.length + 1, vertices.length + 2]);
          vertices.addAll([for (final i in t) at(round[i]).storage.toList()]);
          normals.addAll([for (final _ in t) way.storage.toList()]);
          faceIds.add(faceEdges.length);
        }
        faceEdges.add([for (final (i, (p, q)) in ends.indexed) if (p & 1 << k == side && q & 1 << k == side) 12 * n + i]);
      }
    }
  }
  return BodyMeshDto(
    bodyId: id,
    source: 'computed',
    mesh: MeshDto(
      vertices: vertices,
      normals: normals,
      triangleIndices: triangles,
      edges: edges,
      faceIds: faceIds,
      edgeIds: edgeIds,
      topologyVertices: corners,
      topologyVertexIds: [for (var i = 0; i < corners.length; i++) i],
      faceEdgeIds: faceEdges,
      faceIsPlanar: List.filled(faceEdges.length, true),
    ),
  );
}

/// Where the corners, edges and faces of [box] are, for a `FakeSketchServer`.
Map<String, List<Vector3>> partsOfBox(BodyMeshDto box) {
  final m = box.mesh;
  Vector3 at(List<double> p) => Vector3.array(p);
  Vector3 end(int i) => Vector3.array(m.edges.sublist(3 * i, 3 * i + 3));
  return {
    for (final (i, p) in m.topologyVertices.indexed) jsonEncode(shapeRef('vertex', i, box.bodyId)): [at(p)],
    for (var i = 0; i < m.edgeIds.length; i++) jsonEncode(shapeRef('edge', i, box.bodyId)): [end(2 * i), end(2 * i + 1)],
    for (var f = 0; f < m.faceIsPlanar.length; f++)
      jsonEncode({'face_ref': shapeRef('face', f, box.bodyId)}): [at(m.vertices[6 * f]), at(m.normals[6 * f])],
  };
}
