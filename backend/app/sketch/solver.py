"""Wires a Sketch's Points + Constraints (Stage 2) to py-slvs (Stage 2a).

Solving is explicit and batched: solve_sketch() is only ever called from
the POST .../solve endpoint, never as a side effect of editing a Point or
adding/removing a Constraint. A Point's x/y at the time solve_sketch() is
called is used as py-slvs's initial guess for that Point.

Over-constrained/unsatisfiable systems are solved anyway, never rejected.
See SolveResult for how non-convergence is reported.
"""

import copy
import math
from dataclasses import dataclass, field

from py_slvs import slvs

from app.sketch.constraints import (
    AngleConstraint,
    ArcLengthConstraint,
    AtMidpointConstraint,
    HorizontalAngleConstraint,
    MeasuredDimension,
    PointAngleConstraint,
    PointCircleDistanceConstraint,
    CircleCircleDistanceConstraint,
    LineCircleDistanceConstraint,
    CoincidentConstraint,
    CollinearConstraint,
    ConcentricConstraint,
    CurveTangentConstraint,
    DistanceConstraint,
    EqualLengthConstraint,
    EqualRadiusConstraint,
    FixedConstraint,
    HorizontalConstraint,
    LineDistanceConstraint,
    ParallelConstraint,
    PerpendicularConstraint,
    PointLineDistanceConstraint,
    PointOnCircleConstraint,
    PointOnEllipseConstraint,
    PointOnLineConstraint,
    SplineTangentConstraint,
    TangentConstraint,
    VerticalConstraint,
)
from app.sketch.models import Arc, Ellipse, EllipseArc, Point, Rectangle, Sketch

# Constraint types empirically confirmed to never need py-slvs's own
# redundancy detection to distrust a converged solve - see `converged`'s
# own comment in solve_sketch below for why this allowlist exists and, just
# as importantly, why AtMidpointConstraint is deliberately excluded from it.
#
# PointOnLineConstraint/PointOnCircleConstraint: safe by direct analogy -
# both are thin wrappers around primitives (point_on_line, equal_length)
# already trusted here via CollinearConstraint/EqualRadiusConstraint, which
# use the exact same underlying py-slvs calls with no ambiguity of their
# own (unlike e.g. AngleConstraint's supplement-angle case).
#
# FixedConstraint: safe - SolverBuilder.where_dragged (addWhereDragged) pins
# a point deterministically to its own seeded position, no mirror-root or
# sign ambiguity possible (confirmed empirically - see that method's own
# doc comment).
#
# PointOnEllipseConstraint: safe - confirmed empirically (see that class's
# own doc comment) across 6 configurations (axis-aligned and rotated,
# different major/minor radii, multiple initial guesses/quadrants), every
# one a clean result_code == 0 with Dof == 1 and the ellipse equation exact
# to floating-point precision - no result_code 4/5 ambiguity observed in
# any of them, despite the trammel construction's own 7 chained primitive
# calls being the most complex single Constraint in this module.
_REDUNDANCY_SAFE_CONSTRAINT_TYPES = (
    DistanceConstraint,
    VerticalConstraint,
    HorizontalConstraint,
    AngleConstraint,
    CoincidentConstraint,
    ParallelConstraint,
    PerpendicularConstraint,
    EqualLengthConstraint,
    CollinearConstraint,
    LineDistanceConstraint,
    PointLineDistanceConstraint,
    SplineTangentConstraint,
    TangentConstraint,
    EqualRadiusConstraint,
    PointOnLineConstraint,
    PointOnCircleConstraint,
    FixedConstraint,
    PointOnEllipseConstraint,
    # Bug report 2026-11-18 part D: trusted here only together with `_measured_dimensions_hold`, which re-measures each of them on the
    # solved Points whenever a solve is reported converged - a type trust that is checked afterwards, not a blind one. Needed for the
    # ordinary arc redundancy (an Arc whose centre and end are both fixed, with its radius dimensioned, is result 5 with or without an
    # arc length on it).
    ArcLengthConstraint,
    HorizontalAngleConstraint,
    PointAngleConstraint,
    PointCircleDistanceConstraint,
    CircleCircleDistanceConstraint,
    LineCircleDistanceConstraint,
)

# CurveTangentConstraint is deliberately NOT in the allowlist above -
# probed directly, once a real py-slvs became available: fixing all three
# of one Arc's own defining Points (centre/start/shared) alongside a
# CurveTangentConstraint tying it to a second Arc produces py-slvs's own
# result_code 5, and the resulting position genuinely violates the second
# Arc's own pre-existing radius DistanceConstraint by a wide margin (off by
# ~0.6 units, nowhere near tolerance) - a real conflict this "solved
# correctly despite a redundant constraint" allowlist must never rescue,
# not the same shape every other entry here was confirmed to be. Grounding
# fewer Points at once (e.g. just one Arc's centre and its shared Point,
# leaving the other Arc's own centre genuinely free) converges cleanly with
# result_code 0 - no rescue ever needed for that shape - so the type stays
# excluded here rather than risk this class of false positive for anyone's
# more heavily over-constrained sketch. (Its own residual formula is
# independently confirmed correct - see _RESIDUAL_CHECKABLE_CONSTRAINT_
# TYPES immediately below, a strictly different, per-constraint check this
# allowlist's own coarser gate doesn't share.)

# Constraint types `_residual_verified_convergence` (below) knows how to
# check directly from solved Point positions - a closed allowlist, same
# conservative shape as `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` above (only
# trusted when *every* Constraint in the Sketch is one of these; falls
# through to ordinary non-convergence reporting otherwise, rather than
# silently ignoring a Constraint type it doesn't know how to verify).
#
# Bug fix (on-device feedback: a Polygon's own edge, given a Horizontal
# constraint, "doesn't fully solve and looks wrong" until an unrelated
# later solve happens to converge cleanly; a further LineDistanceConstraint
# on top then shows the whole Polygon as falsely over-constrained): a
# Regular Polygon's own EqualLength/EqualRadius/Angle chain is already
# redundant by construction, so stacking one further genuinely-implied
# Constraint (Horizontal, or an "across flats" LineDistanceConstraint) on
# top reliably produces py-slvs's own ambiguous `result_code=1` - the exact
# case this residual-verification path exists to disambiguate. Horizontal/
# VerticalConstraint were missing from this allowlist for no principled
# reason (they're just as directly, cheaply residual-checkable as any other
# entry here - see the two new branches below) - their mere *presence*
# disqualified the whole Sketch from residual verification even though the
# check loop never actually needed to understand them to correctly verify
# every other Constraint sharing the Sketch with one.
#
# AtMidpointConstraint is deliberately NOT in this allowlist either
# (tried once, reverted - see git history): it looked safe at first glance
# since this function actually *verifies* each Constraint's own residual
# rather than blindly trusting the type the way
# `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` does - but "each Constraint's own
# residual holds" is a strictly weaker claim than "the system has no
# remaining freedom", and `test_two_at_midpoint_constraints_on_the_same_
# point_is_singular_once_hv_ties_diagonals_together` (test_stage15_
# constraints.py) proves the gap: an H/V-constrained rectangle with no
# real width/height/position pin at all, tied by *two* AtMidpoint
# constraints (one per diagonal) to the same centre Point, has both
# constraints' own residuals satisfied at *any* valid rectangle size/
# position whatsoever (the two diagonals' midpoints coincide automatically
# for every rectangle, by construction) - so this check would have
# reported `converged=True` for a genuinely still-under-constrained
# sketch, exactly the false positive `_REDUNDANCY_SAFE_CONSTRAINT_TYPES`
# already had to guard against for the same constraint type.
_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES = (
    DistanceConstraint,
    EqualLengthConstraint,
    EqualRadiusConstraint,
    AngleConstraint,
    TangentConstraint,
    LineDistanceConstraint,
    HorizontalConstraint,
    VerticalConstraint,
    ParallelConstraint,
    # CurveTangentConstraint: confirmed empirically once a real py-slvs
    # became available (see _REDUNDANCY_SAFE_CONSTRAINT_TYPES's own comment
    # for the fixture) - not the same class of risk AtMidpointConstraint's
    # own exclusion above documents, since this residual is the exact
    # geometric condition CurveTangentConstraint's own add_to_solver
    # enforces (a shared Point's perpendicular distance from the infinite
    # line through both centres), not a weaker proxy for it - probed
    # directly against both a genuinely-tangent configuration (residual
    # ~1e-12, correctly verified True) and a deliberately-off one (residual
    # >> tolerance, correctly verified False).
    CurveTangentConstraint,
    # Bug fix (on-device feedback: a sketch with an ordinary Horizontal/
    # Vertical/Collinear-dimensioned profile - e.g. a stepped rectangle -
    # showed red/over-constrained even though it's genuinely solvable):
    # CoincidentConstraint/CollinearConstraint/PointOnLineConstraint/
    # PerpendicularConstraint/ConcentricConstraint were entirely missing
    # from this allowlist, even though the first four are some of the most
    # common Constraint types a hand-drawn profile ever uses (consecutive
    # Lines joined by Coincident rather than a shared Point id; a Collinear
    # tying two segments into one straight run) - their mere presence
    # disqualified the whole Sketch from residual verification the exact
    # same way Horizontal/Vertical's own absence used to (see that bug
    # fix's own comment above), even when the actual redundancy being
    # rescued was entirely within an already-checkable subset.
    #
    # Each is directly, unambiguously residual-checkable - not the same
    # class of risk AtMidpointConstraint's own exclusion above documents:
    # CoincidentConstraint/ConcentricConstraint's residual (two Points at
    # the same position) directly *is* the exact quantity the constraint
    # asserts, with no weaker-proxy family-of-solutions escape route the
    # way AtMidpoint's "any rectangle's diagonals cross at its own centre"
    # trap had. PerpendicularConstraint is the direct sibling of the
    # already-listed ParallelConstraint (dot product instead of cross
    # product, same zero-length-treated-as-trivially-satisfied shape).
    # PointOnLineConstraint/CollinearConstraint both reduce to the same
    # point-to-infinite-line residual TangentConstraint/LineDistance
    # Constraint above already trust (CollinearConstraint's own docstring:
    # "pinning both of Line 2's endpoints onto Line 1"); CollinearConstraint
    # guards a near-zero-length Line 1 the same way CurveTangentConstraint's
    # own degenerate-concentric-centres branch already guards its own
    # undefined case, rather than treating an undefined "line through Line
    # 1" as trivially satisfied. Confirmed empirically against a real
    # py-slvs solve for all five - see test_residual_verified_convergence.py.
    CoincidentConstraint,
    ConcentricConstraint,
    PerpendicularConstraint,
    PointOnLineConstraint,
    CollinearConstraint,
    # Bug report 2026-11-18 part D: the residual is the dimension's own value measured on the solved Points (the exact condition the
    # solver enforced, not a weaker proxy), so a stacked-redundancy solve with one of these can be verified like the rest.
    ArcLengthConstraint,
    HorizontalAngleConstraint,
    PointAngleConstraint,
    PointCircleDistanceConstraint,
    CircleCircleDistanceConstraint,
    LineCircleDistanceConstraint,
)

_RESIDUAL_TOLERANCE = 1e-4


def _distance(a: Point, b: Point) -> float:
    return math.hypot(b.x - a.x, b.y - a.y)


def _point_line_distance(point: Point, line_start: Point, line_end: Point) -> float:
    """Perpendicular distance from `point` to the infinite line through
    `line_start`/`line_end`."""
    dx = line_end.x - line_start.x
    dy = line_end.y - line_start.y
    length = math.hypot(dx, dy)
    if length < 1e-12:
        return _distance(point, line_start)
    cross = (point.x - line_start.x) * dy - (point.y - line_start.y) * dx
    return abs(cross) / length


def _signed_point_line_distance(point: Point, line_start: Point, line_end: Point) -> float:
    """Same as `_point_line_distance`, without the `abs()` - the sign
    matches whichever side of the line `point` is currently on, the same
    convention `models.py`'s own `_signed_point_line_distance` (used to
    sign-correct `LineDistanceConstraint.distance` at creation/update time -
    see that function's own doc comment) and py-slvs's underlying
    `addPointLineDistance` both use. `LineDistanceConstraint.distance` is
    signed for exactly that reason, so verifying it here needs the signed
    variant too - comparing it against this function's own unsigned sibling
    would flag every genuinely-satisfied solve as failed."""
    dx = line_end.x - line_start.x
    dy = line_end.y - line_start.y
    length = math.hypot(dx, dy)
    if length < 1e-12:
        return 0.0
    cross = (point.x - line_start.x) * dy - (point.y - line_start.y) * dx
    return cross / length


def _lines_parallel(line1_start: Point, line1_end: Point, line2_start: Point, line2_end: Point) -> bool:
    """Whether two Lines' direction vectors are parallel within a small,
    scale-invariant tolerance - shared by `ParallelConstraint`'s own
    residual check and (on-device feedback: "a dimension between two
    parallel lines should be line to line... their parallelism should be
    part of the dimension") `LineDistanceConstraint`'s, now that the latter
    also adds a real ParallelConstraint via `add_to_solver` and so needs the
    exact same residual verified. A zero-length Line has no direction to
    compare - treated as trivially parallel (returns True) rather than
    flagging a residual failure neither constraint's own `add_to_solver`
    would have been able to detect either."""
    dir1 = (line1_end.x - line1_start.x, line1_end.y - line1_start.y)
    dir2 = (line2_end.x - line2_start.x, line2_end.y - line2_start.y)
    len1 = math.hypot(*dir1)
    len2 = math.hypot(*dir2)
    if len1 < 1e-9 or len2 < 1e-9:
        return True
    # sin(angle between the two directions) - scale-invariant (unlike the
    # raw cross product, which carries units of length^2), so a fixed small
    # threshold works regardless of the Sketch's own size.
    sin_angle = abs(dir1[0] * dir2[1] - dir1[1] * dir2[0]) / (len1 * len2)
    return sin_angle <= 1e-4


def _lines_perpendicular(line1_start: Point, line1_end: Point, line2_start: Point, line2_end: Point) -> bool:
    """`PerpendicularConstraint`'s own residual check - the direct sibling of
    `_lines_parallel` just above (same scale-invariant, zero-length-treated-
    as-trivially-satisfied shape), just checking `dot(dir1, dir2) ~= 0`
    (cos of the angle between the two directions) instead of the cross
    product `_lines_parallel` checks."""
    dir1 = (line1_end.x - line1_start.x, line1_end.y - line1_start.y)
    dir2 = (line2_end.x - line2_start.x, line2_end.y - line2_start.y)
    len1 = math.hypot(*dir1)
    len2 = math.hypot(*dir2)
    if len1 < 1e-9 or len2 < 1e-9:
        return True
    cos_angle = abs(dir1[0] * dir2[0] + dir1[1] * dir2[1]) / (len1 * len2)
    return cos_angle <= 1e-4


def angle_outward_ray_signs(
    line1_start: Point, line1_end: Point, line2_start: Point, line2_end: Point
) -> tuple[int, int] | None:
    """For each Line, +1 when its outward ray from the vertex (where the two infinite extensions meet) runs the same way as start to
    end, -1 when it runs the other way. The outward ray points from the vertex towards the Line's own segment (its midpoint) - the
    same rule the clients draw the angle dimension with (`angleRays` in the Flutter client). None for (near-)parallel Lines."""
    d1x, d1y = line1_end.x - line1_start.x, line1_end.y - line1_start.y
    d2x, d2y = line2_end.x - line2_start.x, line2_end.y - line2_start.y
    denom = d1x * d2y - d1y * d2x
    if abs(denom) < 1e-9 * max(1e-12, math.hypot(d1x, d1y) * math.hypot(d2x, d2y)):
        return None
    t = ((line2_start.x - line1_start.x) * d2y - (line2_start.y - line1_start.y) * d2x) / denom
    vx, vy = line1_start.x + t * d1x, line1_start.y + t * d1y

    def sign(start: Point, end: Point, dx: float, dy: float) -> int:
        mid_x, mid_y = (start.x + end.x) / 2 - vx, (start.y + end.y) / 2 - vy
        return 1 if dx * mid_x + dy * mid_y >= 0 else -1

    return sign(line1_start, line1_end, d1x, d1y), sign(line2_start, line2_end, d2x, d2y)


def _angle_between_degrees(line1_start: Point, line1_end: Point, line2_start: Point, line2_end: Point) -> float:
    """Unsigned angle (0-180) between two Lines' direction vectors -
    deliberately unsigned since verifying an already-supposedly-satisfied
    redundant AngleConstraint only needs to confirm the *magnitude* matches,
    not reproduce py-slvs's own internal signed convention (which depends on
    solver-internal parameterization this residual check has no access to)."""
    dir1 = (line1_end.x - line1_start.x, line1_end.y - line1_start.y)
    dir2 = (line2_end.x - line2_start.x, line2_end.y - line2_start.y)
    len1 = math.hypot(*dir1)
    len2 = math.hypot(*dir2)
    if len1 < 1e-12 or len2 < 1e-12:
        return 0.0
    dot = (dir1[0] * dir2[0] + dir1[1] * dir2[1]) / (len1 * len2)
    return math.degrees(math.acos(max(-1.0, min(1.0, dot))))


def _residual_verified_convergence(sketch: Sketch) -> bool | None:
    """A solve that didn't cleanly report `converged` can still have landed
    on a genuinely valid, self-consistent set of Point positions - py-slvs's
    own `result_code` cannot always tell "every Constraint is actually
    satisfied, just redundantly so in a way this build's rank-deficiency
    handling doesn't cleanly certify" apart from a real conflict (confirmed
    directly: a Polygon's own already-redundant EqualLength/EqualRadius/
    Angle chain plus one further genuinely-implied Constraint on top - e.g.
    an "across flats" LineDistanceConstraint between two opposite edges -
    and a *deliberately wrong* value on that same Constraint both produce
    the identical `result_code=1`; the existing narrow `result_code in (4,
    5)` override above only ever catches a *single* layer of redundancy, not
    two stacked). Rather than trust the code, this recomputes every
    Constraint's own residual directly from the just-solved Point positions
    (already written back to `sketch.points` by the time this runs) - if
    every one is satisfied within tolerance, the positions are a real
    solution regardless of what `result_code` says, so it's safe to report
    `converged`.

    Returns `None` (not `False`) if any Constraint isn't one of
    `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES` - deliberately distinct from a
    confident `False` ("checked every Constraint, at least one residual is
    genuinely too large"). Bug fix: this used to conflate the two into a
    single `bool`, and the caller's own narrow `result_code in (4, 5)`
    fallback override (immediately below this function's own call site) ran
    *unconditionally* whenever this function returned a falsy value - so a
    confidently-`False` "no, this really isn't converged" (e.g. a Polygon
    edge nowhere near horizontal despite a HorizontalConstraint on it) was
    silently overridden back to `converged=True` by that older, weaker
    check the moment the same Sketch also happened to contain an
    EqualRadiusConstraint (true of every Polygon), same "never guess about
    a type it can't verify" conservatism `_REDUNDANCY_SAFE_CONSTRAINT_TYPES`
    already uses - only now the caller can tell "I don't know" apart from
    "I checked, and no."
    """
    constraints = list(sketch.constraints.values())
    if not constraints or not all(isinstance(c, _RESIDUAL_CHECKABLE_CONSTRAINT_TYPES) for c in constraints):
        return None

    points = sketch.points
    # Scale tolerance to the Sketch's own size, same idea already proven in
    # the client's local-solver drag guards (sketch_controller.dart's
    # _trySolveDuringDragLocally) - an absolute tolerance would be either
    # too loose for a tiny sketch or too tight for a large one.
    xs = [p.x for p in points.values()]
    ys = [p.y for p in points.values()]
    diagonal = math.hypot((max(xs) - min(xs)) if xs else 0.0, (max(ys) - min(ys)) if ys else 0.0)
    tolerance = max(diagonal * _RESIDUAL_TOLERANCE, 1e-6)

    for constraint in constraints:
        if isinstance(constraint, DistanceConstraint):
            if constraint.provisional:
                continue  # Skipped by the solve itself - nothing to verify.
            point_a = points[constraint.point_a_id]
            point_b = points[constraint.point_b_id]
            # Bug fix: a "horizontal"/"vertical" DistanceConstraint pins
            # only the X or Y separation, leaving the other axis free (see
            # that class's own doc comment) - checking plain Euclidean
            # distance against it here was wrong on two counts: it could
            # reject an actually-satisfied projected constraint whose two
            # Points are far apart on the free axis (a false negative), and
            # - the concrete bug that surfaced this, found while
            # investigating a Circle's own cardinal-point axis pins (always
            # `orientation="vertical"`/`"horizontal"`, `distance=0.0`) -
            # it could just as easily accept a genuinely broken solve
            # whose Points happen to have also collapsed together on the
            # free axis, since a coincident pair trivially reads as
            # "Euclidean distance 0" regardless of orientation (a false
            # positive).
            if constraint.orientation == "horizontal":
                actual = abs(point_b.x - point_a.x)
            elif constraint.orientation == "vertical":
                actual = abs(point_b.y - point_a.y)
            else:
                actual = _distance(point_a, point_b)
            if abs(actual - abs(constraint.distance)) > tolerance:
                return False
        elif isinstance(constraint, EqualLengthConstraint):
            len1 = _distance(points[constraint.line1_start_id], points[constraint.line1_end_id])
            len2 = _distance(points[constraint.line2_start_id], points[constraint.line2_end_id])
            if abs(len1 - len2) > tolerance:
                return False
        elif isinstance(constraint, EqualRadiusConstraint):
            r1 = _distance(points[constraint.center1_point_id], points[constraint.radius1_point_id])
            r2 = _distance(points[constraint.center2_point_id], points[constraint.radius2_point_id])
            if abs(r1 - r2) > tolerance:
                return False
        elif isinstance(constraint, AngleConstraint):
            actual_degrees = _angle_between_degrees(
                points[constraint.line1_start_id],
                points[constraint.line1_end_id],
                points[constraint.line2_start_id],
                points[constraint.line2_end_id],
            )
            target_degrees = abs(constraint.angle_degrees) % 360
            target_degrees = min(target_degrees, 360 - target_degrees)
            # Magnitude only: a solve that took the supplement (`_angle_needs_supplement`, chosen by the quadrant or the nearest
            # rule) lands the Lines' directions on 180 - target, which is the same dimension measured on the other side.
            if min(abs(actual_degrees - target_degrees), abs(actual_degrees - (180.0 - target_degrees))) > 1e-2:
                return False
        elif isinstance(constraint, TangentConstraint):
            radius = _distance(points[constraint.center_point_id], points[constraint.radius_point_id])
            actual_distance = _point_line_distance(
                points[constraint.center_point_id],
                points[constraint.line_start_id],
                points[constraint.line_end_id],
            )
            if abs(actual_distance - radius) > tolerance:
                return False
        elif isinstance(constraint, CurveTangentConstraint):
            # See this module's own `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`
            # doc comment for why this branch exists but the type isn't
            # actually in that allowlist yet - written and correct, just
            # not turned on until confirmed against a real py-slvs solve.
            center1 = points[constraint.center1_point_id]
            center2 = points[constraint.center2_point_id]
            shared = points[constraint.shared_point_id]
            if _distance(center1, center2) < 1e-9:
                # Degenerate (concentric) centres - "the line through both
                # centres" isn't well-defined, and genuine tangency at a
                # shared Point isn't a coherent concept for concentric
                # curves anyway, so this can never count as verified.
                return False
            actual_distance = _point_line_distance(shared, center1, center2)
            if actual_distance > tolerance:
                return False
        elif isinstance(constraint, LineDistanceConstraint):
            # Signed, not `_point_line_distance`'s unsigned sibling -
            # `constraint.distance` is signed too (see
            # `_signed_point_line_distance`'s own doc comment).
            actual_distance = _signed_point_line_distance(
                points[constraint.line2_start_id],
                points[constraint.line1_start_id],
                points[constraint.line1_end_id],
            )
            if abs(actual_distance - constraint.distance) > tolerance:
                return False
        elif isinstance(constraint, HorizontalConstraint):
            point_a = points[constraint.point_a_id]
            point_b = points[constraint.point_b_id]
            if abs(point_b.y - point_a.y) > tolerance:
                return False
        elif isinstance(constraint, VerticalConstraint):
            point_a = points[constraint.point_a_id]
            point_b = points[constraint.point_b_id]
            if abs(point_b.x - point_a.x) > tolerance:
                return False
        elif isinstance(constraint, ParallelConstraint):
            if not _lines_parallel(
                points[constraint.line1_start_id],
                points[constraint.line1_end_id],
                points[constraint.line2_start_id],
                points[constraint.line2_end_id],
            ):
                return False
        elif isinstance(constraint, PerpendicularConstraint):
            if not _lines_perpendicular(
                points[constraint.line1_start_id],
                points[constraint.line1_end_id],
                points[constraint.line2_start_id],
                points[constraint.line2_end_id],
            ):
                return False
        elif isinstance(constraint, CoincidentConstraint):
            if _distance(points[constraint.point_a_id], points[constraint.point_b_id]) > tolerance:
                return False
        elif isinstance(constraint, ConcentricConstraint):
            # Same primitive as CoincidentConstraint just above, applied to
            # two Circles'/Arcs' centre Points instead of two free Points -
            # see ConcentricConstraint's own docstring ("expressed via
            # SolverBuilder.coincident directly on the two centre Points").
            if _distance(points[constraint.center1_point_id], points[constraint.center2_point_id]) > tolerance:
                return False
        elif isinstance(constraint, PointOnLineConstraint):
            if _point_line_distance(
                points[constraint.point_id],
                points[constraint.line_start_id],
                points[constraint.line_end_id],
            ) > tolerance:
                return False
        elif isinstance(constraint, CollinearConstraint):
            # Both of Line 2's endpoints on the infinite line through Line
            # 1's own endpoints (see CollinearConstraint's own docstring) -
            # same primitive PointOnLineConstraint's own branch above checks,
            # applied twice. A near-zero-length Line 1 has no well-defined
            # "line through its endpoints" to check against - same
            # conservative "can't verify, so don't" guard
            # CurveTangentConstraint's own degenerate-concentric-centres
            # branch above already uses, rather than treating an undefined
            # line as trivially satisfied.
            line1_start = points[constraint.line1_start_id]
            line1_end = points[constraint.line1_end_id]
            if _distance(line1_start, line1_end) < 1e-9:
                return False
            if _point_line_distance(points[constraint.line2_start_id], line1_start, line1_end) > tolerance:
                return False
            if _point_line_distance(points[constraint.line2_end_id], line1_start, line1_end) > tolerance:
                return False
        elif isinstance(constraint, MeasuredDimension):
            if not _dimension_holds(constraint, points, tolerance):
                return False

    return True


def _dimension_holds(constraint: MeasuredDimension, points: dict[str, Point], tolerance: float) -> bool:
    measured = constraint.measured_value(points)
    if measured is None:
        return False
    if constraint.angular():
        return abs(measured - constraint.value()) <= 1e-2
    return abs(measured - constraint.value()) <= tolerance


def _measured_dimensions_hold(sketch: Sketch) -> bool:
    """Every part D dimension measures its own value on the solved Points (see `MeasuredDimension`). False also when the solve put a
    helper point on the other side (a minimum distance solved as the maximum measures wrong here)."""
    dimensions = [c for c in sketch.constraints.values() if isinstance(c, MeasuredDimension)]
    if not dimensions:
        return True
    xs = [p.x for p in sketch.points.values()]
    ys = [p.y for p in sketch.points.values()]
    tolerance = max(math.hypot(max(xs) - min(xs), max(ys) - min(ys)) * _RESIDUAL_TOLERANCE, 1e-6)
    return all(_dimension_holds(c, sketch.points, tolerance) for c in dimensions)


def arc_entity_replaced_constraint_ids(sketch: Sketch) -> frozenset[str]:
    """The constraints the solver leaves out because a py-slvs ArcOfCircle entity already states them: for each Arc carrying an
    ArcLengthConstraint, the Arc's own end-radius EqualRadiusConstraint (end on the start's circle). Sending both makes the system
    redundant (py-slvs result 5). Only an EqualRadius that ties exactly this Arc's end to its start about its centre is left out."""
    arc_points = {
        (c.center_point_id, c.start_point_id, c.end_point_id) for c in sketch.constraints.values() if isinstance(c, ArcLengthConstraint)
    }
    if not arc_points:
        return frozenset()
    replaced: set[str] = set()
    for entity in sketch.entities.values():
        if not isinstance(entity, Arc) or (entity.center_point_id, entity.start_point_id, entity.end_point_id) not in arc_points:
            continue
        own = sketch.constraints.get(entity.end_radius_constraint_id)
        if (
            isinstance(own, EqualRadiusConstraint)
            and own.center1_point_id == own.center2_point_id == entity.center_point_id
            and {own.radius1_point_id, own.radius2_point_id} == {entity.start_point_id, entity.end_point_id}
        ):
            replaced.add(own.id)
    return frozenset(replaced)


def _solver_constraints(sketch: Sketch):
    """The constraints sent to py-slvs: all but the provisional dimensions (see `DistanceConstraint.provisional`) and those a solver
    entity already states (`arc_entity_replaced_constraint_ids`)."""
    replaced = arc_entity_replaced_constraint_ids(sketch)
    for constraint in sketch.constraints.values():
        if isinstance(constraint, DistanceConstraint) and constraint.provisional:
            continue
        if constraint.id in replaced:
            continue
        yield constraint


def _ellipse_owned_at_midpoint_constraint_ids(sketch: Sketch) -> frozenset[str]:
    """The AtMidpointConstraint ids `add_ellipse` itself always creates
    (`major_midpoint_constraint_id`/`minor_midpoint_constraint_id`) - used
    by the redundant-Fix override below to trust *only* these specific
    instances, never an arbitrary user-created AtMidpointConstraint
    elsewhere in the Sketch.

    AtMidpointConstraint is deliberately excluded from
    `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` as a *type* (see that allowlist's
    own comment): `test_two_at_midpoint_constraints_on_the_same_point_is_
    singular_once_hv_ties_diagonals_together` proves a user-built rectangle
    with two AtMidpointConstraints sharing one centre Point can be
    tautologically satisfied at *any* size/position (any parallelogram's
    diagonals share a midpoint by construction), which would make a
    type-based override falsely trust a genuinely still-free shape. An
    Ellipse's own two are structurally different, not just coincidentally
    safe: each pins a Point (major_point_neg_id/minor_point_neg_id) that
    has no other Constraint of its own at all - the AtMidpointConstraint is
    the *sole* equation determining it, never a redundant restatement of
    something already implied elsewhere - so trusting these two specific,
    identified instances (by id, not by type) carries none of the
    rectangle case's ambiguity."""
    return frozenset(
        constraint_id
        for entity in sketch.entities.values()
        if isinstance(entity, Ellipse)
        for constraint_id in (entity.major_midpoint_constraint_id, entity.minor_midpoint_constraint_id)
    ) | frozenset(
        entity.midpoint_constraint_id
        for entity in sketch.entities.values()
        if isinstance(entity, Rectangle) and entity.midpoint_constraint_id is not None
    )


# Group 1 holds the fixed workplane (origin + normal); group 2 holds every
# Point/Constraint being solved. There is no need for finer-grained groups
# at this stage - the whole Sketch is solved as one batch.
_FIXED_GROUP = 1
_SOLVE_GROUP = 2


@dataclass
class SolveResult:
    """Outcome of solving one Sketch's constraints.

    `blamed_constraint_ids` is a *convention*, not a diagnosis: it names the
    most-recently-added constraint when the system fails to fully converge,
    on the simple heuristic that the last constraint added is the most
    likely culprit. py-slvs itself cannot attribute non-convergence to a
    single constraint - see `solver_reported_failed_constraint_ids` below,
    which is its own (real, but coarse) diagnostic, kept clearly separate
    from the convention. It's a list (not a single optional id) so a future
    subset-removal diagnosis (retrying with one constraint removed at a
    time) can populate it with more than one id without changing this
    shape.

    `solver_reported_failed_constraint_ids` is py-slvs's own `Failed` list,
    translated from its internal handles back to our Constraint ids.
    Empirically (see backend/tests/test_stage2b_solver_integration.py),
    py-slvs reports *every* constraint in an inconsistent system here, not
    a single root cause - it's surfaced for transparency, not used for
    blame.

    `result_code` is the raw return value of System.solve() (0 = success).

    `dof`, `dof_is_lower_bound` and `free_point_ids` describe the sketch's
    freedom with only its structural pins (the origin, external references,
    Fixed points; never the drag anchors of this solve). On a converged
    solve with the analysis on (`solve_sketch(freedom=True)`, the default)
    they come from `freedom.analyse_freedom`: `dof` is the exact count
    (`dof_is_lower_bound` False) unless the analysis hit its probe cap or
    could not decide, when `dof` is at least that and `dof_is_lower_bound`
    is True; `free_point_ids` names every Point that can still move. With
    the analysis off, or on a solve that did not converge, `dof` is
    py-slvs's raw `System.Dof`, with the drag anchors pinned if the solve
    kept them, and `dof_is_lower_bound` is True unless that count is exact:
    code 0 (no redundant equation), converged, and no drag anchor kept on
    a Point the sketch does not already pin.
    `free_point_ids` is then None (off: not computed) or every unpinned
    Point (not converged: nothing is known to be fixed).
    """

    converged: bool
    dof: int
    result_code: int
    blamed_constraint_ids: list[str] = field(default_factory=list)
    solver_reported_failed_constraint_ids: list[str] = field(default_factory=list)
    detail: str = ""
    dof_is_lower_bound: bool = False
    free_point_ids: list[str] | None = None


class _PySlvsBuilder:
    """Adapts a Sketch's Points to py-slvs handles, creating each Point's
    py-slvs entity lazily (on first reference by a Constraint) using that
    Point's current x/y as the initial guess."""

    def __init__(
        self,
        system: "slvs.System",
        workplane: int,
        points: dict[str, Point],
        origin_point_id: str | None = None,
        anchor_point_ids: frozenset[str] = frozenset(),
    ):
        self._system = system
        self._workplane = workplane
        self._points = points
        self._point_handles: dict[str, int] = {}
        self._line_handles: dict[tuple[int, int], int] = {}
        self._cubic_handles: dict[tuple[int, int, int, int], int] = {}
        self._horizontal_ref_line: int | None = None
        self._arc_handles: dict[tuple[int, int, int], int] = {}
        self._vertical_ref_line: int | None = None
        # The Sketch's origin Point (see Sketch.origin_point) is real,
        # addressable geometry - snappable and referenceable like any other
        # Point - but must never drift under the solver. Adding it (and only
        # it) to the fixed group rather than the solve group achieves this
        # the same way the workplane's own origin/normal are fixed: a point
        # added to a group never passed to system.solve(group=...) keeps
        # whatever initial value it was given, here always (0, 0).
        self._origin_point_id = origin_point_id
        # Stage: drag-solve semantics ("dragged Point stays put, others move
        # to accommodate"). A Point the client just dragged (or, for a
        # dragged Line, both its endpoints) is pinned into the fixed group
        # for this one solve call the same way the origin always is - not
        # persisted anywhere, just a per-call hint. A Constraint tying an
        # anchored Point to a *free* Point (e.g. a fixed-length dimension)
        # still converges normally - the free Point simply moves to satisfy
        # it. It's a Constraint tying an anchored Point to *another already-
        # fixed* position (the origin, or a second anchored Point) that
        # can't converge, since neither side is free to move to match the
        # other - see `solve_sketch`'s retry-without-anchors fallback for
        # how that case is resolved rather than left stuck.
        self._anchor_point_ids = anchor_point_ids
        # The free Points the Constraint being added touches, while `_solve_sketch_once` records them (see `record_points`).
        self._touched: set[str] | None = None

    def record_points(self) -> None:
        """Start collecting the free Points the next Constraint's `add_to_solver` touches (`recorded_points` ends it). Pinned
        Points (the origin, anchors) are left out: their params never move, so two Constraints that meet only there cannot
        affect each other, which is what `_independent_constraint_groups` relies on."""
        self._touched = set()

    def recorded_points(self) -> set[str]:
        touched, self._touched = self._touched or set(), None
        return touched

    def point2d(self, point_id: str) -> int:
        if self._touched is not None and point_id != self._origin_point_id and point_id not in self._anchor_point_ids:
            self._touched.add(point_id)
        if point_id not in self._point_handles:
            point = self._points[point_id]
            is_pinned = point_id == self._origin_point_id or point_id in self._anchor_point_ids
            group = _FIXED_GROUP if is_pinned else _SOLVE_GROUP
            pu = self._system.addParamV(point.x, group=group)
            pv = self._system.addParamV(point.y, group=group)
            self._point_handles[point_id] = self._system.addPoint2d(
                self._workplane, pu, pv, group=group
            )
        return self._point_handles[point_id]

    def ephemeral_point2d(self, seed_from_point_id: str) -> int:
        # Deliberately not cached/memoized in self._point_handles (unlike
        # point2d) - every call gets a genuinely fresh py-slvs point, always
        # in the free-to-move solve group regardless of whether the seed
        # Point itself happens to be pinned, since an ephemeral point's own
        # position is never meant to be pinned to anything - only the seed
        # *value* is borrowed, not the seed Point's own pinned-ness.
        seed = self._points[seed_from_point_id]
        return self.ephemeral_point2d_at(seed.x, seed.y)

    def ephemeral_point2d_at(self, x: float, y: float) -> int:
        # [ephemeral_point2d]'s own raw-coordinate sibling, for a Constraint
        # that needs to seed its own scratch geometry at a *derived*
        # position (e.g. PointOnEllipseConstraint's trammel auxiliary
        # points, seeded at a computed trammel-rod position rather than any
        # single existing Point's own literal position) instead of directly
        # borrowing an existing Point's value.
        pu = self._system.addParamV(x, group=_SOLVE_GROUP)
        pv = self._system.addParamV(y, group=_SOLVE_GROUP)
        return self._system.addPoint2d(self._workplane, pu, pv, group=_SOLVE_GROUP)

    def seed_xy(self, point_id: str) -> tuple[float, float]:
        # The *current* (pre-solve) raw position backing `point_id` - for a
        # Constraint that needs to compute a derived initial guess for its
        # own scratch geometry (see [ephemeral_point2d_at]) from more than
        # one existing Point's position at once, the same raw values
        # [point2d]/[ephemeral_point2d] already read internally, exposed
        # here since a Constraint's own `add_to_solver` lives in a
        # different module and has no other way to reach them.
        point = self._points[point_id]
        return (point.x, point.y)

    def distance(self, point_a_handle: int, point_b_handle: int, value: float) -> int:
        return self._system.addPointsDistance(
            value, point_a_handle, point_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def _fixed_ref_point(self, u: float, v: float) -> int:
        pu = self._system.addParamV(u, group=_FIXED_GROUP)
        pv = self._system.addParamV(v, group=_FIXED_GROUP)
        return self._system.addPoint2d(self._workplane, pu, pv, group=_FIXED_GROUP)

    def _horizontal_ref_line_handle(self) -> int:
        """A fixed (never solved) line from (0, 0) to (1, 0) in workplane
        coordinates, used only as a direction reference for
        horizontal_distance below. py-slvs 1.0.6 has no
        addPointsHorizDistance/addPointsVertDistance primitive - the
        documented way to pin only one axis of separation between two
        points is addPointsProjectDistance (SLVS_C_PROJ_PT_DISTANCE)
        against a reference line in the desired direction. Lazily created
        and cached so at most one such line exists per solve, regardless of
        how many horizontal DistanceConstraints reference it."""
        if self._horizontal_ref_line is None:
            p0 = self._fixed_ref_point(0.0, 0.0)
            p1 = self._fixed_ref_point(1.0, 0.0)
            self._horizontal_ref_line = self._system.addLineSegment(p0, p1, group=_FIXED_GROUP)
        return self._horizontal_ref_line

    def _vertical_ref_line_handle(self) -> int:
        """Same as `_horizontal_ref_line_handle`, but a (0, 0)-(0, 1)
        reference line for vertical_distance."""
        if self._vertical_ref_line is None:
            p0 = self._fixed_ref_point(0.0, 0.0)
            p1 = self._fixed_ref_point(0.0, 1.0)
            self._vertical_ref_line = self._system.addLineSegment(p0, p1, group=_FIXED_GROUP)
        return self._vertical_ref_line

    def horizontal_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        return self._project_distance(point_a_id, point_b_id, value, "x", self._horizontal_ref_line_handle())

    def vertical_distance(self, point_a_id: str, point_b_id: str, value: float) -> int:
        return self._project_distance(point_a_id, point_b_id, value, "y", self._vertical_ref_line_handle())

    def _project_distance(
        self, point_a_id: str, point_b_id: str, value: float, axis: str, ref_line_handle: int
    ) -> int:
        # Bug-fix round (on-device feedback, Phase 4.3): confirmed
        # empirically against the installed py-slvs build -
        # `addPointsProjectDistance` is a genuinely *signed* constraint,
        # not the unsigned magnitude `horizontal_distance`/`vertical_
        # distance`'s own doc comments used to assume (that assumption was
        # copied from `_fix_circle_cardinal_point_signs`'s finding, which
        # only holds there because it always uses a *zero* value - sign is
        # meaningless for `-0.0 == 0.0`). Confirmed via direct experiment:
        # for a positive `value`, `addPointsProjectDistance(value, a, b,
        # ref_line)` deterministically solves `proj(b - a) == -value`,
        # regardless of either Point's initial position (this is not a
        # Newton-branch-selection ambiguity - re-seeding the free Point's
        # initial guess, including seeding it exactly at the "expected"
        # answer, made no difference at all).
        #
        # Rather than hardcode a fixed sign convention (which would just
        # move the "which side does it land on" surprise from "always
        # wrong" to "deterministic but arbitrary, and still wrong half the
        # time depending on tap order" - confirmed by testing both), this
        # chooses the sign that preserves whichever side point_b *already*
        # sits on relative to point_a along this axis, before the solve -
        # the same "nudge the value, don't teleport the geometry" behaviour
        # a CAD user expects when refining a dimension, and the same
        # left-alone-if-already-satisfied default a Newton solver would
        # give if this primitive weren't seed-independent. Defaults to the
        # positive side only when the two Points start out exactly level
        # (or plumb) with each other, i.e. there is no existing side to
        # preserve.
        point_a = self._points[point_a_id]
        point_b = self._points[point_b_id]
        current_separation = getattr(point_b, axis) - getattr(point_a, axis)
        signed_value = -abs(value) if current_separation < 0 else abs(value)
        point_a_handle = self.point2d(point_a_id)
        point_b_handle = self.point2d(point_b_id)
        return self._system.addPointsProjectDistance(
            -signed_value, point_a_handle, point_b_handle, ref_line_handle, group=_SOLVE_GROUP
        )

    def vertical(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsVertical(
            point_a_handle, point_b_handle, self._workplane, group=_SOLVE_GROUP
        )

    def horizontal(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsHorizontal(
            point_a_handle, point_b_handle, self._workplane, group=_SOLVE_GROUP
        )

    def line_segment(self, point_a_handle: int, point_b_handle: int) -> int:
        key = (point_a_handle, point_b_handle)
        if key not in self._line_handles:
            self._line_handles[key] = self._system.addLineSegment(
                point_a_handle, point_b_handle, group=_SOLVE_GROUP
            )
        return self._line_handles[key]

    def cubic(
        self, p0_handle: int, p1_handle: int, p2_handle: int, p3_handle: int
    ) -> int:
        key = (p0_handle, p1_handle, p2_handle, p3_handle)
        if key not in self._cubic_handles:
            self._cubic_handles[key] = self._system.addCubic(
                self._workplane, p0_handle, p1_handle, p2_handle, p3_handle, group=_SOLVE_GROUP
            )
        return self._cubic_handles[key]

    def curves_tangent(
        self, at_end1: bool, at_end2: bool, curve1_handle: int, curve2_handle: int
    ) -> int:
        return self._system.addCurvesTangent(
            at_end1, at_end2, curve1_handle, curve2_handle, self._workplane, group=_SOLVE_GROUP
        )

    def angle(
        self,
        line_a_handle: int,
        line_b_handle: int,
        degrees: float,
        line_a_start_id: str,
        line_a_end_id: str,
        line_b_start_id: str,
        line_b_end_id: str,
        quadrant: int | None = None,
    ) -> int:
        supplement = self._angle_needs_supplement(
            degrees, line_a_start_id, line_a_end_id, line_b_start_id, line_b_end_id, quadrant
        )
        return self._system.addAngle(
            degrees, supplement, line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def _angle_needs_supplement(
        self,
        degrees: float,
        line_a_start_id: str,
        line_a_end_id: str,
        line_b_start_id: str,
        line_b_end_id: str,
        quadrant: int | None = None,
    ) -> bool:
        """py-slvs's addAngle takes a `supplement` flag choosing between
        constraining the angle to `degrees` or to its supplement
        (180 - degrees) - confirmed by direct experiment against the
        installed py-slvs build that this is a genuine, un-auto-resolved
        ambiguity (unlike the ordinary +/- sign of an angle/distance, which
        Newton's method already picks correctly to match whichever side the
        seed geometry is already on, from any seed, however far off).
        Always passing `False` here meant a Sketch already sitting near the
        *supplementary* configuration (e.g. one interior angle of a Polygon,
        mid-drag, while its neighbours hold the primary angle) would be
        forced to snap the ~135 degrees it already had to 45 - reported
        on-device as a dimension "flipping polarity" and, for a Polygon
        specifically, breaking its regular shape.

        Chooses whichever of `degrees`/`180 - degrees` is closer to the
        Lines' currently *measured* angle (the same "preserve what's
        already true" principle `_project_distance` below already uses for
        horizontal_distance/vertical_distance's sign) - a no-op returning
        False when either Line has zero current length, since there is no
        current angle to preserve in that case.

        With an explicit `quadrant` (`AngleConstraint.quadrant`) the choice is not a guess: the value is the angle between the two
        outward rays from the vertex, each flipped as the quadrant says, so the supplement is needed exactly when those rays and the
        Lines' own start-to-end directions disagree in sign an odd number of times. Parallel Lines (no vertex) fall back to the
        nearest rule."""
        a_start, a_end = self._points[line_a_start_id], self._points[line_a_end_id]
        b_start, b_end = self._points[line_b_start_id], self._points[line_b_end_id]
        a_dx, a_dy = a_end.x - a_start.x, a_end.y - a_start.y
        b_dx, b_dy = b_end.x - b_start.x, b_end.y - b_start.y
        a_len = math.hypot(a_dx, a_dy)
        b_len = math.hypot(b_dx, b_dy)
        if a_len == 0 or b_len == 0:
            return False
        if quadrant is not None:
            signs = angle_outward_ray_signs(a_start, a_end, b_start, b_end)
            if signs is not None:
                sign_a, sign_b = signs
                flip_a = -1 if quadrant & 1 else 1
                flip_b = -1 if quadrant & 2 else 1
                return sign_a * sign_b * flip_a * flip_b < 0
        cos_theta = max(-1.0, min(1.0, (a_dx * b_dx + a_dy * b_dy) / (a_len * b_len)))
        current_angle = math.degrees(math.acos(cos_theta))
        return abs((180.0 - degrees) - current_angle) < abs(degrees - current_angle)

    def coincident(self, point_a_handle: int, point_b_handle: int) -> int:
        return self._system.addPointsCoincident(
            point_a_handle, point_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def parallel(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addParallel(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def perpendicular(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addPerpendicular(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def equal_length(self, line_a_handle: int, line_b_handle: int) -> int:
        return self._system.addEqualLength(
            line_a_handle, line_b_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def equal_length_point_line_distance(
        self, point_handle: int, radius_line_handle: int, tangent_line_handle: int
    ) -> int:
        return self._system.addEqualLengthPointLineDistance(
            point_handle, radius_line_handle, tangent_line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_on_line(self, point_handle: int, line_handle: int) -> int:
        return self._system.addPointOnLine(
            point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_line_distance(self, point_handle: int, line_handle: int, value: float) -> int:
        return self._system.addPointLineDistance(
            value, point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def at_midpoint(self, point_handle: int, line_handle: int) -> int:
        return self._system.addMidPoint(
            point_handle, line_handle, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def arc_of_circle(self, center_handle: int, start_handle: int, end_handle: int) -> int:
        key = (center_handle, start_handle, end_handle)
        if key not in self._arc_handles:
            self._arc_handles[key] = self._system.addArcOfCircle(
                self._workplane, center_handle, start_handle, end_handle, group=_SOLVE_GROUP
            )
        return self._arc_handles[key]

    def horizontal_angle(self, line_start_id: str, line_end_id: str, degrees: float, quadrant: int | None) -> int:
        start, end = self._points[line_start_id], self._points[line_end_id]
        dx, dy = end.x - start.x, end.y - start.y
        if quadrant is not None:
            # The Line's own direction is start to end and the reference runs +x; each flipped ray turns the angle into its supplement.
            supplement = bool(quadrant & 1) != bool(quadrant & 2)
        else:
            length = math.hypot(dx, dy)
            current = math.degrees(math.acos(max(-1.0, min(1.0, dx / length)))) if length > 0 else degrees
            supplement = abs((180.0 - degrees) - current) < abs(degrees - current)
        line = self.line_segment(self.point2d(line_start_id), self.point2d(line_end_id))
        return self._system.addAngle(
            degrees, supplement, self._horizontal_ref_line_handle(), line, wrkpln=self._workplane, group=_SOLVE_GROUP
        )

    def point_angle(self, vertex_id: str, point1_id: str, point2_id: str, degrees: float, quadrant: int | None) -> int:
        v, a, b = self._points[vertex_id], self._points[point1_id], self._points[point2_id]
        if quadrant is not None:
            # The segments run from the vertex, so they are the rays themselves: one flipped ray makes it the supplement.
            supplement = bool(quadrant & 1) != bool(quadrant & 2)
        else:
            ax, ay, bx, by = a.x - v.x, a.y - v.y, b.x - v.x, b.y - v.y
            na, nb = math.hypot(ax, ay), math.hypot(bx, by)
            if na > 0 and nb > 0:
                current = math.degrees(math.acos(max(-1.0, min(1.0, (ax * bx + ay * by) / (na * nb)))))
                supplement = abs((180.0 - degrees) - current) < abs(degrees - current)
            else:
                supplement = False
        vertex = self.point2d(vertex_id)
        line1 = self.line_segment(vertex, self.point2d(point1_id))
        line2 = self.line_segment(vertex, self.point2d(point2_id))
        return self._system.addAngle(degrees, supplement, line1, line2, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def _point_on_circle_helper(self, center_id: str, radius_point_id: str, through_id: str, toward: float) -> int:
        """A solver-only point H on the line through `center_id` and `through_id`, at the circle's radius from the centre: two
        equations for its two unknowns. Seeded at centre + toward * radius along centre-to-`through` (toward +1: on `through`'s side,
        -1: the far side), which is the solution on that side when the shape is already right."""
        cx, cy = self.seed_xy(center_id)
        tx, ty = self.seed_xy(through_id)
        rx, ry = self.seed_xy(radius_point_id)
        radius = math.hypot(rx - cx, ry - cy)
        d = math.hypot(tx - cx, ty - cy)
        ux, uy = ((tx - cx) / d, (ty - cy) / d) if d > 1e-12 else (1.0, 0.0)
        helper = self.ephemeral_point2d_at(cx + toward * radius * ux, cy + toward * radius * uy)
        center = self.point2d(center_id)
        self.point_on_line(helper, self.line_segment(center, self.point2d(through_id)))
        self.equal_length(self.line_segment(center, helper), self.line_segment(center, self.point2d(radius_point_id)))
        return helper

    def point_circle_distance(self, point_id: str, center_id: str, radius_point_id: str, value: float, side: str) -> int:
        helper = self._point_on_circle_helper(center_id, radius_point_id, point_id, 1.0 if side == "min" else -1.0)
        return self.distance(self.point2d(point_id), helper, value)

    def circle_circle_distance(
        self, center1_id: str, radius1_id: str, center2_id: str, radius2_id: str, value: float, side: str
    ) -> int:
        toward = 1.0 if side == "min" else -1.0
        helper1 = self._point_on_circle_helper(center1_id, radius1_id, center2_id, toward)
        helper2 = self._point_on_circle_helper(center2_id, radius2_id, center1_id, toward)
        return self.distance(helper1, helper2, value)

    def line_circle_distance(
        self, line_start_id: str, line_end_id: str, center_id: str, radius_point_id: str, value: float, side: str
    ) -> int:
        sx, sy = self.seed_xy(line_start_id)
        ex, ey = self.seed_xy(line_end_id)
        cx, cy = self.seed_xy(center_id)
        rx, ry = self.seed_xy(radius_point_id)
        dx, dy = ex - sx, ey - sy
        length = math.hypot(dx, dy) or 1.0
        # The centre's signed distance from the line, in `point_line_distance`'s own convention ((p - s) x (e - s) / |e - s|).
        signed = ((cx - sx) * dy - (cy - sy) * dx) / length
        side_sign = -1.0 if signed < 0 else 1.0
        # Unit normal from the centre towards the line: the signed distance falls along (dy, -dx) / length.
        nx, ny = -side_sign * dy / length, side_sign * dx / length
        toward = 1.0 if side == "min" else -1.0
        radius = math.hypot(rx - cx, ry - cy)
        helper = self.ephemeral_point2d_at(cx + toward * radius * nx, cy + toward * radius * ny)
        center = self.point2d(center_id)
        line = self.line_segment(self.point2d(line_start_id), self.point2d(line_end_id))
        self.perpendicular(self.line_segment(center, helper), line)
        self.equal_length(self.line_segment(center, helper), self.line_segment(center, self.point2d(radius_point_id)))
        # Both sides of the circle are on the centre's side of the line while the line does not cut it: the value is signed alike.
        return self.point_line_distance(helper, line, side_sign * abs(value))

    def equal_line_arc_length(self, arc_handle: int, length: float) -> int:
        helper = self._system.addLineSegment(
            self._fixed_ref_point(0.0, 0.0), self._fixed_ref_point(length, 0.0), group=_FIXED_GROUP
        )
        return self._system.addEqualLineArcLength(helper, arc_handle, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def where_dragged(self, point_handle: int) -> int:
        return self._system.addWhereDragged(point_handle, wrkpln=self._workplane, group=_SOLVE_GROUP)

    def solved_point_ids(self) -> list[str]:
        return list(self._point_handles)

    def handle_for_point(self, point_id: str) -> int:
        return self._point_handles[point_id]


def solve_sketch(sketch: Sketch, anchor_point_ids: frozenset[str] = frozenset(), *, freedom: bool = True) -> SolveResult:
    """Build the py-slvs problem for `sketch`'s Points + Constraints, solve
    it, and write the resulting positions back onto `sketch.points` (best
    effort even when it doesn't fully converge). Does not mutate
    `sketch.constraints`.

    `anchor_point_ids` - drag-solve semantics: any Point id in this set
    holds exactly the x/y it already had (its position going into this
    solve, e.g. wherever the client just PATCHed it to mid-drag) rather
    than being free for the solver to move - see `_PySlvsBuilder`'s own
    doc comment for the fixed-group mechanism. Empty (the default)
    reproduces the previous behaviour exactly: nothing pinned beyond the
    sketch's own origin.

    If pinning those anchors leaves the system unable to converge (e.g. the
    dragged Point is Coincident with the fixed origin, or with another
    anchored Point - two fixed positions that a Constraint demands be
    equal, but aren't), the explicit Constraint wins: this retries once
    with no anchors at all and returns *that* result instead. Without this,
    the anchored attempt's non-convergence still writes back the anchored
    (dropped) position unchanged - since a Point pinned into the fixed
    group is never touched by the solve regardless of whether it
    converges - which looks like the drag "worked" until some unrelated
    later solve (with no anchor) finally pulls the Point back to satisfy
    the Constraint. Retrying immediately here gives the same end state
    without the confusing delay.

    Sketcher-roadmap Phase 4.3 v1: every id in `sketch.external_references`
    (a Point tracking a Body vertex from outside this Sketch) is pinned
    exactly like the origin already is, on *both* attempts - unlike
    `anchor_point_ids`, an external reference is never dropped on retry,
    since it represents fixed real-world geometry this Sketch has no
    business moving under any circumstance. This Sketch has no OCCT/Part
    access to *refresh* those positions from the Body's current topology
    (see `app.document.create_plane.refresh_external_references` for that
    half) - this only ever pins whatever `(x, y)` the Point already holds.

    On-device feedback ("converted edges... the converted entities should
    be projected onto the sketch plane and locked at that projection
    point"): a converted Arc/Circle's own centre (which OCCT gives no live
    vertex to track as an `external_references` entry) is pinned via a real
    `FixedConstraint` instead (see `app.document.router.convert_body_edge`)
    - that pins itself directly through `FixedConstraint.add_to_solver`
    (SolverBuilder.where_dragged), so unlike `external_references` it needs
    no entry in `locked_point_ids` here at all to stay immobile on both
    solve attempts.

    `freedom` (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1):
    on a converged solve, `freedom.analyse_freedom` replaces `dof` with the
    exact count and fills `free_point_ids` / `dof_is_lower_bound` (see
    `SolveResult`). It costs a few extra solves, so a caller that only
    needs the positions (the throttled mid-drag solve) passes False and
    gets `free_point_ids` None. A solve that did not converge gets no
    analysis: every unpinned Point is reported free.
    """

    locked_point_ids = frozenset(sketch.external_references)
    result = _solve_sketch_once(sketch, anchor_point_ids | locked_point_ids)
    if anchor_point_ids and not result.converged:
        result = _solve_sketch_once(sketch, locked_point_ids)
    if result.converged:
        _fix_circle_cardinal_point_signs(sketch)
    if freedom:
        # Imported here: `freedom` builds its probe systems with this module's `_build_system`.
        from app.sketch.freedom import analyse_freedom, unpinned_point_ids

        if result.converged:
            analysis = analyse_freedom(sketch)
            result.dof = analysis.dof
            result.dof_is_lower_bound = analysis.dof_is_lower_bound
            result.free_point_ids = sorted(analysis.free_point_ids)
        else:
            result.free_point_ids = sorted(unpinned_point_ids(sketch))
    return result


def _fix_circle_cardinal_point_signs(sketch: Sketch) -> None:
    """Corrects a Circle's four cardinal Points (see `Circle.
    cardinal_point_ids`'s own doc comment) back onto their own designated
    side of centre, if this solve flipped one to its mirror position.

    Each cardinal Point is solver-pinned by an `EqualRadiusConstraint`
    (radius) plus a zero-value `DistanceConstraint` (same X or Y as
    centre) - together those admit *two* valid positions (e.g. "same X,
    radius away" is satisfied by both North and South). At this *zero*
    value, `addPointsProjectDistance` gives no way to rule the wrong one
    out at the constraint level - confirmed empirically: neither a
    negative `value` nor swapping the two Point arguments changes which
    side it converges to, since `-0.0 == 0.0` either way. (This is
    specific to the zero-value case here - for a *nonzero* value the same
    primitive is fully signed and deterministic, see `_PySlvsBuilder.
    _project_distance`'s own doc comment for the unrelated bug that
    surfaced there.) In practice this means a large jump in
    centre's position (typing new coordinates, or a big/fast drag) can
    converge to the mirrored solution instead of the nearer, correct one -
    Newton's method just finds *a* valid position close to the previous
    one, and "close" stops meaning "on the right side" once centre has
    moved far enough. Since both solutions are exact mirror images of each
    other through centre (this is a discrete 2-fold ambiguity, not a
    partial/approximate error), the fix is a cheap direct reflection
    rather than a re-solve: whichever coordinate the flipped Point's own
    constraint left unconstrained (X for North/South, Y for East/West) is
    checked against its expected sign relative to centre, and mirrored
    through centre if it's backwards.
    """
    for circle in sketch.circles():
        if len(circle.cardinal_point_ids) != 4:
            continue
        center = sketch.points.get(circle.center_point_id)
        if center is None:
            continue
        north_id, east_id, south_id, west_id = circle.cardinal_point_ids
        for point_id, expect_positive, axis in (
            (north_id, True, "y"),
            (east_id, True, "x"),
            (south_id, False, "y"),
            (west_id, False, "x"),
        ):
            point = sketch.points.get(point_id)
            if point is None:
                continue
            actual = point.y - center.y if axis == "y" else point.x - center.x
            is_positive = actual > 0
            if is_positive != expect_positive and actual != 0:
                point.x = 2 * center.x - point.x
                point.y = 2 * center.y - point.y


def _independent_constraint_groups(points_by_constraint: dict[str, set[str]]) -> list[list[str]]:
    """The constraints sent to py-slvs, split into groups that share no free Point (union-find over the Points each one touched,
    see `_PySlvsBuilder.record_points`). Constraints in different groups move disjoint parameters, so neither group can make
    the other fail. Each group keeps the constraints' own order."""
    parent: dict[str, str] = {}

    def find(key: str) -> str:
        while parent[key] != key:
            parent[key] = parent[parent[key]]
            key = parent[key]
        return key

    for constraint_id, point_ids in points_by_constraint.items():
        parent.setdefault(constraint_id, constraint_id)
        for point_id in point_ids:
            node = "p:" + point_id
            parent.setdefault(node, node)
            parent[find(constraint_id)] = find(node)

    groups: dict[str, list[str]] = {}
    for constraint_id in points_by_constraint:
        groups.setdefault(find(constraint_id), []).append(constraint_id)
    return list(groups.values())


def _failed_ids_in_conflicting_groups(
    sketch: Sketch,
    anchor_point_ids: frozenset[str],
    failed_ids: list[str],
    points_by_constraint: dict[str, set[str]],
    start_positions: dict[str, tuple[float, float]],
) -> list[str]:
    """py-slvs's own failed list, narrowed to the groups (see `_independent_constraint_groups`) that cannot be solved on their own.

    Why: both apps keep a constraint made on a sketch that is already not converged (a conflict the user kept) unless this
    list names it (VR `SketchSession._taken_back`, the flat app's take-back). py-slvs's raw list is not reliable for that:
    on arm64 (the Pi 5 server) it named a Horizontal on a line with no connection to a kept 10-vs-12 distance conflict, so
    every new constraint anywhere in the sketch would be taken back (DIDSA-CAD PR #386,
    `tests/test_sketch_solver_answers.py`). Here each group holding a named constraint is re-solved alone, from the same
    starting positions and with the same rules (`_solve_sketch_once`, without this narrowing), and only the named
    constraints of groups that still do not converge are kept. Never narrows to nothing: if every group solves alone, py-slvs's
    list is returned unchanged."""
    groups = _independent_constraint_groups(points_by_constraint)
    if len(groups) < 2:
        return failed_ids
    group_of = {constraint_id: index for index, group in enumerate(groups) for constraint_id in group}
    # Constraints py-slvs never saw (provisional dimensions, those an arc entity already states) add no equations; every
    # re-solve keeps them so that the rules reading them see the same sketch.
    unsent = {constraint_id for constraint_id in sketch.constraints if constraint_id not in points_by_constraint}

    conflicting: set[int] = set()
    for index in sorted({group_of[c] for c in failed_ids if c in group_of}):
        members = set(groups[index]) | unsent
        scratch = copy.copy(sketch)
        scratch.points = {}
        for point_id, point in sketch.points.items():
            scratch_point = copy.copy(point)
            scratch_point.x, scratch_point.y = start_positions[point_id]
            scratch.points[point_id] = scratch_point
        scratch.constraints = {c: constraint for c, constraint in sketch.constraints.items() if c in members}
        if not _solve_sketch_once(scratch, anchor_point_ids, narrow_failed=False, find_failed=False).converged:
            conflicting.add(index)

    narrowed = [c for c in failed_ids if group_of.get(c) in conflicting]
    return narrowed or failed_ids


def _build_system(
    sketch: Sketch, points: dict[str, Point], anchor_point_ids: frozenset[str]
) -> tuple["slvs.System", _PySlvsBuilder, dict[int, str], dict[str, set[str]]]:
    """A py-slvs system for `sketch`'s solver constraints (`_solver_constraints`), every Point seeded from `points` (the sketch's own,
    or scratch copies: the builder only reads them). Pinned: the origin and `anchor_point_ids`. Returns the system, its builder, the
    constraint id of each constraint handle, and the free Points each constraint touched (`_PySlvsBuilder.record_points`)."""
    system = slvs.System()
    # The "V" suffix matters: addPoint3d (no V) takes existing param
    # *handles*, not raw coordinate values - passing literal 0/0/0 there
    # silently wires the origin to invalid param handle 0, which only
    # surfaces once a constraint dereferences a point's absolute (rather
    # than workplane-relative) position, e.g. AngleConstraint.
    origin = system.addPoint3dV(0, 0, 0, group=_FIXED_GROUP)
    normal = system.addNormal3dV(1, 0, 0, 0, group=_FIXED_GROUP)
    workplane = system.addWorkplane(origin, normal, group=_FIXED_GROUP)

    builder = _PySlvsBuilder(
        system,
        workplane,
        points,
        origin_point_id=sketch.origin_point_id,
        anchor_point_ids=anchor_point_ids,
    )

    constraint_id_by_handle: dict[int, str] = {}
    points_by_constraint: dict[str, set[str]] = {}
    # A provisional dimension is not yet confirmed by the user and contributes zero DOF-removal, exactly as if it didn't exist, until
    # confirmed (see DistanceConstraint.provisional's own doc comment); see `_solver_constraints` for the other ones left out.
    for constraint in _solver_constraints(sketch):
        builder.record_points()
        handle = constraint.add_to_solver(builder)
        points_by_constraint[constraint.id] = builder.recorded_points()
        constraint_id_by_handle[handle] = constraint.id

    # Register every Point - not just ones a Constraint happens to
    # reference - so its free parameters are counted toward `dof`.
    # `point2d` is idempotent (a no-op for a Point already registered by a
    # Constraint above), and the Sketch's own origin Point is still pinned
    # into the fixed group exactly as before (see _PySlvsBuilder.point2d).
    for point_id in sketch.points:
        builder.point2d(point_id)
    return system, builder, constraint_id_by_handle, points_by_constraint


def read_solved_positions(system: "slvs.System", builder: _PySlvsBuilder) -> dict[str, tuple[float, float]]:
    """Every sketch Point's (x, y) as `system` now holds it."""
    positions = {}
    for point_id in builder.solved_point_ids():
        handle = builder.handle_for_point(point_id)
        positions[point_id] = (
            system.getParam(system.getEntityParam(handle, 0)).val,
            system.getParam(system.getEntityParam(handle, 1)).val,
        )
    return positions


def solve_is_accepted(sketch: Sketch, result_code: int) -> bool:
    """Whether a solve whose positions are already written to `sketch.points` counts as converged: `result_code` 0, or one of the
    overrides below (the residual check, the Slot and Ellipse rules), and every measured dimension holding either way.
    `_solve_sketch_once` and `freedom.analyse_freedom`'s probes both decide by this, so a probe is never trusted on a looser rule
    than the solve it measures. Part 4 of the DOF plan deletes the overrides; then this is `result_code == 0` plus the measured
    dimensions. A Point that is not finite is never a solution: the residual check would read a residual compared with NaN as
    satisfied."""
    if not all(math.isfinite(point.x) and math.isfinite(point.y) for point in sketch.points.values()):
        return False
    converged = result_code == 0
    residual_result = _residual_verified_convergence(sketch) if not converged else None
    ellipse_owned_at_midpoint_ids = (
        _ellipse_owned_at_midpoint_constraint_ids(sketch) if not converged and residual_result is None else frozenset()
    )
    if residual_result is True:
        # Stacked redundancy (e.g. a Polygon's own already-redundant
        # EqualLength/EqualRadius/Angle chain plus a further genuinely-
        # implied Constraint on top, like an "across flats" LineDistance
        # between two opposite edges, or a Horizontal/Vertical constraint
        # on one of its own edges) - see `_residual_verified_convergence`'s
        # own doc comment for why `result_code` alone can't tell this apart
        # from a real conflict here.
        converged = True

    if (
        not converged
        and residual_result is None
        and result_code in (4, 5)
        and any(isinstance(c, (TangentConstraint, EqualRadiusConstraint)) for c in sketch.constraints.values())
        and all(
            isinstance(c, _REDUNDANCY_SAFE_CONSTRAINT_TYPES)
            or (isinstance(c, AtMidpointConstraint) and c.id in ellipse_owned_at_midpoint_ids)
            for c in sketch.constraints.values()
        )
    ):
        # A Slot's closed loop of 2 Arcs + 2 Lines, tied together with
        # Tangent/EqualRadius constraints, is *mathematically* over-
        # determined by exactly one redundant equation (radius + centre
        # positions alone fully determine every rim Point once tangency and
        # equal-radius are enforced). Upstream SolveSpace documents this
        # exact situation as SLVS_RESULT_REDUNDANT_OKAY=4 ("solved
        # correctly despite a redundant constraint"); the installed py-slvs
        # fork here (realthunder/solvespace) empirically reports 5 for it
        # instead - confirmed by comparing a genuinely inconsistent system
        # (contradictory DistanceConstraints on the same two points,
        # result_code=1, never 4/5) against a Slot's own constraint set,
        # which converges to numerically exact tangency (perpendicular
        # distance from each Arc's centre to each Line equals its radius,
        # to 4 decimal places) across varied starting positions, a live
        # point drag, and a live radius edit - every time.
        #
        # This override is intentionally narrow rather than a blanket
        # `result_code in (0, 4, 5)`: `_REDUNDANCY_SAFE_CONSTRAINT_TYPES`
        # excludes AtMidpointConstraint on purpose, because
        # test_two_at_midpoint_constraints_on_the_same_point_is_singular_
        # once_hv_ties_diagonals_together (test_stage15_constraints.py)
        # proves the *same* result_code can also mean a genuinely under-
        # constrained shape (an HV-constrained rectangle whose width/
        # height/position are never actually pinned) that py-slvs
        # nonetheless reports as dof == 0 - a real false positive a
        # blanket override would have silently reintroduced. Now only
        # reached once the stronger residual-verified check above has
        # already had - and passed up - its own chance to rule on the
        # Sketch, so this is a documented fallback for constraint-type
        # combinations that check doesn't understand, not the primary
        # source of truth it used to be.
        converged = True

    if (
        not converged
        and residual_result is None
        and result_code in (4, 5)
        and any(isinstance(entity, (Ellipse, EllipseArc)) for entity in sketch.entities.values())
        and all(
            isinstance(c, _REDUNDANCY_SAFE_CONSTRAINT_TYPES)
            or (isinstance(c, AtMidpointConstraint) and c.id in ellipse_owned_at_midpoint_ids)
            for c in sketch.constraints.values()
        )
    ):
        # Fixing an Ellipse or EllipseArc (any Point of it - drag,
        # FixedConstraint/Fix, or the fixed-group `anchor_point_ids` drag-
        # solve mechanism) is *always* reported redundant by this py-slvs
        # build, regardless of exactly which/how many of the entity's own
        # Points end up fixed: `add_ellipse`/`add_ellipse_arc` always tie
        # major_point/minor_point to centre via a DistanceConstraint (the
        # radius) - once every Point a DistanceConstraint references is
        # fixed/anchored, that constraint's row in the solver's Jacobian is
        # identically zero (no remaining free unknown it has any derivative
        # with respect to), which this build's rank-deficiency detection
        # reports as `result_code` 4/5 even though the equation is,
        # numerically, already exactly satisfied - confirmed empirically:
        # this reproduces identically whether the centre/axis Points are
        # pinned via `FixedConstraint`/`where_dragged` (a real, independent
        # extra equation) or via `anchor_point_ids`' fixed-group placement
        # (zero extra equations at all), so it is not an artifact of *how*
        # the Points get fixed - it's inherent to fixing any
        # DistanceConstraint-bearing entity at all, and confirmed to
        # reproduce identically for EllipseArc's own two internal
        # PointOnEllipseConstraint instances (start/end pinned onto the
        # curve) once centre/major/minor are also fixed. Circle has the
        # exact same structure (cardinal Points each tied to centre via
        # EqualRadius/Distance) and is already rescued by the override
        # immediately above this one - Ellipse/EllipseArc need their own
        # because neither has a Tangent/EqualRadius of its own to trigger
        # that one. EllipseArc itself never creates an AtMidpointConstraint
        # at all (see that class's own docstring for why - no negative/
        # opposite axis tips), so `ellipse_owned_at_midpoint_ids` only ever
        # matters for a *plain* Ellipse sharing this Sketch; seeing `all(...)`
        # explicitly matches those specific, identified instances via
        # `_ellipse_owned_at_midpoint_constraint_ids` (see that function's
        # own doc comment for why only *these* are safe to trust, unlike an
        # arbitrary user-created AtMidpointConstraint elsewhere).
        converged = True

    if converged and not _measured_dimensions_hold(sketch):
        converged = False
    return converged


def _solve_sketch_once(
    sketch: Sketch, anchor_point_ids: frozenset[str], *, narrow_failed: bool = True, find_failed: bool = True
) -> SolveResult:
    """One py-slvs solve attempt - see `solve_sketch` for the retry-without-
    anchors fallback built on top of this.

    Always builds and solves the system - including every Point, even ones
    no Constraint references - rather than skipping straight to a canned
    "nothing to solve" result whenever `sketch.constraints` is empty. It
    used to skip (hardcoding `dof=0`), which was harmless before `dof` had
    any UI meaning, but is wrong once it does (see Bug-fix round item: the
    sketcher's "fully constrained" indicator/line colouring): a sketch with
    free, unconstrained geometry and zero Constraints is exactly the
    opposite of fully constrained, and must report a nonzero `dof`
    (verified directly against the installed py-slvs wheel - solving an
    otherwise-empty constraint set is safe and reports the correct free
    parameter count, not an error).
    """

    # Where every Point starts, for the diagnostic re-solve and `_failed_ids_in_conflicting_groups` (the solve below writes its
    # result over them).
    start_positions = {point_id: (point.x, point.y) for point_id, point in sketch.points.items()}
    system, builder, constraint_id_by_handle, points_by_constraint = _build_system(sketch, sketch.points, anchor_point_ids)

    # `reportFailed=False`: with it True, py-slvs runs SolveSpace's "which constraint to remove" search (one rank test per
    # constraint) on every redundant system, and this app's sketches are redundant all the time (plan
    # docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1a: 2,087 ms against 15 ms on 25 dimensioned rectangles, same result
    # code). The failed list is only read when the solve is not converged, so it comes from a second solve on that path (below).
    result_code = system.solve(group=_SOLVE_GROUP, reportFailed=False)

    # Point positions are written back *before* either redundancy override
    # (in `solve_is_accepted`) (both the narrow one and the residual-based one) rather than
    # after, the same "best effort even when it doesn't fully converge"
    # behaviour this function has always had - `_residual_verified_
    # convergence` needs the just-solved positions in `sketch.points` to
    # check against.
    for point_id in builder.solved_point_ids():
        handle = builder.handle_for_point(point_id)
        u_param = system.getEntityParam(handle, 0)
        v_param = system.getEntityParam(handle, 1)
        point = sketch.points[point_id]
        point.x = system.getParam(u_param).val
        point.y = system.getParam(v_param).val

    # Bug fix (on-device feedback: a Polygon's own edge, given a Horizontal
    # constraint plus a further "across flats" LineDistanceConstraint, was
    # reported as over-constrained/not-fully-solved even though the
    # geometry was genuinely consistent): this residual-verified check is
    # now run *before* the narrower Slot-shaped override below, not after.
    # `HorizontalConstraint`/`VerticalConstraint` are members of both
    # `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` (below) and, as of this fix,
    # `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES` - so a Polygon's own
    # EqualRadius chain plus a Horizontal constraint satisfied the older
    # override's own trigger condition (`any(...EqualRadiusConstraint...)`)
    # and got blindly trusted on `result_code in (4, 5)` alone, without ever
    # actually checking whether the Horizontal constraint (or anything
    # else) was satisfied - confirmed directly: a genuinely *unconverged*
    # solve (a Polygon edge nowhere near horizontal) was accepted as
    # `converged=True` purely because it shared a result_code with a
    # real Slot. Running the stronger, numerically-verified check first
    # whenever every Constraint type is one it actually understands closes
    # that gap without weakening the older override's own already-narrow
    # scope for the Sketches it's still needed for (whatever mix of
    # `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` types the residual checker
    # doesn't yet know how to verify).
    # `residual_result` (in `solve_is_accepted`) is deliberately tri-state (`True`/`False`/`None`,
    # not a plain `bool`) - see `_residual_verified_convergence`'s own doc
    # comment for the bug a plain `bool` caused there: the narrow override
    # after it must only run when residual verification couldn't
    # rule on this Sketch at all (`None`), never when it confidently ruled
    # `False`.
    converged = solve_is_accepted(sketch, result_code)

    # `system.Dof` is exact only when the system has no redundant equation (`result_code` 0): SolveSpace counts it after its rank
    # test passes. On a redundant system it is parameters minus equations, a lower bound (a redundant equation takes away a degree of
    # freedom it does not really remove: a Slot read 0 with 3 left). `solve_sketch` replaces it with `freedom.analyse_freedom`'s
    # exact count unless the caller opts out; this raw value is what is left on the opt-out and on a solve that did not converge.
    # (The provisional floor and `_has_free_motion` that used to patch it here went with part 1 of the plan: the analysis leaves
    # provisional dimensions out exactly as the solve does, so a radius nothing else fixes is free and one an Equal Radius fixes is
    # not.)
    dof = system.Dof

    # Bug fix (on-device feedback: a Polygon's own across-flats
    # LineDistanceConstraint - or a Horizontal/Vertical one on an edge -
    # left every one of the Polygon's Points shown/treated as
    # over-constrained client-side, even though `converged` above is
    # correctly `True`): py-slvs's own failed list is a raw diagnostic
    # from *before* either redundancy override ran, and is populated
    # whenever `result_code != 0` - exactly the case both overrides above
    # exist to reinterpret as a genuine, consistent solve. The client
    # (`SketchController.backendFlaggedOverConstrainedPointIds`) trusts
    # this list unconditionally to flag/redden/un-drag Points, with no
    # `converged` check of its own. Nothing "failed" once the solve is
    # reported converged, so the list is only ever meaningful - and only
    # ever populated - alongside `converged=False`.
    #
    # It comes from a second solve, made only on that path (plan part 1a): the same system rebuilt from the same starting positions,
    # solved with `reportFailed=True`. Same Newton from the same start, so it ends where the first one did; its positions are not
    # written back (the first solve's already are), only `system.Failed` is read from it.
    solver_reported_failed_constraint_ids: list[str] = []
    if not converged and find_failed:
        start_points = {point_id: Point(id=point_id, x=x, y=y) for point_id, (x, y) in start_positions.items()}
        diagnostic, _, diagnostic_ids_by_handle, _ = _build_system(sketch, start_points, anchor_point_ids)
        diagnostic.solve(group=_SOLVE_GROUP, reportFailed=True)
        solver_reported_failed_constraint_ids = [
            diagnostic_ids_by_handle[handle] for handle in diagnostic.Failed if handle in diagnostic_ids_by_handle
        ]
    if solver_reported_failed_constraint_ids and narrow_failed:
        solver_reported_failed_constraint_ids = _failed_ids_in_conflicting_groups(
            sketch, anchor_point_ids, solver_reported_failed_constraint_ids, points_by_constraint, start_positions
        )

    blamed_constraint_ids: list[str] = []
    if not converged:
        newest_constraint = list(sketch.constraints.values())[-1]
        blamed_constraint_ids = [newest_constraint.id]

    if not sketch.constraints:
        detail = "No constraints to solve."
    elif converged:
        detail = "Solve converged."
    else:
        detail = (
            "Solve did not fully converge. blamed_constraint_ids names the "
            "most-recently-added constraint by convention only - it is not "
            "a diagnosed root cause. py-slvs's own failed-constraint report "
            "(solver_reported_failed_constraint_ids) tends to list every "
            "constraint in an inconsistent system rather than a single "
            "culprit, which is why it isn't used for blame."
        )

    return SolveResult(
        converged=converged,
        dof=dof,
        result_code=result_code,
        blamed_constraint_ids=blamed_constraint_ids,
        solver_reported_failed_constraint_ids=solver_reported_failed_constraint_ids,
        detail=detail,
        # A lower bound unless py-slvs certified a full-rank system (code 0) that converged with no drag anchor pinned: anchors take
        # away freedom the sketch itself does not (an anchor on a Point the sketch already pins, the origin, an external reference
        # or a Fixed Point, takes nothing, so it does not count), and a solve that did not converge (a measured dimension can fail at
        # code 0) has no meaningful count.
        dof_is_lower_bound=result_code != 0 or not converged or any(
            point_id != sketch.origin_point_id and not sketch.is_point_locked(point_id) for point_id in anchor_point_ids
        ),
    )
