import 'package:vector_math/vector_math.dart' as vm;

import 'extrude_panel.dart' show ExtrudeSide;

/// Which way an Extrude has to go to reach a newly picked end: seen from [from] (the middle of the sketch, where the Extrude starts), along
/// [along] (the way [ExtrudeSide.positive] goes) or against it.

/// The end is a flat face or a plane through [point]; it is taken to go on for ever, as the backend does.
ExtrudeSide sideOfFlatEnd({required vm.Vector3 from, required vm.Vector3 along, required vm.Vector3 point, required vm.Vector3 normal}) {
  final slope = along.dot(normal) / (along.length * normal.length);
  final gap = (point - from).dot(normal) / normal.length;
  // Edge on: it is never reached, so where it lies has to do.
  return slope.abs() < 1e-6 ? _signOf((point - from).dot(along)) : _signOf(gap / slope);
}

/// The end is a curved face with these [triangles]: the side the line through [from] meets it on, or, when that is neither or both, the side
/// its middle is on.
ExtrudeSide sideOfCurvedEnd({
  required vm.Vector3 from,
  required vm.Vector3 along,
  required List<(vm.Vector3, vm.Vector3, vm.Vector3)> triangles,
}) {
  var ahead = false, behind = false;
  final sum = vm.Vector3.zero();
  for (final (a, b, c) in triangles) {
    sum.add(a + b + c);
    final hit = _lineMeetsTriangle(from, along, a, b, c);
    if (hit != null) hit >= 0 ? ahead = true : behind = true;
  }
  if (ahead != behind) return ahead ? ExtrudeSide.positive : ExtrudeSide.negative;
  return triangles.isEmpty ? ExtrudeSide.positive : _signOf((sum / (3.0 * triangles.length) - from).dot(along));
}

ExtrudeSide _signOf(double distance) => distance < 0 ? ExtrudeSide.negative : ExtrudeSide.positive;

/// How far along [direction] from [origin] the endless line meets the triangle, or null (Moeller and Trumbore).
double? _lineMeetsTriangle(vm.Vector3 origin, vm.Vector3 direction, vm.Vector3 a, vm.Vector3 b, vm.Vector3 c) {
  final ab = b - a, ac = c - a;
  final p = direction.cross(ac);
  final det = ab.dot(p);
  if (det.abs() < 1e-12) return null;
  final t = origin - a;
  final u = t.dot(p) / det;
  if (u < 0 || u > 1) return null;
  final q = t.cross(ab);
  final v = direction.dot(q) / det;
  if (v < 0 || u + v > 1) return null;
  return ac.dot(q) / det;
}

/// Whether an edge drawn as [segments] is straight, as an Extrude's direction has to be. An edge that is not drawn counts as straight: the
/// server says so if it is not.
bool isStraightEdge(List<(vm.Vector3, vm.Vector3)> segments) {
  if (segments.isEmpty) return true;
  final start = segments.first.$1;
  final chord = segments.last.$2 - start;
  if (chord.length2 == 0) return false;
  final along = chord.normalized();
  return segments.every((s) => (s.$2 - start).cross(along).length <= 1e-3 * chord.length);
}
