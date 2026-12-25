import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import '../api/document_api_client.dart' show PlaneRefDto, SubShapeRefDto;
import 'aim.dart';
import 'geometry.dart';
import 'sketch_3d_state.dart';

/// A corner of the part, the middle of a straight edge or the centre of a round one.
class PartPoint {
  const PartPoint(this.at, this.ref, this.kind);

  final Vector3 at;
  final SubShapeRefDto ref;
  final PartPointKind kind;

  Sketch3DPart get part => switch (kind) {
        PartPointKind.corner => Sketch3DPart(vertex: ref),
        PartPointKind.centre => Sketch3DPart(circleCentre: ref),
        PartPointKind.middle => Sketch3DPart(edgeMiddle: ref),
      };
}

enum PartPointKind { corner, centre, middle }

/// A straight edge of the part.
class PartEdge {
  const PartEdge(this.a, this.b, this.ref);

  final Vector3 a;
  final Vector3 b;
  final SubShapeRefDto ref;
}

/// A flat face of the part. [outline] is its outer edge, corner by corner; empty when it has no end.
class PartFace {
  PartFace({required this.at, required Vector3 normal, required this.ref, this.outline = const []}) : normal = normal.normalized();

  final Vector3 at;
  final Vector3 normal;
  final SubShapeRefDto ref;
  final List<Vector3> outline;

  PlaneRefDto get plane => PlaneRefDto(faceRef: ref);

  /// Whether [p], which is on the plane of the face, is inside its outline.
  bool covers(Vector3 p) {
    if (outline.length < 3) return true;
    final axes = squareTo(normal), x = axes[0], y = axes[1];
    final px = p.dot(x), py = p.dot(y);
    var inside = false;
    for (var i = 0, j = outline.length - 1; i < outline.length; j = i++) {
      final ax = outline[i].dot(x), ay = outline[i].dot(y), bx = outline[j].dot(x), by = outline[j].dot(y);
      if ((ay > py) != (by > py) && px < (bx - ax) * (py - ay) / (by - ay) + ax) inside = !inside;
    }
    return inside;
  }
}

/// What of the part can be caught. The screen decides what to pass in: what is visible, or near the cursor.
class PartTargets {
  const PartTargets({this.points = const [], this.edges = const [], this.faces = const []});

  static const PartTargets none = PartTargets();

  final List<PartPoint> points;
  final List<PartEdge> edges;
  final List<PartFace> faces;
}

/// A straight piece that can be drawn to: a line of the sketch or an edge of the part.
class Piece {
  const Piece(this.a, this.b, {this.line, this.edge});

  final Vector3 a;
  final Vector3 b;
  final Sketch3DLine? line;
  final PartEdge? edge;

  Vector3 get direction => b - a;
}

/// What an aim caught: exactly one of [pointId], [middleOf], [partPoint], [piece] and [face] is set.
class Caught {
  const Caught(this.at, {this.pointId, this.middleOf, this.partPoint, this.piece, this.fromA = true, this.distance = 0, this.face});

  final Vector3 at;
  final String? pointId;
  final Sketch3DLine? middleOf;
  final PartPoint? partPoint;
  final Piece? piece;

  /// For a place on a [piece] by eye: how far from which end.
  final bool fromA;
  final double distance;
  final PartFace? face;
}

/// Looks for what an [aim] catches. The first of equally near things wins: the origin, then the order of the sketch, then the part.
class Targets {
  Targets(this.state, this.part, this.aim);

  final Sketch3DState state;
  final PartTargets part;
  final Aim aim;

  late final List<Piece> pieces = [
    for (final l in state.lines)
      if ((state.placeOf(l.a), state.placeOf(l.b)) case (final a?, final b?)) Piece(a, b, line: l),
    for (final e in part.edges) Piece(e.a, e.b, edge: e),
  ];

  /// The nearest point within reach, then the nearest middle, corner or centre. [allowed] leaves some places out.
  Caught? point({bool Function(Vector3)? allowed, double pointReach = Reach.point}) {
    Caught? best;
    var gap = double.infinity;
    void look(Vector3 at, double reach, Caught Function() caught) {
      if (allowed != null && !allowed(at)) return;
      final g = aim.gap(at);
      if (g >= reach || g > gap - 1e-9) return;
      gap = g;
      best = caught();
    }

    for (final p in state.places) {
      look(p.value, pointReach, () => Caught(p.value, pointId: p.key));
    }
    if (best != null) return best;
    for (final p in pieces) {
      final middle = (p.a + p.b) * 0.5;
      if (p.line != null) look(middle, Reach.middle, () => Caught(middle, middleOf: p.line));
    }
    for (final p in part.points) {
      look(p.at, Reach.middle, () => Caught(p.at, partPoint: p));
    }
    return best;
  }

  /// The nearest line or edge within reach and the place on it, by eye: a round distance from its nearer end. With [typed] that distance is
  /// the typed one.
  Caught? onPiece({bool Function(Piece)? allowed, double? typed}) {
    Piece? best;
    var gap = double.infinity, place = 0.0;
    for (final p in pieces) {
      if (allowed != null && !allowed(p)) continue;
      final l = p.direction.length;
      if (l <= samePlace) continue;
      final q = aim.along(p.a, p.direction / l);
      if (q < 0 || q > l) continue;
      final g = aim.gap(p.a + p.direction * (q / l));
      if (g >= Reach.line || g > gap - 1e-9) continue;
      best = p;
      gap = g;
      place = q;
    }
    if (best == null) return null;
    final l = best.direction.length, fromA = place <= l / 2;
    final near = fromA ? best.a : best.b, unit = (fromA ? best.direction : -best.direction) / l;
    var q = fromA ? place : l - place;
    if (typed != null) {
      q = typed;
    } else {
      final seen = math.max(aim.seen(unit).length, 0.05);
      q = math.min(roundTo(q, niceStep(Reach.stepOnLine * aim.reachAt(best.a + best.direction * (place / l)) / seen)), l);
    }
    return Caught(near + unit * q, piece: best, fromA: fromA, distance: q);
  }

  /// The nearest flat face the aim hits.
  Caught? face() {
    Caught? best;
    var depth = double.infinity;
    for (final f in part.faces) {
      final towards = aim.direction.dot(f.normal);
      if (towards.abs() < 1e-6) continue;
      final d = (f.at - aim.origin).dot(f.normal) / towards;
      if (d < 0 || d >= depth) continue;
      final at = aim.origin + aim.direction * d;
      if (!f.covers(at)) continue;
      depth = d;
      best = Caught(at, face: f);
    }
    return best;
  }

  /// Where a ray from [from] along [unit] meets lines, edges and faces: how far, and what.
  Iterable<(double, Caught)> meets(Vector3 from, Vector3 unit) sync* {
    for (final p in pieces) {
      final d = p.direction, w = p.a - from, ed = unit.dot(d), dd = d.length2, den = dd - ed * ed;
      if (den < 1e-6 * dd || dd == 0) continue;
      final we = w.dot(unit), wd = w.dot(d), q = (we * dd - wd * ed) / den, t = (we * ed - wd) / den, l = math.sqrt(dd);
      if (q <= samePlace || t * l < -samePlace || (t - 1) * l > samePlace) continue;
      final at = from + unit * q;
      if (at.distanceTo(p.a + d * t) <= samePlace) yield (q, Caught(at, piece: p));
    }
    for (final f in part.faces) {
      final towards = unit.dot(f.normal);
      if (towards.abs() < 0.05) continue;
      final q = (f.at - from).dot(f.normal) / towards;
      if (q <= samePlace) continue;
      final at = from + unit * q;
      if (f.covers(at)) yield (q, Caught(at, face: f));
    }
  }

  /// Where a line or edge that is not in [plane] passes through it, if the aim is on that place.
  Caught? through(SketchPlane plane, Vector3 at) {
    Caught? best;
    var gap = Reach.meets;
    for (final p in pieces) {
      final a = plane.heightOf(p.a, at), b = plane.heightOf(p.b, at);
      if ((a - b).abs() <= samePlace || a * b >= 0) continue;
      final q = p.a + p.direction * (a / (a - b)), g = aim.gap(q);
      if (g >= gap - 1e-9) continue;
      gap = g;
      best = Caught(q, piece: p);
    }
    return best;
  }
}
