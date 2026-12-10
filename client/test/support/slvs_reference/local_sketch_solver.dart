// Dart port of backend/app/sketch/solver.py's solve_sketch/
// _solve_sketch_once, plus each Constraint subclass's add_to_solver from
// constraints.py (constraint dispatch) - built on [SolverBuilder]/
// [NativeSolverBuilder] (solver_builder.dart) and [SlvsNativeBindings]
// (slvs_bindings.dart).
//
// Every load-bearing behaviour here is a direct, deliberate port - not a
// redesign:
//   - provisional DistanceConstraints are skipped by the dispatch loop,
//     never reaching addToSolver (mirrors solver.py's own loop-level skip).
//   - the origin Point (if present) and any per-call anchor ids are pinned
//     into the fixed solver group (drag-solve semantics).
//   - the redundancy-safe-type convergence override and provisional-DOF
//     floor (both empirically derived - see each's own doc comment) are
//     carried over verbatim, including AtMidpointConstraint's deliberate
//     exclusion from the safe list.
//   - solveSketch retries once with no anchors if an anchored solve fails
//     to converge, exactly like the backend.
//
// Frozen: this ports solver.py as it stood before the DOF plan's part 4
// (docs/bug-report-2026-12-03-sketch-dof-plan.md). The backend has since
// deleted `_residual_verified_convergence` and both type allowlists, and
// converged now means result_code 0; the override below is kept here only
// because this reference solver's own tests were written against it. The
// names it cites no longer exist in solver.py.
//
// Not yet ported: `_fix_circle_cardinal_point_signs` (solver.py) - a
// Circle-specific cardinal-point mirror-ambiguity fix. Out of scope for
// this port's initial (single Point / simple sketch) landing; flagged here
// rather than silently omitted.
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;

import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch/projector/sketch_projector.dart' show LineEndpoints;
import 'slvs_bindings.dart';
import 'solver_builder.dart';

/// Outcome of one local solve - mirrors solver.py's `SolveResult` (minus
/// `blamed_constraint_ids`, a purely UI-blame convention not needed by the
/// narrow interactive path this port currently serves).
class LocalSolveResult {
  final bool converged;
  final int dof;
  final int resultCode;
  final List<String> solverReportedFailedConstraintIds;
  final Map<String, (double, double)> solvedPoints;

  LocalSolveResult({
    required this.converged,
    required this.dof,
    required this.resultCode,
    required this.solverReportedFailedConstraintIds,
    required this.solvedPoints,
  });
}

/// Constraint types the redundancy-convergence override (below) trusts -
/// deliberately excludes [AtMidpointConstraintDto], because the backend's
/// own `test_two_at_midpoint_constraints_on_the_same_point_is_singular_
/// once_hv_ties_diagonals_together` proves the same py-slvs result code can
/// also mean a genuinely under-constrained shape (an HV-constrained
/// rectangle whose width/height/position are never actually pinned) in
/// that specific case - a blanket override would silently reintroduce that
/// false positive.
///
/// KNOWN GAP (found via this port's own Circle-soft-drag-generalization
/// validation pass - see local_solver_test.dart's own Ellipse group,
/// "major and centre both locked: dragging minor..."): solver.py carries a
/// THIRD override block (search that file for "any(isinstance(entity,
/// (Ellipse, EllipseArc))"), separate from both this one and
/// `_residual_verified_convergence`, specifically because fixing/anchoring
/// any Point of an Ellipse or EllipseArc is *always* reported redundant by
/// this py-slvs build (a Jacobian-rank artifact of any DistanceConstraint
/// whose both endpoints end up fixed, per that block's own doc comment) -
/// gated on "does this Sketch contain an Ellipse/EllipseArc entity", not on
/// Tangent/EqualRadius presence the way the override below is, and further
/// narrowed by `_ellipse_owned_at_midpoint_constraint_ids`' id-based (not
/// type-based) carve-out for that Ellipse's own two AtMidpointConstraints.
/// Not yet ported here - would need this module to learn "is there an
/// Ellipse/EllipseArc in this Sketch" and "which AtMidpointConstraint ids
/// are that Ellipse's own", neither of which a flat ConstraintDto list
/// alone carries; the caller (SketchController, which already has
/// `ellipses`/`ellipseArcs`) would need to compute and pass both through.
/// Until ported, dragging an Ellipse Point whose own confirmed-dimension
/// solve legitimately needs this override falls back to the network solve
/// exactly as it already does today (no regression - this was never
/// reachable locally before soft-drag either), just missing the same local
/// fast path Circle/Polygon/Arc already get for their own equivalent case.
bool _isRedundancySafe(ConstraintDto c) => c is! AtMidpointConstraintDto;

double _dist((double, double) a, (double, double) b) => math.sqrt(math.pow(b.$1 - a.$1, 2) + math.pow(b.$2 - a.$2, 2));

double _pointLineDistance((double, double) point, (double, double) lineStart, (double, double) lineEnd) {
  final dx = lineEnd.$1 - lineStart.$1;
  final dy = lineEnd.$2 - lineStart.$2;
  final length = math.sqrt(dx * dx + dy * dy);
  if (length < 1e-12) return _dist(point, lineStart);
  final cross = (point.$1 - lineStart.$1) * dy - (point.$2 - lineStart.$2) * dx;
  return cross.abs() / length;
}

/// Same as [_pointLineDistance], without the `.abs()` - signed by which
/// side of the line `point` currently sits on, matching the backend's own
/// `_signed_point_line_distance` (solver.py/models.py) and py-slvs's
/// underlying `addPointLineDistance`. `LineDistanceConstraintDto.distance`
/// is signed for the same reason those are (see the backend's own doc
/// comment: a plain positive magnitude fails to converge outright unless
/// it happens to match the Line's current side) - comparing it against
/// [_pointLineDistance]'s unsigned result here would flag every genuinely-
/// satisfied solve as failed.
double _signedPointLineDistance((double, double) point, (double, double) lineStart, (double, double) lineEnd) {
  final dx = lineEnd.$1 - lineStart.$1;
  final dy = lineEnd.$2 - lineStart.$2;
  final length = math.sqrt(dx * dx + dy * dy);
  if (length < 1e-12) return 0.0;
  final cross = (point.$1 - lineStart.$1) * dy - (point.$2 - lineStart.$2) * dx;
  return cross / length;
}

double _angleBetweenDegrees(
  (double, double) line1Start,
  (double, double) line1End,
  (double, double) line2Start,
  (double, double) line2End,
) {
  final dir1 = (line1End.$1 - line1Start.$1, line1End.$2 - line1Start.$2);
  final dir2 = (line2End.$1 - line2Start.$1, line2End.$2 - line2Start.$2);
  final len1 = math.sqrt(dir1.$1 * dir1.$1 + dir1.$2 * dir1.$2);
  final len2 = math.sqrt(dir2.$1 * dir2.$1 + dir2.$2 * dir2.$2);
  if (len1 < 1e-12 || len2 < 1e-12) return 0.0;
  final dot = (dir1.$1 * dir2.$1 + dir1.$2 * dir2.$2) / (len1 * len2);
  return math.acos(dot.clamp(-1.0, 1.0)) * 180 / math.pi;
}

const _residualTolerance = 1e-4;

/// Direct port of solver.py's `_residual_verified_convergence` - see that
/// function's own doc comment for why `resultCode` alone can't tell
/// "stacked redundancy, still consistent" apart from a real conflict (a
/// Polygon's own already-redundant EqualLength/EqualRadius/Angle chain plus
/// a further genuinely-implied Constraint on top, e.g. an "across flats"
/// LineDistanceConstraint between two opposite edges). [AtMidpointConstraintDto]
/// is deliberately NOT among the checkable types below (tried once,
/// reverted - see the backend's own solver.py doc comment for
/// `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`): verifying each Constraint's
/// own residual is a strictly weaker claim than "the system has no
/// remaining freedom", and an H/V-constrained rectangle tied by *two*
/// AtMidpoint constraints (one per diagonal) to the same centre Point can
/// have both residuals satisfied at *any* rectangle size/position
/// whatsoever - a genuinely still-under-constrained sketch this check
/// would otherwise report as converged. Recomputes every
/// Constraint's own residual directly from [resolvePoint] (the just-solved
/// positions) rather than trusting `resultCode` - only trusted when every
/// Constraint present is one of the types this knows how to verify, same
/// "never guess about a type it can't verify" conservatism
/// [_isRedundancySafe] already uses.
bool _residualVerifiedConvergence({
  required List<ConstraintDto> constraints,
  required (double, double) Function(String pointId) resolvePoint,
  required LineEndpoints lineEndpoints,
  required double diagonal,
}) {
  const checkableTypes = <Type>{
    DistanceConstraintDto,
    EqualLengthConstraintDto,
    EqualRadiusConstraintDto,
    AngleConstraintDto,
    TangentConstraintDto,
    LineDistanceConstraintDto,
  };
  if (constraints.isEmpty || constraints.any((c) => !checkableTypes.contains(c.runtimeType))) {
    return false;
  }

  final tolerance = math.max(diagonal * _residualTolerance, 1e-6);

  for (final c in constraints) {
    if (c is DistanceConstraintDto) {
      if (c.provisional) continue;
      final pointA = resolvePoint(c.pointAId);
      final pointB = resolvePoint(c.pointBId);
      // Bug fix: mirrors solver.py's _residual_verified_convergence fix -
      // a "horizontal"/"vertical" DistanceConstraint pins only the X or Y
      // separation (the free axis left unchecked), not plain Euclidean
      // distance. Found via a Circle's own cardinal-point axis pins
      // (always horizontal/vertical, distance 0.0) - checking Euclidean
      // distance here could both reject an actually-satisfied projected
      // constraint and, worse, accept a genuinely collapsed/degenerate
      // solve whose Points happen to also be Euclidean-close.
      final double actual;
      if (c.orientation == 'horizontal') {
        actual = (pointB.$1 - pointA.$1).abs();
      } else if (c.orientation == 'vertical') {
        actual = (pointB.$2 - pointA.$2).abs();
      } else {
        actual = _dist(pointA, pointB);
      }
      if ((actual - c.distance.abs()).abs() > tolerance) return false;
    } else if (c is EqualLengthConstraintDto) {
      final (s1, e1) = lineEndpoints(c.line1Id);
      final (s2, e2) = lineEndpoints(c.line2Id);
      final len1 = _dist(resolvePoint(s1), resolvePoint(e1));
      final len2 = _dist(resolvePoint(s2), resolvePoint(e2));
      if ((len1 - len2).abs() > tolerance) return false;
    } else if (c is EqualRadiusConstraintDto) {
      final r1 = _dist(resolvePoint(c.center1PointId), resolvePoint(c.radius1PointId));
      final r2 = _dist(resolvePoint(c.center2PointId), resolvePoint(c.radius2PointId));
      if ((r1 - r2).abs() > tolerance) return false;
    } else if (c is AngleConstraintDto) {
      final (s1, e1) = lineEndpoints(c.line1Id);
      final (s2, e2) = lineEndpoints(c.line2Id);
      final actualDegrees =
          _angleBetweenDegrees(resolvePoint(s1), resolvePoint(e1), resolvePoint(s2), resolvePoint(e2));
      var targetDegrees = c.angleDegrees.abs() % 360;
      targetDegrees = math.min(targetDegrees, 360 - targetDegrees);
      if ((actualDegrees - targetDegrees).abs() > 1e-2) return false;
    } else if (c is TangentConstraintDto) {
      final (s, e) = lineEndpoints(c.lineId);
      final radius = _dist(resolvePoint(c.centerPointId), resolvePoint(c.radiusPointId));
      final actualDistance = _pointLineDistance(resolvePoint(c.centerPointId), resolvePoint(s), resolvePoint(e));
      if ((actualDistance - radius).abs() > tolerance) return false;
    } else if (c is LineDistanceConstraintDto) {
      final (s1, e1) = lineEndpoints(c.line1Id);
      final (s2, _) = lineEndpoints(c.line2Id);
      final actualDistance = _signedPointLineDistance(resolvePoint(s2), resolvePoint(s1), resolvePoint(e1));
      if ((actualDistance - c.distance).abs() > tolerance) return false;
    }
  }
  return true;
}

/// One `addToSolver` dispatch per constraint type - direct port of each
/// Constraint subclass's `add_to_solver` in constraints.py. Every
/// subtlety called out there (Collinear's discarded second handle,
/// SplineTangent's hardcoded at_end1=true/at_end2=false, EqualRadius reusing
/// equalLength on virtual centre->rim segments, ...) is preserved exactly.
int _addToSolver(ConstraintDto c, SolverBuilder b, LineEndpoints lineEndpoints) {
  if (c is DistanceConstraintDto) {
    if (c.orientation == 'horizontal') return b.horizontalDistance(c.pointAId, c.pointBId, c.distance);
    if (c.orientation == 'vertical') return b.verticalDistance(c.pointAId, c.pointBId, c.distance);
    return b.distance(b.point2d(c.pointAId), b.point2d(c.pointBId), c.distance);
  }
  if (c is VerticalConstraintDto) {
    return b.vertical(b.point2d(c.pointAId), b.point2d(c.pointBId));
  }
  if (c is HorizontalConstraintDto) {
    return b.horizontal(b.point2d(c.pointAId), b.point2d(c.pointBId));
  }
  if (c is AngleConstraintDto) {
    final (a1s, a1e) = lineEndpoints(c.line1Id);
    final (b1s, b1e) = lineEndpoints(c.line2Id);
    final line1 = b.lineSegment(b.point2d(a1s), b.point2d(a1e));
    final line2 = b.lineSegment(b.point2d(b1s), b.point2d(b1e));
    return b.angle(line1, line2, c.angleDegrees, a1s, a1e, b1s, b1e);
  }
  if (c is CoincidentConstraintDto) {
    return b.coincident(b.point2d(c.pointAId), b.point2d(c.pointBId));
  }
  if (c is ConcentricConstraintDto) {
    return b.coincident(b.point2d(c.center1PointId), b.point2d(c.center2PointId));
  }
  if (c is ParallelConstraintDto) {
    final (s1, e1) = lineEndpoints(c.line1Id);
    final (s2, e2) = lineEndpoints(c.line2Id);
    return b.parallel(b.lineSegment(b.point2d(s1), b.point2d(e1)), b.lineSegment(b.point2d(s2), b.point2d(e2)));
  }
  if (c is PerpendicularConstraintDto) {
    final (s1, e1) = lineEndpoints(c.line1Id);
    final (s2, e2) = lineEndpoints(c.line2Id);
    return b.perpendicular(b.lineSegment(b.point2d(s1), b.point2d(e1)), b.lineSegment(b.point2d(s2), b.point2d(e2)));
  }
  if (c is EqualLengthConstraintDto) {
    final (s1, e1) = lineEndpoints(c.line1Id);
    final (s2, e2) = lineEndpoints(c.line2Id);
    return b.equalLength(b.lineSegment(b.point2d(s1), b.point2d(e1)), b.lineSegment(b.point2d(s2), b.point2d(e2)));
  }
  if (c is TangentConstraintDto) {
    final center = b.point2d(c.centerPointId);
    final radiusLine = b.lineSegment(center, b.point2d(c.radiusPointId));
    final (ls, le) = lineEndpoints(c.lineId);
    final tangentLine = b.lineSegment(b.point2d(ls), b.point2d(le));
    return b.equalLengthPointLineDistance(center, radiusLine, tangentLine);
  }
  if (c is CurveTangentConstraintDto) {
    final center1 = b.point2d(c.center1PointId);
    final center2 = b.point2d(c.center2PointId);
    final centersLine = b.lineSegment(center1, center2);
    final shared = b.point2d(c.sharedPointId);
    return b.pointOnLine(shared, centersLine);
  }
  if (c is EqualRadiusConstraintDto) {
    final line1 = b.lineSegment(b.point2d(c.center1PointId), b.point2d(c.radius1PointId));
    final line2 = b.lineSegment(b.point2d(c.center2PointId), b.point2d(c.radius2PointId));
    return b.equalLength(line1, line2);
  }
  if (c is LineDistanceConstraintDto) {
    // On-device feedback ("a dimension between two parallel lines should
    // be line to line... their parallelism should be part of the
    // dimension" / follow-up: "adding this to a rectangle's own
    // already-H/V-locked opposite sides makes it over constrained"): a
    // first attempt baked a real `parallel` call directly in here
    // unconditionally - reverted once that turned out to stack a
    // now-redundant Parallel equation on top of a pair of Lines already
    // forced parallel some other way. Genuinely enforcing parallelism (when
    // it isn't already implied) is now the client's own call, via a
    // separate, real `ParallelConstraintDto` it adds (and rolls back if
    // redundant) alongside this one - see `SketchController.
    // confirmGhostValue`'s own `lineDistance` branch.
    final (s1, e1) = lineEndpoints(c.line1Id);
    final (s2, _) = lineEndpoints(c.line2Id);
    final line1 = b.lineSegment(b.point2d(s1), b.point2d(e1));
    final point2Start = b.point2d(s2);
    return b.pointLineDistance(point2Start, line1, c.distance);
  }
  if (c is CollinearConstraintDto) {
    final (s1, e1) = lineEndpoints(c.line1Id);
    final (s2, e2) = lineEndpoints(c.line2Id);
    final line1 = b.lineSegment(b.point2d(s1), b.point2d(e1));
    final point2Start = b.point2d(s2);
    final point2End = b.point2d(e2);
    final handle = b.pointOnLine(point2Start, line1);
    b.pointOnLine(point2End, line1); // second constraint created, handle discarded - matches constraints.py
    return handle;
  }
  if (c is PointLineDistanceConstraintDto) {
    final (ls, le) = lineEndpoints(c.lineId);
    final point = b.point2d(c.pointId);
    final line = b.lineSegment(b.point2d(ls), b.point2d(le));
    return b.pointLineDistance(point, line, c.distance);
  }
  if (c is AtMidpointConstraintDto) {
    final (ls, le) = lineEndpoints(c.lineId);
    final point = b.point2d(c.pointId);
    final line = b.lineSegment(b.point2d(ls), b.point2d(le));
    return b.atMidpoint(point, line);
  }
  if (c is SplineTangentConstraintDto) {
    final segmentA = b.cubic(b.point2d(c.segmentAP0), b.point2d(c.segmentAP1), b.point2d(c.segmentAP2),
        b.point2d(c.segmentAP3));
    final segmentB = b.cubic(b.point2d(c.segmentBP0), b.point2d(c.segmentBP1), b.point2d(c.segmentBP2),
        b.point2d(c.segmentBP3));
    return b.curvesTangent(true, false, segmentA, segmentB);
  }
  if (c is PointOnLineConstraintDto) {
    final (ls, le) = lineEndpoints(c.lineId);
    final point = b.point2d(c.pointId);
    final line = b.lineSegment(b.point2d(ls), b.point2d(le));
    return b.pointOnLine(point, line);
  }
  if (c is PointOnCircleConstraintDto) {
    // Mirrors constraints.py's PointOnCircleConstraint: no native point-on-
    // circle primitive in this shim either (see slvs_ffi_shim.h - only
    // slvs_add_point_on_line exists), so this reuses equalLength between a
    // virtual centre->point line and the Circle's/Arc's own centre->radius-
    // point line, same trick as the EqualRadiusConstraintDto branch above.
    final center = b.point2d(c.centerPointId);
    final pointLine = b.lineSegment(center, b.point2d(c.pointId));
    final radiusLine = b.lineSegment(center, b.point2d(c.radiusPointId));
    return b.equalLength(pointLine, radiusLine);
  }
  if (c is PointOnEllipseConstraintDto) {
    // Mirrors constraints.py's PointOnEllipseConstraint exactly - the
    // Trammel of Archimedes construction (see that class's own doc comment
    // for the full derivation/empirical verification): two solver-internal
    // auxiliary points (M on the centre->major line, N on the centre->minor
    // line), tied to the target Point via equalLength against the Ellipse's
    // own *live* major/minor radius lines (never a baked-in snapshot value),
    // with the target collinear with M and N.
    final target = b.point2d(c.pointId);
    final center = b.point2d(c.centerPointId);
    final majorPoint = b.point2d(c.majorPointId);
    final minorPoint = b.point2d(c.minorPointId);

    final majorLine = b.lineSegment(center, majorPoint);
    final minorLine = b.lineSegment(center, minorPoint);

    // M/N seeded at their own true trammel-rod position - on the major/
    // minor axis respectively, at distance major_radius+minor_radius from
    // centre (the rod's own fixed length L), at whichever parametric angle
    // `target`'s own *current* position is nearest. Bug fix (on-device
    // feedback: "the elliptical arc is not as the user draws it... solver
    // changes the shape after drawing") - mirrors constraints.py's
    // identical fix: the previous seed (majorPoint's/minorPoint's own
    // literal position, at distance major_radius/minor_radius - the WRONG
    // distance for M/N) started every solve with a nonzero residual on the
    // equalLength ties below, even when `target` was already placed
    // exactly on the curve - and since nothing else pins a freshly-drawn
    // EllipseArc's own centre/rotation, that residual got absorbed as a
    // visible rigid shift of the whole arc on its very first local solve.
    final (cx, cy) = b.seedXY(c.centerPointId);
    final (majorX, majorY) = b.seedXY(c.majorPointId);
    final (minorX, minorY) = b.seedXY(c.minorPointId);
    final (targetX, targetY) = b.seedXY(c.pointId);
    final majorRadius = math.sqrt(math.pow(majorX - cx, 2) + math.pow(majorY - cy, 2));
    final minorRadius = math.sqrt(math.pow(minorX - cx, 2) + math.pow(minorY - cy, 2));
    final int trammelMajor;
    final int trammelMinor;
    if (majorRadius > 1e-9 && minorRadius > 1e-9) {
      final majorDirX = (majorX - cx) / majorRadius, majorDirY = (majorY - cy) / majorRadius;
      final minorDirX = (minorX - cx) / minorRadius, minorDirY = (minorY - cy) / minorRadius;
      final u = (targetX - cx) * majorDirX + (targetY - cy) * majorDirY;
      final v = (targetX - cx) * minorDirX + (targetY - cy) * minorDirY;
      final angle = math.atan2(v / minorRadius, u / majorRadius);
      final rodLength = majorRadius + minorRadius;
      final majorSeedDist = rodLength * math.cos(angle);
      final minorSeedDist = rodLength * math.sin(angle);
      trammelMajor = b.ephemeralPoint2dAt(cx + majorSeedDist * majorDirX, cy + majorSeedDist * majorDirY);
      trammelMinor = b.ephemeralPoint2dAt(cx + minorSeedDist * minorDirX, cy + minorSeedDist * minorDirY);
    } else {
      // Degenerate (zero-radius) axis, only ever transient mid-drag - falls
      // back to the old seed rather than dividing by zero.
      trammelMajor = b.ephemeralPoint2d(c.majorPointId);
      trammelMinor = b.ephemeralPoint2d(c.minorPointId);
    }
    b.pointOnLine(trammelMajor, majorLine);
    b.pointOnLine(trammelMinor, minorLine);

    final majorSideLine = b.lineSegment(trammelMinor, target);
    final minorSideLine = b.lineSegment(trammelMajor, target);
    // |N - target| = major_radius, |M - target| = minor_radius - see
    // constraints.py's PointOnEllipseConstraint doc comment for why these
    // two are swapped relative to which axis each auxiliary point slides
    // on.
    final handle = b.equalLength(majorSideLine, majorLine);
    b.equalLength(minorSideLine, minorLine);

    final trammelLine = b.lineSegment(trammelMajor, trammelMinor);
    b.pointOnLine(target, trammelLine);
    return handle;
  }
  if (c is FixedConstraintDto) {
    // Not a real py-slvs call here - FixedConstraint's own pinning is
    // achieved by folding its Point ids into solveSketchLocally's
    // pinnedPointIds set *before* this dispatch loop runs (same fixed-
    // group mechanism origin/anchorPointIds already use on this client),
    // not through a solver primitive. The dispatch loop above skips this
    // type entirely for that reason - this branch only exists so an
    // unrecognized-type StateError is never thrown if it's ever reached
    // directly.
    return 0;
  }
  throw StateError('No solver dispatch for constraint type: ${c.runtimeType}');
}

/// One solve attempt - mirrors solver.py's `_solve_sketch_once`. Builds a
/// fresh py-slvs system every call (no persistent solver-side entity - see
/// this file's own header comment), registers every Point (not just ones a
/// Constraint references, so free parameters are counted toward [dof]), and
/// applies the redundancy-safe-type convergence override plus the
/// provisional-DOF floor exactly as the backend does.
LocalSolveResult _solveOnce({
  required SlvsNativeBindings bindings,
  required Map<String, (double, double)> points,
  required List<ConstraintDto> constraints,
  required LineEndpoints lineEndpoints,
  required Set<String> pinnedPointIds,
  Set<String> draggedPointIds = const {},
}) {
  final sys = bindings.create();
  try {
    final origin = bindings.addPoint3dV(sys, 0, 0, 0, slvsFixedGroup);
    final normal = bindings.addNormal3dV(sys, 1, 0, 0, 0, slvsFixedGroup);
    final workplane = bindings.addWorkplane(sys, origin, normal, slvsFixedGroup);

    final builder = NativeSolverBuilder(
      bindings: bindings,
      sys: sys,
      workplane: workplane,
      pointXY: (id) => points[id]!,
      pinnedPointIds: pinnedPointIds,
      draggedPointIds: draggedPointIds,
    );

    final constraintIdByHandle = <int, String>{};
    for (final c in constraints) {
      // Not yet confirmed by the user - contributes zero DOF-removal,
      // exactly as if it didn't exist, until confirmed (mirrors
      // DistanceConstraint.provisional's own doc comment).
      if (c is DistanceConstraintDto && c.provisional) continue;
      // FixedConstraint pins itself entirely through pinnedPointIds (see
      // solveSketchLocally's own doc comment) - not a real py-slvs call
      // here, so it's skipped from this loop the same way a provisional
      // DistanceConstraint is, rather than given a meaningless handle.
      if (c is FixedConstraintDto) continue;
      final handle = _addToSolver(c, builder, lineEndpoints);
      constraintIdByHandle[handle] = c.id;
    }

    // Register every Point, not just ones a Constraint happens to
    // reference, so its free parameters are counted toward dof below.
    for (final id in points.keys) {
      builder.point2d(id);
    }

    // Soft-drag (see NativeSolverBuilder.draggedParamHandles' own doc
    // comment): once every Point is registered, [builder]'s dragged handle
    // list is complete - a plain [bindings.solve] whenever nothing is
    // actually being dragged (draggedPointIds empty, e.g. a settle-only
    // solve with no live drag in progress), same as before this mechanism
    // existed.
    final dragged = builder.draggedParamHandles;
    final resultCode = dragged.isEmpty
        ? bindings.solve(sys, slvsSolveGroup, 1)
        : bindings.solveDragged(sys, slvsSolveGroup, 1, dragged.length, dragged[0], dragged.length > 1 ? dragged[1] : 0,
            dragged.length > 2 ? dragged[2] : 0, dragged.length > 3 ? dragged[3] : 0);
    var converged = resultCode == 0;

    // Solved positions read back *before* either redundancy override below
    // (both the narrow one and the residual-based one), same "best effort
    // even when it doesn't fully converge" behaviour this has always had -
    // _residualVerifiedConvergence needs them to check against.
    final solvedPoints = <String, (double, double)>{};
    for (final id in builder.solvedPointIds) {
      final handle = builder.handleForPoint(id);
      final u = bindings.getEntityParam(sys, handle, 0);
      final v = bindings.getEntityParam(sys, handle, 1);
      solvedPoints[id] = (bindings.getParamValue(sys, u), bindings.getParamValue(sys, v));
    }

    // Same redundant-but-solved override as solver.py: a Slot-shaped
    // closed loop of Tangent/EqualRadius-tied Arcs is *mathematically*
    // over-determined by exactly one redundant equation. py-slvs reports
    // 4 (upstream) or 5 (this fork) for "solved correctly despite a
    // redundant constraint" - trusted only when every constraint present
    // is one of the types confirmed safe (see _isRedundancySafe).
    final hasTangentOrEqualRadius = constraints.any((c) => c is TangentConstraintDto || c is EqualRadiusConstraintDto);
    if (!converged &&
        (resultCode == 4 || resultCode == 5) &&
        hasTangentOrEqualRadius &&
        constraints.every(_isRedundancySafe)) {
      converged = true;
    }

    if (!converged) {
      double minX = double.infinity, minY = double.infinity;
      double maxX = -double.infinity, maxY = -double.infinity;
      for (final (x, y) in points.values) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
      final diagonal = math.sqrt(math.pow(maxX - minX, 2) + math.pow(maxY - minY, 2));
      // Stacked redundancy (e.g. a Polygon's own already-redundant
      // EqualLength/EqualRadius/Angle chain plus a further genuinely-
      // implied Constraint on top) - see _residualVerifiedConvergence's own
      // doc comment for why resultCode alone can't tell this apart from a
      // real conflict here.
      if (_residualVerifiedConvergence(
        constraints: constraints,
        resolvePoint: (id) => solvedPoints[id] ?? points[id]!,
        lineEndpoints: lineEndpoints,
        diagonal: diagonal,
      )) {
        converged = true;
      }
    }

    // Provisional-DOF floor: py-slvs's own Dof is unreliable for the
    // redundant system above - it reports 0 even while a real,
    // still-unconfirmed degree of freedom (e.g. a Slot's shared radius)
    // remains. A dof of 0 is only trustworthy once every DistanceConstraint
    // measuring this redundant sub-system has actually been confirmed.
    final hasUnconfirmedProvisional =
        constraints.any((c) => c is DistanceConstraintDto && c.provisional);
    final rawDof = bindings.getDof(sys);
    final dof = (converged && hasUnconfirmedProvisional) ? (rawDof > 1 ? rawDof : 1) : rawDof;

    // Bug fix: mirrors solver.py's own fix - `bindings.getFailedAt` reflects
    // py-slvs's raw, pre-override diagnostic (populated whenever `resultCode
    // != 0`), the exact condition either override above exists to
    // reinterpret as a genuine, consistent solve. Left ungated, a Polygon's
    // across-flats (or Horizontal-edge) case would report every one of its
    // own constraint ids here even while `converged` above is correctly
    // `true`, wrongly implicating every Point downstream. Nothing "failed"
    // once the solve is reported converged, so this is only ever populated
    // alongside `converged: false`.
    final failedCount = converged ? 0 : bindings.getFailedCount(sys);
    final solverReportedFailedConstraintIds = <String>[
      for (var i = 0; i < failedCount; i++)
        if (constraintIdByHandle.containsKey(bindings.getFailedAt(sys, i)))
          constraintIdByHandle[bindings.getFailedAt(sys, i)]!,
    ];

    return LocalSolveResult(
      converged: converged,
      dof: dof,
      resultCode: resultCode,
      solverReportedFailedConstraintIds: solverReportedFailedConstraintIds,
      solvedPoints: solvedPoints,
    );
  } finally {
    bindings.destroy(sys);
  }
}

/// Mirrors solver.py's `solve_sketch`, with one deliberate improvement over
/// the backend's own current mechanism: solves once with [anchorPointIds]
/// (the Point(s) currently being dragged) "soft-dragged" - kept genuinely
/// free in the solve group, with their own params favored to stay close to
/// wherever [points] already has them (SolveSpace's own `dragged[]` live-
/// clamp primitive - see [NativeSolverBuilder.draggedParamHandles] and
/// `slvs_ffi_shim.h`'s own doc comment for `slvs_solve_dragged`) - rather
/// than the older, cruder hard-pin-into-the-fixed-group approach (still
/// used for [originPointId]/[lockedPointIds], which this local solve
/// genuinely must never move at all, unlike a merely-dragged Point).
///
/// A dragged Point's own solved position can therefore legitimately differ
/// from its raw pre-solve seed once a Constraint requires it to (sliding
/// along an Arc's own tangency, snapping back when a confirmed dimension
/// leaves no freedom left in that direction, ...) - the entire point of
/// this mechanism, replacing what used to be a hard, all-or-nothing
/// contract ("the anchor never moves, or the whole solve is untrustworthy")
/// with a live-clamped one ("the anchor moves only as much as the
/// Constraints actually require"). See sketch_controller.dart's own
/// `_trySolveDuringDragLocally` doc comment for why its old anchor-drift
/// guard, built for the hard-pin era, had to be retired alongside this.
///
/// Retries once with no anchors dragged at all if the first attempt still
/// fails to converge - e.g. the dragged Point is Coincident with the fixed
/// origin, or with another locked Point, which even a soft drag bias can
/// never satisfy since neither side is free to move to match the other.
///
/// [lockedPointIds] mirrors solver.py's own `locked_point_ids` (an external
/// reference, or a Point covered by a `FixedConstraintDto` - see
/// `SketchController`'s own `_lockedPointIds`, the single set both drag-
/// exclusion and this now share) - pinned on *both* attempts, never dropped
/// on retry, since (like the backend) it represents geometry this local
/// solve has no business moving under any circumstance. Previously this
/// port didn't pin these at all (a known, narrower-than-backend gap - see
/// this file's own header comment); passing the same set the client
/// already computes for drag-exclusion closes it for free, no new
/// tracking needed.
LocalSolveResult solveSketchLocally({
  required SlvsNativeBindings bindings,
  required Map<String, (double, double)> points,
  required List<ConstraintDto> constraints,
  required LineEndpoints lineEndpoints,
  String? originPointId,
  Set<String> anchorPointIds = const {},
  Set<String> lockedPointIds = const {},
  Map<String, double> provisionalDistances = const {},
}) {
  final pinned = {...lockedPointIds, if (originPointId != null) originPointId};
  // [provisionalDistances]: a shape's own still-unconfirmed size constraints (a Polygon's/Circle's/Slot's
  // radius, ...) are normally skipped, which leaves the shape free to deform under a drag. A drag that
  // already knows the size it is proposing for them (see SketchController's hybrid drag) switches them on
  // at those values for this solve only, so the shape stays rigid while every confirmed constraint still clamps it.
  constraints = provisionalDistances.isEmpty
      ? constraints
      : [
          for (final c in constraints)
            if (c is DistanceConstraintDto && c.provisional && provisionalDistances.containsKey(c.id))
              DistanceConstraintDto(
                id: c.id,
                pointAId: c.pointAId,
                pointBId: c.pointBId,
                distance: provisionalDistances[c.id]!,
                orientation: c.orientation,
              )
            else
              c,
        ];
  var result = _solveOnce(
    bindings: bindings,
    points: points,
    constraints: constraints,
    lineEndpoints: lineEndpoints,
    pinnedPointIds: pinned,
    draggedPointIds: anchorPointIds,
  );
  if (anchorPointIds.isNotEmpty && !result.converged) {
    result = _solveOnce(
      bindings: bindings,
      points: points,
      constraints: constraints,
      lineEndpoints: lineEndpoints,
      pinnedPointIds: pinned,
    );
  }
  return result;
}

/// Loads the platform-appropriate build of didsa_slvs_ffi. Android
/// (Milestone D) bundles the .so as a normal native library, loadable by
/// name alone; other platforms (desktop testing) need an explicit path.
SlvsNativeBindings loadSlvsBindings({String? explicitPath}) {
  final lib = explicitPath != null
      ? ffi.DynamicLibrary.open(explicitPath)
      : Platform.isAndroid
          ? ffi.DynamicLibrary.open('libdidsa_slvs_ffi.so')
          : throw UnsupportedError(
              'loadSlvsBindings needs an explicit path outside Android (no bundled library convention yet)');
  return SlvsNativeBindings(lib);
}
