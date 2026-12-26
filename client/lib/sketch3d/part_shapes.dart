import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math_64.dart';

import '../api/document_api_client.dart' show BodyMeshDto, MeshDto, PlaneRefDto, SubShapeRefDto;
import 'aim.dart';
import 'geometry.dart';
import 'targets.dart';
import 'view_fit.dart';

/// A flat face as its triangles have it, so holes and round borders count too.
class MeshFace extends PartFace {
  MeshFace._({required super.at, required super.normal, required super.ref, required this.borders, required this.corners, required List<Vector3> triangles})
      : _triangles = triangles {
    for (final p in _triangles) {
      Vector3.min(_low, p, _low);
      Vector3.max(_high, p, _high);
    }
  }

  /// Its edges, to draw it with. A round one is many short pieces.
  final List<(Vector3, Vector3)> borders;

  /// Places to measure from on it: the ends of its straight edges and the centres of its round ones. Can be empty.
  final List<Vector3> corners;

  /// Three places for each.
  final List<Vector3> _triangles;
  final Vector3 _low = Vector3.all(double.infinity), _high = Vector3.all(double.negativeInfinity);

  /// How far [p] is from the box around it.
  double _boxGap(Vector3 p) {
    var sum = 0.0;
    for (var k = 0; k < 3; k++) {
      final off = math.max(0.0, math.max(_low[k] - p[k], p[k] - _high[k]));
      sum += off * off;
    }
    return math.sqrt(sum);
  }

  @override
  bool covers(Vector3 p) {
    if (_boxGap(p) > samePlace) return false;
    for (var i = 0; i < _triangles.length; i += 3) {
      final a = _triangles[i], b = _triangles[i + 1], c = _triangles[i + 2];
      final n = (b - a).cross(c - a), l = n.length;
      if (l < 1e-12) continue;
      double inside(Vector3 from, Vector3 to) => (to - from).cross(p - from).dot(n) / l / (to - from).length;
      if (inside(a, b) >= -samePlace && inside(b, c) >= -samePlace && inside(c, a) >= -samePlace) return true;
    }
    return false;
  }
}

/// A plane feature of the part. It has no end, but it is shown and tapped as a square around [at].
class PartPlane {
  PartPlane({required this.at, required Vector3 normal, required this.ref}) : normal = normal.normalized();

  /// As the server has it.
  factory PartPlane.fromFeature(String id, List<double> origin, List<double> normal) =>
      PartPlane(at: Vector3.array(origin), normal: Vector3.array(normal), ref: PlaneRefDto(planeFeatureId: id));

  final Vector3 at;
  final Vector3 normal;
  final PlaneRefDto ref;

  List<Vector3> corners(double half) {
    final [x, y] = squareTo(normal);
    return [for (final (u, v) in const [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)]) at + x * (u * half) + y * (v * half)];
  }

  bool _covers(Vector3 p, double half) => squareTo(normal).every((way) => (p - at).dot(way).abs() <= half);
}

/// What a 3D sketch can follow of the bodies in view, read from their meshes. Reading waits until it is first asked for something.
///
/// The mesh says which edges are straight or round ([MeshDto.edgeKinds]). An arc of less than about 30 degrees has too few points to find its centre
/// from, and is left out. An older server does not say it, nor its own numbers for the edges. What that leaves in doubt is left out too: a wrong
/// number would tie the sketch to another edge. That is an arc of less than about 60 degrees, a short edge along a round face that is not a
/// cylinder, and every edge that comes after a face which can have a tip: see [_Read._edgesToTrust].
class PartShapes {
  PartShapes(this._bodies);

  static final PartShapes none = PartShapes(const []);

  final List<BodyMeshDto> _bodies;

  late final _Read _read = _Read(_bodies);

  bool get isEmpty => _bodies.isEmpty;

  List<PartPoint> get points => _read.points;
  List<PartEdge> get edges => _read.edges;
  List<MeshFace> get faces => _read.faces;

  /// More than this near one place can not be told apart by a user anyway.
  static const int _most = 40, _enough = 12;

  /// What the drawing rules may catch for [aim]: what is within reach of it, and what is near [to], where the piece from [from] will end
  /// without the part: that can be some way from the cursor. Only what can be seen.
  PartTargets near(SketchView view, Aim aim, {Vector3? from, Vector3? to}) {
    if (isEmpty) return PartTargets.none;
    final points = _pointsNear(view, aim, 1), edges = _edgesNear(view, aim, 1), faces = <MeshFace>[];
    if (_hit(aim)?.$2 case final face?) faces.add(face);
    if (from != null && to != null && to.distanceTo(from) > samePlace) {
      final within = 2 * aim.reachAt(to), unit = (to - from).normalized(), found = _Nearest(_most);
      for (final (i, e) in _read.edges.indexed) {
        final gap = _onEdge(e, to).distanceTo(to);
        if (gap <= within && !edges.contains(e)) found.add(gap, i);
      }
      edges.addAll([
        for (final i in found.found)
          if (_isSeen(view, _onEdge(_read.edges[i], to))) _read.edges[i],
      ]);
      for (final f in _read.faces) {
        if (faces.contains(f) || f._boxGap(to) > within) continue;
        final towards = unit.dot(f.normal);
        if (towards.abs() < 1e-6) continue;
        final at = from + unit * ((f.at - from).dot(f.normal) / towards);
        if (at.distanceTo(to) <= within && f.covers(at) && _isSeen(view, at)) faces.add(f);
      }
    }
    return PartTargets(points: points, edges: edges, faces: faces);
  }

  /// What of the part is at a place on the screen: a corner, middle or centre, then a straight edge, then a flat face. [slack]: pixels more, for a finger.
  Caught? at(SketchView view, Vector2 place, {double slack = 0}) {
    if (isEmpty) return null;
    final aim = view.aimAt(place), more = slack / reachPixels;
    if (_pointsNear(view, aim, Reach.middle + more) case [...final all] when all.isNotEmpty) {
      final p = all.reduce((a, b) => aim.gap(b.at) < aim.gap(a.at) - 1e-6 ? b : a);
      return Caught(p.at, partPoint: p);
    }
    if (_edgesNear(view, aim, Reach.line + more) case [...final all] when all.isNotEmpty) {
      double gap(PartEdge e) => aim.gap(_placeOn(e, aim));
      final e = all.reduce((a, b) => gap(b) < gap(a) - 1e-6 ? b : a);
      return Caught(_placeOn(e, aim), piece: Piece(e.a, e.b, edge: e));
    }
    return switch (_hit(aim)) { (final at, final face?) => Caught(at, face: face), _ => null };
  }

  /// Where [aim] hits the part first, and the flat face there; null for a round one.
  (Vector3, MeshFace?)? hit(Aim aim) => isEmpty ? null : _hit(aim);

  (Vector3, MeshFace?)? _hit(Aim aim) {
    final o = aim.origin, d = aim.direction;
    final (t, triangle) = _read.cast(o, d, 0, double.infinity, first: false);
    if (triangle < 0) return null;
    final face = _read.faceOf[triangle];
    return (o + d * t, face < 0 ? null : _read.faces[face]);
  }

  /// Whether no body is between [p] and the viewer.
  bool _isSeen(SketchView view, Vector3 p) {
    final at = view.toScreen(p);
    if (at == null) return false;
    final way = view.aimAt(at).origin - p, l = way.length;
    // What it lies on does not hide it.
    return l <= samePlace || _read.cast(p, way / l, samePlace, l, first: true).$2 < 0;
  }

  List<PartPoint> _pointsNear(SketchView view, Aim aim, double within) {
    final found = _Nearest(_most), o = aim.origin, r = aim.right, u = aim.up, d = aim.direction, all = _read.places;
    for (var i = 0, j = 0; j < all.length; i++, j += 3) {
      final x = all[j] - o.x, y = all[j + 1] - o.y, z = all[j + 2] - o.z;
      final right = x * r.x + y * r.y + z * r.z, up = x * u.x + y * u.y + z * u.z, depth = x * d.x + y * d.y + z * d.z;
      if (depth <= 0) continue;
      final gap = math.sqrt(right * right + up * up) / aim.reach(depth);
      if (gap < within) found.add(gap, i);
    }
    final seen = <PartPoint>[];
    for (final i in found.found) {
      if (_isSeen(view, points[i].at)) seen.add(points[i]);
      if (seen.length == _enough) break;
    }
    // Of two right behind each other the rules take the first.
    return seen..sort((a, b) => a.at.dot(d).compareTo(b.at.dot(d)));
  }

  List<PartEdge> _edgesNear(SketchView view, Aim aim, double within) {
    final found = _Nearest(_most);
    for (final (i, e) in edges.indexed) {
      final gap = aim.gap(_placeOn(e, aim));
      if (gap < within) found.add(gap, i);
    }
    final seen = <(double, PartEdge)>[];
    for (final i in found.found) {
      final at = _placeOn(edges[i], aim);
      if (_isSeen(view, at)) seen.add((at.dot(aim.direction), edges[i]));
      if (seen.length == _enough) break;
    }
    return [for (final (_, e) in seen..sort((a, b) => a.$1.compareTo(b.$1))) e];
  }

  /// The place on [e] that is nearest to where [aim] goes.
  static Vector3 _placeOn(PartEdge e, Aim aim) {
    final o = aim.origin, r = aim.right, u = aim.up, a = e.a, b = e.b;
    final ax = (a.x - o.x) * r.x + (a.y - o.y) * r.y + (a.z - o.z) * r.z, ay = (a.x - o.x) * u.x + (a.y - o.y) * u.y + (a.z - o.z) * u.z;
    final dx = (b.x - a.x) * r.x + (b.y - a.y) * r.y + (b.z - a.z) * r.z, dy = (b.x - a.x) * u.x + (b.y - a.y) * u.y + (b.z - a.z) * u.z;
    final l2 = dx * dx + dy * dy, t = l2 < 1e-18 ? 0.0 : (-(ax * dx + ay * dy) / l2).clamp(0.0, 1.0);
    return Vector3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t);
  }

  static Vector3 _onEdge(PartEdge e, Vector3 p) {
    final d = e.b - e.a;
    return e.a + d * ((p - e.a).dot(d) / d.length2).clamp(0.0, 1.0);
  }
}

/// The plane feature or flat face at [place]: the one in front. [half]: half the side of a plane's square.
({Vector3 at, PartPlane? plane, MeshFace? face})? planeAt(PartShapes shapes, Iterable<PartPlane> planes, Aim aim, double half) {
  final body = shapes.hit(aim);
  PartPlane? found;
  // On top of a face the plane was put there for this.
  var depth = body == null ? double.infinity : aim.depthOf(body.$1) + samePlace;
  for (final p in planes) {
    final towards = aim.direction.dot(p.normal);
    if (towards.abs() < 1e-6) continue;
    final d = (p.at - aim.origin).dot(p.normal) / towards;
    if (d < 0 || d >= depth || !p._covers(aim.origin + aim.direction * d, half)) continue;
    found = p;
    depth = d;
  }
  if (found != null) return (at: aim.origin + aim.direction * depth, plane: found, face: null);
  return body == null ? null : (at: body.$1, plane: null, face: body.$2);
}

/// The [most] nearest of what is added.
class _Nearest {
  _Nearest(this.most);

  final int most;
  final List<double> _gaps = [];
  final List<int> found = [];

  void add(double gap, int i) {
    if (_gaps.length == most) {
      if (gap >= _gaps.last) return;
      _gaps.removeLast();
      found.removeLast();
    }
    var at = _gaps.length;
    while (at > 0 && _gaps[at - 1] > gap) {
      at--;
    }
    _gaps.insert(at, gap);
    found.insert(at, i);
  }
}

class _Read {
  _Read(List<BodyMeshDto> bodies) {
    _triangles = Float64List(9 * bodies.fold(0, (n, b) => n + b.mesh.triangleIndices.length));
    faceOf = Int32List(_triangles.length ~/ 9);
    for (final b in bodies) {
      _body(b.bodyId, b.mesh);
    }
    places = Float64List(points.length * 3);
    for (final (i, p) in points.indexed) {
      p.at.copyIntoArray(places, 3 * i);
    }
    _box();
  }

  final List<PartPoint> points = [];
  final List<PartEdge> edges = [];
  final List<MeshFace> faces = [];

  /// The places of [points], for speed.
  late final Float64List places;

  late final Float64List _triangles;

  /// For each triangle its place in [faces], or -1.
  late final Int32List faceOf;
  int _count = 0;

  static Vector3 _at(List<double> p) => Vector3(p[0], p[1], p[2]);

  void _body(String bodyId, MeshDto mesh) {
    SubShapeRefDto ref(String type, int index) => SubShapeRefDto(bodyId: bodyId, shapeType: type, index: index);
    final lines = <int, List<Vector3>>{};
    for (var i = 0; i < mesh.edgeIds.length && 6 * i + 5 < mesh.edges.length; i++) {
      final from = 6 * i;
      final line = lines[mesh.edgeIds[i]] ??= [Vector3(mesh.edges[from], mesh.edges[from + 1], mesh.edges[from + 2])];
      line.add(Vector3(mesh.edges[from + 3], mesh.edges[from + 4], mesh.edges[from + 5]));
    }
    // The edges of an imported mesh are only drawn: the server has no such edges.
    if (mesh.triangleIndices.isNotEmpty) {
      final real = {for (final ids in mesh.faceEdgeIds) ...ids};
      lines.removeWhere((id, _) => !real.contains(id));
    }
    for (var i = 0; i < mesh.topologyVertexIds.length && i < mesh.topologyVertices.length; i++) {
      points.add(PartPoint(_at(mesh.topologyVertices[i]), ref('vertex', mesh.topologyVertexIds[i]), PartPointKind.corner));
    }
    final triangles = <int, List<Vector3>>{};
    for (final (i, t) in mesh.triangleIndices.indexed) {
      if (i < mesh.faceIds.length) (triangles[mesh.faceIds[i]] ??= []).addAll([for (final v in t) _at(mesh.vertices[v])]);
    }
    bool isFlat(int face) => face < mesh.faceIsPlanar.length && mesh.faceIsPlanar[face];
    final along = {for (final MapEntry(key: face, value: its) in triangles.entries) if (!isFlat(face)) face: _wayAlong(its)};
    final kinds = mesh.edgeKinds, trusted = kinds.isEmpty ? _edgesToTrust(mesh, isFlat, along) : const <int>{};
    final beside = <int, List<int>>{};
    for (final (face, ids) in mesh.faceEdgeIds.indexed) {
      for (final id in ids) {
        (beside[id] ??= []).add(face);
      }
    }
    // A short arc has two points as well. Between two flat faces an edge is straight, and so is one that goes the way a cylinder does.
    bool isStraight(int id, Vector3 way) {
      final round = [for (final face in beside[id] ?? const <int>[]) if (!isFlat(face)) along[face]];
      return round.isEmpty || round.any((d) => d != null && d.cross(way).length <= 1e-6 * way.length);
    }

    final centres = <int, Vector3>{};
    lines.forEach((id, line) {
      final kind = kinds[id], sure = kind != null || trusted.contains(id);
      if (kind == null ? line.length > 2 : kind != 'line') {
        if (kind != null && kind != 'circle') return;
        final centre = centreOf(line, isRound: kind != null);
        if (centre == null) return;
        centres[id] = centre;
        if (sure) points.add(PartPoint(centre, ref('edge', id), PartPointKind.centre));
      } else if (sure && line.first.distanceTo(line.last) > samePlace && (kind != null || isStraight(id, line.last - line.first))) {
        edges.add(PartEdge(line.first, line.last, ref('edge', id)));
        points.add(PartPoint((line.first + line.last) * 0.5, ref('edge', id), PartPointKind.middle));
      }
    });

    final start = _count;
    for (final (i, t) in mesh.triangleIndices.indexed) {
      final corners = [for (final v in t) _at(mesh.vertices[v])];
      for (final (k, p) in corners.indexed) {
        p.copyIntoArray(_triangles, 9 * _count + 3 * k);
      }
      final face = i < mesh.faceIds.length ? mesh.faceIds[i] : -1;
      faceOf[_count++] = face >= 0 && isFlat(face) ? face : -1;
    }
    final index = <int, int>{};
    triangles.forEach((id, corners) {
      if (!isFlat(id)) return;
      // The largest triangle says best which way it faces.
      Vector3? normal;
      late Vector3 at;
      for (var i = 0; i < corners.length; i += 3) {
        final n = (corners[i + 1] - corners[i]).cross(corners[i + 2] - corners[i]);
        if (normal != null && n.length2 <= normal.length2) continue;
        normal = n;
        at = corners[i];
      }
      if (normal!.length2 < 1e-18) return;
      final its = [for (final e in id < mesh.faceEdgeIds.length ? mesh.faceEdgeIds[id] : const <int>[]) if (lines[e] case final l?) (e, l)];
      index[id] = faces.length;
      faces.add(MeshFace._(
        at: at,
        normal: normal,
        ref: ref('face', id),
        borders: [for (final (_, l) in its) for (var i = 1; i < l.length; i++) (l[i - 1], l[i])],
        corners: [
          for (final (e, l) in its)
            if (l.length == 2) ...l else if (centres[e] case final c?) c,
        ],
        triangles: corners,
      ));
    });
    for (var i = start; i < _count; i++) {
      if (faceOf[i] >= 0) faceOf[i] = index[faceOf[i]] ?? -1;
    }
  }

  /// The way a round face goes straight on: along a cylinder. Null for a face that is round in two ways, and when its triangles do not show it.
  static Vector3? _wayAlong(List<Vector3> triangles) {
    final normals = <Vector3>[], different = <Vector3>[];
    for (var i = 0; i < triangles.length; i += 3) {
      final n = (triangles[i + 1] - triangles[i]).cross(triangles[i + 2] - triangles[i]);
      if (n.length2 <= 1e-18) continue;
      n.normalize();
      normals.add(n);
      if (different.length < 3 && different.every((other) => other.distanceTo(n) > 1e-6)) different.add(n);
    }
    // Any two are square to some one way.
    if (different.length < 3) return null;
    var way = Vector3.zero();
    for (final n in normals) {
      final d = normals.first.cross(n);
      if (d.length2 > way.length2) way = d;
    }
    if (way.length < 1e-3) return null;
    way.normalize();
    return normals.every((n) => n.dot(way).abs() < 1e-6) ? way : null;
  }

  /// For an older server: the edges whose number here is the server's too. The mesh leaves out edges without length and numbers the rest on, but
  /// the server counts them: the tip of a cone, the pole of a ball, a corner where three rounded edges meet. They are only on a face that is
  /// round and no cylinder. Edges are numbered face by face, so all that are on a face before the first such one are right.
  static Set<int> _edgesToTrust(MeshDto mesh, bool Function(int face) isFlat, Map<int, Vector3?> along) => {
        for (final (_, ids) in mesh.faceEdgeIds.indexed.takeWhile((f) => isFlat(f.$1) || along[f.$1] != null)) ...ids,
      };

  // Rays. Triangles that follow each other lie near each other, so a box around every few of them saves most of the work.

  static const int _run = 32;
  late final Float64List _boxes;

  void _box() {
    final runs = (_count + _run - 1) ~/ _run;
    _boxes = Float64List(6 * runs);
    for (var r = 0; r < runs; r++) {
      for (var k = 0; k < 3; k++) {
        var low = double.infinity, high = double.negativeInfinity;
        for (var i = 9 * _run * r + k; i < math.min(9 * _run * (r + 1), 9 * _count); i += 3) {
          low = math.min(low, _triangles[i]);
          high = math.max(high, _triangles[i]);
        }
        // Something flat still has to be hit.
        _boxes[6 * r + k] = low - 1e-6;
        _boxes[6 * r + 3 + k] = high + 1e-6;
      }
    }
  }

  /// The nearest triangle that the ray from [o] along [d] hits between [near] and [far], and how far away it is; with [first] any such triangle.
  /// -1 for none.
  (double, int) cast(Vector3 o, Vector3 d, double near, double far, {required bool first}) {
    final ox = o.x, oy = o.y, oz = o.z, dx = d.x, dy = d.y, dz = d.z, t9 = _triangles, b = _boxes;
    // A nought would make 0 * infinity.
    double over(double v) => 1 / (v.abs() < 1e-12 ? 1e-12 : v);
    final ix = over(dx), iy = over(dy), iz = over(dz);
    var best = far, found = -1;
    for (var r = 0; 6 * r < b.length; r++) {
      final j = 6 * r;
      final x1 = (b[j] - ox) * ix, x2 = (b[j + 3] - ox) * ix, y1 = (b[j + 1] - oy) * iy, y2 = (b[j + 4] - oy) * iy;
      final z1 = (b[j + 2] - oz) * iz, z2 = (b[j + 5] - oz) * iz;
      var enter = x1 < x2 ? x1 : x2, leave = x1 < x2 ? x2 : x1;
      final yIn = y1 < y2 ? y1 : y2, yOut = y1 < y2 ? y2 : y1, zIn = z1 < z2 ? z1 : z2, zOut = z1 < z2 ? z2 : z1;
      if (yIn > enter) enter = yIn;
      if (zIn > enter) enter = zIn;
      if (yOut < leave) leave = yOut;
      if (zOut < leave) leave = zOut;
      if (leave < enter || leave < near || enter > best) continue;
      for (var i = r * _run; i < math.min((r + 1) * _run, _count); i++) {
        final q = 9 * i, ax = t9[q], ay = t9[q + 1], az = t9[q + 2];
        final ux = t9[q + 3] - ax, uy = t9[q + 4] - ay, uz = t9[q + 5] - az, vx = t9[q + 6] - ax, vy = t9[q + 7] - ay, vz = t9[q + 8] - az;
        final px = dy * vz - dz * vy, py = dz * vx - dx * vz, pz = dx * vy - dy * vx, det = ux * px + uy * py + uz * pz;
        // Edge on it hides nothing.
        if (det * det <= 1e-14 * (ux * ux + uy * uy + uz * uz) * (vx * vx + vy * vy + vz * vz)) continue;
        final sx = ox - ax, sy = oy - ay, sz = oz - az, u = (sx * px + sy * py + sz * pz) / det;
        // A hair wider: a ray right along where two of them meet hits one.
        if (u < -1e-9 || u > 1 + 1e-9) continue;
        final cx = sy * uz - sz * uy, cy = sz * ux - sx * uz, cz = sx * uy - sy * ux, v = (dx * cx + dy * cy + dz * cz) / det;
        if (v < -1e-9 || u + v > 1 + 1e-9) continue;
        final t = (vx * cx + vy * cy + vz * cz) / det;
        if (t <= near || t >= best) continue;
        best = t;
        found = i;
        if (first) return (t, i);
      }
    }
    return (best, found);
  }
}

/// The centre of the circle that all of [line]'s points are on, or null when they are on none, or are too few to say. [isRound]: it is known to
/// be a circle or a part of one, so three are enough.
Vector3? centreOf(List<Vector3> line, {bool isRound = false}) {
  if (line.length < (isRound ? 3 : 4)) return null;
  final last = line.length - 1, closed = line.first.distanceTo(line.last) <= samePlace;
  final a = line[0], b = line[closed ? last ~/ 3 : last ~/ 2] - a, c = line[closed ? 2 * last ~/ 3 : last] - a;
  final n = b.cross(c), n2 = n.length2;
  // In one line, for all that can be told.
  if (n2 <= 1e-12 * b.length2 * c.length2) return null;
  final to = (n.cross(b) * c.length2 + c.cross(n) * b.length2) / (2 * n2), centre = a + to, r = to.length, unit = n / math.sqrt(n2);
  for (final p in line) {
    final off = p - centre;
    if ((off.length - r).abs() > 1e-6 * r || off.dot(unit).abs() > 1e-6 * r) return null;
  }
  return centre;
}
