/// The round corners of a 3D sketch, as the server makes them (`validate.bend_tangent`).
library;

import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart';
import 'sketch_3d_state.dart';

/// The two lines that meet at [pointId], or null when there are more, or fewer, or when they run straight on: only such a corner can be bent.
(Sketch3DLine, Sketch3DLine)? cornerLines(Sketch3DState state, String pointId) {
  final at = [for (final l in state.lines) if (l.a == pointId || l.b == pointId) l];
  if (at.length != 2) return null;
  return _angleAt(state, pointId, at[0], at[1]) == null ? null : (at[0], at[1]);
}

Vector3 _way(Sketch3DState state, String corner, Sketch3DLine l) => state.placeOf(l.a == corner ? l.b : l.a)! - state.placeOf(corner)!;

/// Half the angle between two lines at [corner]. Null when there is none to bend.
double? _angleAt(Sketch3DState state, String corner, Sketch3DLine one, Sketch3DLine two) {
  final u = _way(state, corner, one), v = _way(state, corner, two);
  final half = math.atan2(u.cross(v).length, u.dot(v)) / 2;
  return half < 1e-6 || half > math.pi / 2 - 1e-6 ? null : half;
}

double? bendRadius(Sketch3DState state, String pointId) {
  for (final b in state.bends) {
    if (b.pointId == pointId) return b.radius;
  }
  return null;
}

/// The largest radius there is room for at [pointId], beside the bends at the other ends of its lines. Null when it is not a corner to bend.
double? largestBend(Sketch3DState state, String pointId) {
  final lines = cornerLines(state, pointId);
  if (lines == null) return null;
  var room = double.infinity;
  for (final l in [lines.$1, lines.$2]) {
    final other = l.a == pointId ? l.b : l.a;
    room = math.min(room, _way(state, pointId, l).length - (_tangent(state, other) ?? 0));
  }
  return math.max(room, 0) * math.tan(_angleAt(state, pointId, lines.$1, lines.$2)!);
}

/// How far from the corner its bend begins, on both lines.
double? _tangent(Sketch3DState state, String pointId, [double? radius]) {
  final r = radius ?? bendRadius(state, pointId), lines = r == null ? null : cornerLines(state, pointId);
  return lines == null ? null : r! / math.tan(_angleAt(state, pointId, lines.$1, lines.$2)!);
}

/// One bent corner.
class RoundCorner {
  const RoundCorner(this.pointId, this.radius, this.lines, this.centre, this.arc);

  final String pointId;
  final double radius;
  final (Sketch3DLine, Sketch3DLine) lines;
  final Vector3 centre;

  /// From the first line to the second. An odd number of places, so one is its middle.
  final List<Vector3> arc;

  Vector3 get middle => arc[arc.length ~/ 2];
}

/// The arc of [radius] at a corner, or null when it can not be there.
RoundCorner? roundCorner(Sketch3DState state, String pointId, double radius) {
  final lines = cornerLines(state, pointId);
  if (lines == null || !(radius > 0)) return null;
  final corner = state.placeOf(pointId)!, half = _angleAt(state, pointId, lines.$1, lines.$2)!, back = radius / math.tan(half);
  final u = _way(state, pointId, lines.$1).normalized(), v = _way(state, pointId, lines.$2).normalized();
  final centre = corner + (u + v).normalized() * (radius / math.sin(half));
  final from = corner + u * back - centre, to = corner + v * back - centre;
  final turn = math.pi - 2 * half, steps = 2 * math.max(2, (turn / (math.pi / 16)).ceil());
  return RoundCorner(pointId, radius, lines, centre, [
    for (var i = 0; i <= steps; i++) centre + (from * math.sin(turn * (1 - i / steps)) + to * math.sin(turn * i / steps)) / math.sin(turn),
  ]);
}

/// The bends that are made. One that has no room, or whose corner is no longer one, is left out, as the server does. So is one between a line
/// and a construction line: nothing that uses the sketch gets that arc. It still takes its room.
List<RoundCorner> roundCorners(Sketch3DState state) {
  if (state.bends.isEmpty) return const [];
  final used = <String, double>{}, made = <RoundCorner>[];
  for (final b in state.bends) {
    final round = roundCorner(state, b.pointId, b.radius);
    if (round == null) continue;
    final back = _tangent(state, b.pointId, b.radius)!, lines = [round.lines.$1, round.lines.$2];
    if (lines.any((l) => (used[l.id] ?? 0) + back > _way(state, b.pointId, l).length + samePlace)) continue;
    for (final l in lines) {
      used[l.id] = (used[l.id] ?? 0) + back;
    }
    if (lines.every((l) => !l.construction)) made.add(round);
  }
  return made;
}

/// The lines that end in a bend, by id, as they are drawn from their `a` to their `b`: each with half of the arc.
Map<String, List<Vector3>> bentLines(Sketch3DState state, List<RoundCorner> corners) {
  final ends = <String, Map<String, List<Vector3>>>{};
  for (final c in corners) {
    final n = c.arc.length ~/ 2;
    // From the middle of the arc out to the line.
    (ends[c.lines.$1.id] ??= {})[c.pointId] = c.arc.sublist(0, n + 1).reversed.toList();
    (ends[c.lines.$2.id] ??= {})[c.pointId] = c.arc.sublist(n);
  }
  return {
    for (final e in ends.entries)
      if (state.lineById(e.key) case final l?)
        e.key: [
          ...e.value[l.a] ?? [state.placeOf(l.a)!],
          ...(e.value[l.b] ?? [state.placeOf(l.b)!]).reversed,
        ],
  };
}
