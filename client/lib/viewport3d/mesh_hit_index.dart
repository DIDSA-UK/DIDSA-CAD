import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart';

/// A picking ray in a mesh's own frame, in doubles, with a unit direction ([dx], [dy], [dz]): distances along it are world distances,
/// since a placement never scales.
class PickRay {
  const PickRay._(this.ox, this.oy, this.oz, this.dx, this.dy, this.dz);

  factory PickRay(vm.Ray ray) {
    final o = ray.origin, d = ray.direction;
    final length = math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z);
    return PickRay._(o.x, o.y, o.z, d.x / length, d.y / length, d.z / length);
  }

  final double ox, oy, oz, dx, dy, dz;
}

/// What a picked triangle needs to become a hit: its index in `MeshDto.triangleIndices`, how far along the ray it was met, and its
/// shortest side (world units).
typedef TriangleHit = ({int index, double t, double shortestSide});

/// One mesh's geometry laid out for picking. Every hover used to rebuild, transform and test every triangle, edge segment and vertex of
/// every placed part, on every pointer event; a ray now only looks at the few boxes it passes through or near. It holds the mesh's own
/// coordinates, so one index serves every placement of a part (the ray is moved instead).
///
/// Built on first use and kept for as long as the [MeshDto] itself ([of]): a recompute sends new [MeshDto]s, so an index never goes stale.
/// The trees are built separately, and only once a ray comes near the mesh.
class MeshHitIndex {
  MeshHitIndex._(this._mesh);

  static final Expando<MeshHitIndex> _cache = Expando('MeshHitIndex');

  static MeshHitIndex of(MeshDto mesh) => _cache[mesh] ??= MeshHitIndex._(mesh);

  final MeshDto _mesh;

  /// Three corners (nine floats) per triangle.
  late final BoxTree triangles = BoxTree(_trianglePositions(_mesh), 9);

  /// Two ends (six floats) per edge segment.
  late final BoxTree segments = BoxTree(Float32List.fromList(_mesh.edges.sublist(0, _mesh.edges.length ~/ 6 * 6)), 6);

  late final BoxTree vertices = BoxTree(
    Float32List.fromList([for (final v in _mesh.topologyVertices) ...v.take(3)]),
    3,
  );

  late final Map<int, List<int>> _trianglesByFace = _indicesById(_mesh.faceIds, triangles.count);
  late final Map<int, List<int>> _segmentsByEdge = _indicesById(_mesh.edgeIds, segments.count);

  /// The triangles of face [id], in mesh order.
  List<int> trianglesOfFace(int id) => _trianglesByFace[id] ?? const [];

  /// The segments of edge [id], in mesh order.
  List<int> segmentsOfEdge(int id) => _segmentsByEdge[id] ?? const [];

  static Map<int, List<int>> _indicesById(List<int> ids, int count) {
    final byId = <int, List<int>>{};
    for (var i = 0; i < ids.length && i < count; i++) {
      (byId[ids[i]] ??= []).add(i);
    }
    return byId;
  }

  static Float32List _trianglePositions(MeshDto mesh) {
    final out = Float32List(mesh.triangleIndices.length * 9);
    var k = 0;
    for (final triangle in mesh.triangleIndices) {
      for (var corner = 0; corner < 3; corner++) {
        final p = mesh.vertices[triangle[corner]];
        out[k++] = p[0];
        out[k++] = p[1];
        out[k++] = p[2];
      }
    }
    return out;
  }

  /// The nearest triangle [ray] passes through before [limit], the first in mesh order on a tie; null when there is none.
  TriangleHit? nearestTriangle(PickRay ray, {double limit = double.infinity}) {
    var bestT = limit;
    var best = -1;
    triangles.visit((box) => triangles.rayMeetsBox(box, ray, bestT), (i) {
      final t = _triangleT(ray, i * 9);
      if (t != null && (t < bestT || (t == bestT && i < best))) {
        bestT = t;
        best = i;
      }
    });
    return best < 0 ? null : (index: best, t: bestT, shortestSide: _shortestSide(best * 9));
  }

  /// Every triangle [ray] passes through, in mesh order.
  List<({int index, double t})> allTriangles(PickRay ray) {
    final hits = <({int index, double t})>[];
    triangles.visit((box) => triangles.rayMeetsBox(box, ray, double.infinity), (i) {
      final t = _triangleT(ray, i * 9);
      if (t != null) hits.add((index: i, t: t));
    });
    return hits..sort((a, b) => a.index.compareTo(b.index));
  }

  /// Whether [ray] passes through any triangle nearer than [reach].
  bool blocks(PickRay ray, double reach) {
    var blocked = false;
    triangles.visit((box) => !blocked && triangles.rayMeetsBox(box, ray, reach), (i) {
      if (blocked) return;
      final t = _triangleT(ray, i * 9);
      if (t != null && t < reach) blocked = true;
    });
    return blocked;
  }

  double _shortestSide(int o) {
    final p = triangles.positions;
    double side(int a, int b) {
      final x = p[a] - p[b], y = p[a + 1] - p[b + 1], z = p[a + 2] - p[b + 2];
      return math.sqrt(x * x + y * y + z * z);
    }

    return math.min(side(o + 3, o), math.min(side(o + 6, o + 3), side(o, o + 6)));
  }

  /// Möller-Trumbore on the triangle at offset [o]: the distance along [ray], or null for a miss or a hit behind the origin.
  double? _triangleT(PickRay ray, int o) {
    const epsilon = 1e-9;
    final p = triangles.positions;
    final x0 = p[o], y0 = p[o + 1], z0 = p[o + 2];
    final ax = p[o + 3] - x0, ay = p[o + 4] - y0, az = p[o + 5] - z0;
    final bx = p[o + 6] - x0, by = p[o + 7] - y0, bz = p[o + 8] - z0;
    final hx = ray.dy * bz - ray.dz * by, hy = ray.dz * bx - ray.dx * bz, hz = ray.dx * by - ray.dy * bx;
    final a = ax * hx + ay * hy + az * hz;
    if (a.abs() < epsilon) return null;
    final f = 1.0 / a;
    final sx = ray.ox - x0, sy = ray.oy - y0, sz = ray.oz - z0;
    final u = f * (sx * hx + sy * hy + sz * hz);
    if (u < 0.0 || u > 1.0) return null;
    final qx = sy * az - sz * ay, qy = sz * ax - sx * az, qz = sx * ay - sy * ax;
    final v = f * (ray.dx * qx + ray.dy * qy + ray.dz * qz);
    if (v < 0.0 || u + v > 1.0) return null;
    final t = f * (bx * qx + by * qy + bz * qz);
    return t <= epsilon ? null : t;
  }
}

/// A bounding-box tree over primitives of [stride] floats each (points of three).
class BoxTree {
  BoxTree(this.positions, this.stride) : count = positions.length ~/ stride;

  final Float32List positions;
  final int stride;
  final int count;

  static const int _leafSize = 8;

  /// The primitives, grouped by leaf.
  late final Int32List _order = Int32List.fromList(List.generate(count, (i) => i));

  /// Six floats per node: the low corner, then the high one.
  final List<double> _boxes = [];

  /// Two per node: a leaf's first position in [_order] and its size, or an inner node's right child and 0 (its left child is the next node).
  final List<int> _links = [];

  /// Calls [primitive] for each primitive of each leaf whose box, and every box above it, passes [enter]. The whole tree's box is tested
  /// before the tree is built, so a mesh nothing comes near costs one box.
  void visit(bool Function(int box) enter, void Function(int index) primitive) {
    if (count == 0) return;
    if (_boxes.isEmpty) _addBox(0, count);
    if (!enter(0)) return;
    if (_links.isEmpty) {
      _boxes.clear();
      _centres = _findCentres();
      _build(0, count);
      _centres = Float32List(0);
    }
    void walk(int node) {
      final link = _links[node * 2], size = _links[node * 2 + 1];
      if (size > 0) {
        for (var i = link; i < link + size; i++) {
          primitive(_order[i]);
        }
        return;
      }
      if (enter(node + 1)) walk(node + 1);
      if (enter(link)) walk(link);
    }

    walk(0);
  }

  /// Whether [ray] enters [box] no farther along than [limit].
  bool rayMeetsBox(int box, PickRay ray, double limit) {
    final o = box * 6;
    // Coordinates are single precision: a flat box (a planar face's) gets some thickness, relative to where it is.
    var near = 0.0, far = limit;
    for (var axis = 0; axis < 3; axis++) {
      final origin = axis == 0 ? ray.ox : (axis == 1 ? ray.oy : ray.oz);
      final direction = axis == 0 ? ray.dx : (axis == 1 ? ray.dy : ray.dz);
      final slack = 1e-6 * (1 + _boxes[o + axis].abs() + _boxes[o + axis + 3].abs() + origin.abs());
      final low = _boxes[o + axis] - slack, high = _boxes[o + axis + 3] + slack;
      if (direction.abs() < 1e-12) {
        if (origin < low || origin > high) return false;
        continue;
      }
      final a = (low - origin) / direction, b = (high - origin) / direction;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
      if (near > far) return false;
    }
    return true;
  }

  /// The primitives that may come within a radius of [ray], in mesh order. The radius is [radiusAt] of the distance along the ray and must
  /// not shrink with it (a number of pixels, in perspective or orthographic). Judged by each box's bounding sphere, so it may name a few
  /// too many, never too few.
  List<int> near(PickRay ray, double Function(double t) radiusAt) {
    final found = <int>[];
    visit((box) {
      final o = box * 6;
      final hx = (_boxes[o + 3] - _boxes[o]) / 2, hy = (_boxes[o + 4] - _boxes[o + 1]) / 2, hz = (_boxes[o + 5] - _boxes[o + 2]) / 2;
      final cx = _boxes[o] + hx - ray.ox, cy = _boxes[o + 1] + hy - ray.oy, cz = _boxes[o + 2] + hz - ray.oz;
      final t = cx * ray.dx + cy * ray.dy + cz * ray.dz;
      final sphere = math.sqrt(hx * hx + hy * hy + hz * hz) + 1e-6 * (1 + cx.abs() + cy.abs() + cz.abs());
      if (t + sphere <= 0) return false;
      final x = cx - t * ray.dx, y = cy - t * ray.dy, z = cz - t * ray.dz;
      return math.sqrt(x * x + y * y + z * z) - sphere <= radiusAt(t + sphere);
    }, found.add);
    return found..sort();
  }

  int _addBox(int start, int end) {
    // Plain locals rather than lists and fields: building a tree is mostly this loop and [_partition].
    final order = _order, positions = this.positions, stride = this.stride;
    var lowX = double.infinity, lowY = double.infinity, lowZ = double.infinity;
    var highX = double.negativeInfinity, highY = double.negativeInfinity, highZ = double.negativeInfinity;
    for (var i = start; i < end; i++) {
      final first = order[i] * stride;
      for (var o = first; o < first + stride; o += 3) {
        final x = positions[o], y = positions[o + 1], z = positions[o + 2];
        if (x < lowX) lowX = x;
        if (x > highX) highX = x;
        if (y < lowY) lowY = y;
        if (y > highY) highY = y;
        if (z < lowZ) lowZ = z;
        if (z > highZ) highZ = z;
      }
    }
    _boxes
      ..add(lowX)
      ..add(lowY)
      ..add(lowZ)
      ..add(highX)
      ..add(highY)
      ..add(highZ);
    return _boxes.length ~/ 6 - 1;
  }

  void _build(int start, int end) {
    final node = _addBox(start, end);
    _links
      ..add(start)
      ..add(end - start);
    if (end - start <= _leafSize) return;
    final o = node * 6;
    var axis = 0;
    for (var k = 1; k < 3; k++) {
      if (_boxes[o + k + 3] - _boxes[o + k] > _boxes[o + axis + 3] - _boxes[o + axis]) axis = k;
    }
    final centres = _centres;
    var sum = 0.0;
    for (var i = start; i < end; i++) {
      sum += centres[_order[i] * 3 + axis];
    }
    var middle = _partition(start, end, axis, sum / (end - start));
    // Nearly everything on one side (a few primitives far from the rest): halve the list, so the depth stays bounded.
    final least = (end - start) ~/ 16;
    if (middle - start <= least || end - middle <= least) {
      final sorted = _order.sublist(start, end)..sort((a, b) => centres[a * 3 + axis].compareTo(centres[b * 3 + axis]));
      _order.setRange(start, end, sorted);
      middle = (start + end) ~/ 2;
    }
    _build(start, middle);
    _links[node * 2] = _links.length ~/ 2;
    _links[node * 2 + 1] = 0;
    _build(middle, end);
  }

  /// The middle of each primitive (the mean of its points), three floats each: what a split sorts by. Only needed while building.
  Float32List _centres = Float32List(0);

  Float32List _findCentres() {
    final out = Float32List(count * 3), points = stride ~/ 3;
    for (var i = 0; i < count; i++) {
      for (var k = 0; k < stride; k++) {
        out[i * 3 + k % 3] += positions[i * stride + k] / points;
      }
    }
    return out;
  }

  /// Moves the primitives centred below [split] to the front of the range; returns where the others start.
  int _partition(int start, int end, int axis, double split) {
    final order = _order, centres = _centres;
    var i = start;
    for (var j = start; j < end; j++) {
      final primitive = order[j];
      if (centres[primitive * 3 + axis] < split) {
        order[j] = order[i];
        order[i] = primitive;
        i++;
      }
    }
    return i;
  }
}
