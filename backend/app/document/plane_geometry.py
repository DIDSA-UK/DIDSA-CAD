"""Pure-Python plane-geometry math for CreatePlaneFeature's NORMAL_TO_LINE_
AT_POINT case (C2) plus the fixed-plane basis table every Sketch embedding
(fixed or, since C3, anchored to a custom plane) is built from - deliberately
has no OCCT/pythonocc-core import anywhere in this file (only app.sketch.
models/store, themselves OCCT-free), so the point-on-line/off-line validation
this prompt's own testing instructions call out can run for real in this
sandbox, unlike almost every other backend prompt's geometry construction.
See app.document.create_plane for the OFFSET_FACE/MIDPLANE cases, which do
need OCCT (a planarity/parallelism check has no OCCT-free equivalent).
"""

import math

from fastapi import HTTPException

from app.document.models import ResolvedPlane
from app.sketch.intersections import angle_in_ccw_sweep
from app.sketch.models import Arc, Line, Plane, Point, SketchEntityRef
from app.sketch.store import get_sketch_or_404, resolve_sketch_entity

Vector3 = tuple[float, float, float]


# C3: the exact fixed-plane origin/basis every Sketch on a fixed `Plane`
# embeds through - matches `_sketch_point_to_world` below (and the client's
# own `sketchPointToWorld`, client/lib/viewport3d/sketch_geometry_3d.dart)
# exactly: `origin + x * x_axis + y * y_axis` must reproduce the same
# world point `_sketch_point_to_world(plane, x, y)` already returns for
# every (x, y).
#
# XZ's `x_axis` is `(-1, 0, 0)`, not `(1, 0, 0)` - fixed after being flagged
# as a real, confirmed bug (not "an accident of history" to leave alone, as
# an earlier version of this comment claimed): `x_axis cross y_axis` must
# equal `normal` for a right-handed basis, and with `y_axis=(0,0,1)`,
# `normal=(0,1,0)`, only `x_axis=(-1,0,0)` satisfies that - `(1,0,0)` gives
# `x_axis cross y_axis = (0,-1,0) = -normal`, a left-handed basis. Every
# Sketch on the XZ plane was being built with inverted chirality as a
# result (confirmed both by direct calculation here and by a user's own
# on-device A/B test: a shape modelled in DIDSA-CAD and opened in Blender
# read correctly there, but mirrored in DIDSA-CAD's own mesh viewer after a
# round trip through this plane). `y_axis` (not `x_axis`) was kept as the
# fix point deliberately: `y_axis=(0,0,1)` means a Sketch's own local +Y
# ("up" on the 2D sketch canvas) still maps to world +Z, so this fix only
# flips the *horizontal* (local X) direction on this one plane, not
# vertical - the more surprising of the two possible one-axis-negation
# fixes would have been flipping which way "up" points.
_PLANE_BASIS: dict[Plane, ResolvedPlane] = {
    Plane.XY: ResolvedPlane(
        origin=(0.0, 0.0, 0.0), normal=(0.0, 0.0, 1.0), x_axis=(1.0, 0.0, 0.0), y_axis=(0.0, 1.0, 0.0)
    ),
    Plane.XZ: ResolvedPlane(
        origin=(0.0, 0.0, 0.0), normal=(0.0, 1.0, 0.0), x_axis=(-1.0, 0.0, 0.0), y_axis=(0.0, 0.0, 1.0)
    ),
    Plane.YZ: ResolvedPlane(
        origin=(0.0, 0.0, 0.0), normal=(1.0, 0.0, 0.0), x_axis=(0.0, 1.0, 0.0), y_axis=(0.0, 0.0, 1.0)
    ),
}


def sketch_basis_for_plane(plane: Plane) -> ResolvedPlane:
    """C3: the full basis (see `ResolvedPlane`) for one of the three fixed
    reference planes - the "anchor plane" every Sketch resolved to before
    C3 implicitly used, now made explicit so `app.document.extrude` and
    `app.document.create_plane` can treat a fixed-plane Sketch and a
    custom-plane-anchored one (C3) identically once each has its own
    `ResolvedPlane`."""
    return _PLANE_BASIS[plane]


def oriented_basis_for_plane(plane: Plane, *, flip: bool, rotation_quarter_turns: int) -> ResolvedPlane:
    """Sketcher-roadmap Phase 5: `sketch_basis_for_plane(plane)`'s own
    x_axis/y_axis, with a Sketch's own `flip`/`rotation_quarter_turns`
    (see `Sketch`'s own doc comment) applied on top - `origin`/`normal`
    are unaffected (a flip/rotation happens *within* the plane, not out of
    it). `flip` mirrors the local +X axis (negates `x_axis`) first;
    `rotation_quarter_turns` (already normalized into `0..3` by
    `Sketch.set_orientation` - an out-of-range value here would silently
    rotate the wrong number of times) then rotates the resulting
    (x_axis, y_axis) pair 90 degrees CCW around `normal`, that many times.
    A single 90-degree CCW turn maps `x_axis -> y_axis`, `y_axis ->
    -x_axis` (the standard axis-rotation formula: for a right-handed
    (x_axis, y_axis, normal) triple, rotating the *frame* by +90 degrees
    around `normal` sends old +Y where new +X now points).

    `basis_point`/`_basis_vector` below are unaffected - they only ever
    read `origin`/`x_axis`/`y_axis` off whatever `ResolvedPlane` they're
    given, so a Sketch's oriented basis flows through identically to the
    unoriented one everywhere those already do."""
    return apply_orientation(_PLANE_BASIS[plane], flip=flip, rotation_quarter_turns=rotation_quarter_turns)


def apply_orientation(basis: ResolvedPlane, *, flip: bool, rotation_quarter_turns: int) -> ResolvedPlane:
    """`oriented_basis_for_plane`'s own flip-then-rotate transform,
    generalized to start from any `ResolvedPlane` rather than only a fixed
    `Plane`'s - a custom (`CreatePlaneFeature`) plane's own resolved basis
    is exactly as valid a starting point. Bug fix: `basis_for_sketch`
    (app.document.create_plane) used to resolve a custom-plane Sketch's
    embedding straight from `resolve_create_plane_from_bodies`, silently
    ignoring that Sketch's own `flip`/`rotation_quarter_turns` entirely -
    the orientation confirm step's flip/rotate controls had no effect on
    the real Extrude solid for a custom-plane Sketch, only on its 2D/3D
    sketch-environment rendering (which built its own basis correctly via
    `SketchPlaneBasis.oriented`/`.withOrientation` client-side)."""
    x_axis = basis.x_axis
    y_axis = basis.y_axis
    if flip:
        x_axis = tuple(-c for c in x_axis)
    for _ in range(rotation_quarter_turns):
        x_axis, y_axis = y_axis, tuple(-c for c in x_axis)
    return ResolvedPlane(origin=basis.origin, normal=basis.normal, x_axis=x_axis, y_axis=y_axis)


def _cross(a: Vector3, b: Vector3) -> Vector3:
    ax, ay, az = a
    bx, by, bz = b
    return (ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx)


def is_mirrored_basis(basis: ResolvedPlane) -> bool:
    """Whether `basis`'s own `(x_axis, y_axis, normal)` triple is
    left-handed (`x_axis cross y_axis` points *opposite* `normal`) rather
    than the right-handed convention every fixed/custom plane is supposed
    to hold - true exactly when a Sketch's own orientation has been
    flipped (`apply_orientation`'s `flip` support, above, negates `x_axis`
    alone, which inverts the triple's handedness on its own).

    Bug fix (on-device feedback, confirmed by direct numeric simulation,
    not just reasoning about it - a first attempt at "fixing" `app.
    document.extrude.arc_axis` itself, by deriving a canonicalized
    right-handed X reference direction instead of using the real
    `x_axis`, turned out to reproduce the *exact same wrong result* the
    original bug did): a Slot's own semicircular end-cap Arcs came out
    concave instead of convex, and a Trim/Extend-closed Arc+Line loop
    extruded the wrong, excluded side - both only on a *mirrored* Sketch.

    A mirror transform genuinely is supposed to reverse apparent CCW/CW
    for anything embedded through it (that's what mirroring a curved
    shape means) - `app.document.extrude.arc_axis` already does the
    right thing by passing the real (possibly left-handed) `x_axis`
    straight through to OCCT's `gp_Ax2`. The actual fix lives in `app.
    document.extrude.wire_for_profile`'s own Arc branch: it swaps which
    Point is passed as P1 vs P2 to `BRepBuilderAPI_MakeEdge(gp_Circ, P1,
    P2)` whenever `is_mirrored_basis` is true - confirmed by simulating
    the *entire* local arc's own point-by-point transform into world
    space (not just its two endpoints) and checking which of "real
    x_axis, real P1/P2 order" vs "real x_axis, swapped P1/P2 order" vs
    "canonicalized x_axis" actually reproduces that ground truth; only
    the swap does.

    Kept in this OCCT-free module (rather than alongside `wire_for_profile`
    in `app.document.extrude`, which imports pythonocc-core at module
    level and so can't be executed in every test environment)
    specifically so this fix's own geometry math has a real,
    always-runnable test."""
    return _dot(_cross(basis.x_axis, basis.y_axis), basis.normal) < 0.0


def _dot(a: Vector3, b: Vector3) -> float:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _normalized(v: Vector3) -> Vector3:
    length = math.sqrt(sum(c * c for c in v))
    return tuple(c / length for c in v)


def arbitrary_perpendicular_basis(normal: Vector3) -> tuple[Vector3, Vector3]:
    """C3: an arbitrary (but deterministic) orthonormal (x_axis, y_axis) pair
    perpendicular to `normal`, for the plane types that have no natural
    in-plane reference direction of their own (`NORMAL_TO_LINE_AT_POINT`,
    `MIDPLANE`, and - C4 - `NORMAL_TO_EDGE_THROUGH_VERTEX`) - unlike
    `_PLANE_BASIS` above, there is no pre-existing convention such a plane
    needs to match, so any valid right-handed (x_axis, y_axis, normal)
    triple is equally correct; this just needs to be deterministic (the
    same `normal` always yields the same basis) so a live-recomputed plane
    doesn't visually "spin" between requests.

    Picks whichever of world +Z or +Y is *less* parallel to `normal` as a
    reference vector (avoiding the degenerate near-parallel case that would
    otherwise blow up the cross product's normalization), then derives
    `x_axis = normalize(reference x normal)` and `y_axis = normal x x_axis`
    (already unit length, since `normal`/`x_axis` are orthonormal).

    C4: public (no leading underscore) since `app.document.create_plane`'s
    `resolve_normal_to_edge_through_vertex_from_bodies` now also needs it,
    for exactly the same "no natural in-plane reference" reason."""
    _, _, nz = normal
    reference: Vector3 = (0.0, 0.0, 1.0) if abs(nz) < 0.9 else (0.0, 1.0, 0.0)
    x_axis = _normalized(_cross(reference, normal))
    y_axis = _cross(normal, x_axis)
    return x_axis, y_axis


def basis_point(basis: ResolvedPlane, x: float, y: float) -> Vector3:
    """`basis`'s own local (x, y) -> world-space point mapping:
    `origin + x * x_axis + y * y_axis`.

    C4: public (no leading underscore) since `app.document.create_plane`'s
    `resolve_point_ref_position` now also needs it, to map a `THREE_POINTS`
    Sketch-Point `PointRef`'s local coordinates into world space through its
    own Sketch's resolved basis."""
    ox, oy, oz = basis.origin
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    return (ox + x * xx + y * yx, oy + x * xy + y * yy, oz + x * xz + y * yz)


def world_point_to_basis(basis: ResolvedPlane, point: Vector3) -> tuple[float, float]:
    """The inverse of `basis_point`: a world-space `point`'s local (x, y)
    within `basis`. `x_axis`/`y_axis` are always unit vectors (every
    `ResolvedPlane` this codebase ever produces is right-handed and
    orthonormal - see e.g. `_PLANE_BASIS`'s own doc comment), so projecting
    `point - origin` onto each via a plain dot product recovers exactly the
    coefficients `basis_point` would have needed to reproduce it - no
    matrix inversion needed.

    Sketcher-roadmap Phase 4.3 v1: the one piece `app.document.create_plane.
    resolve_external_vertex_position` needs to turn a Body vertex's
    resolved world position into the Sketch-local (x, y) an
    `ExternalVertexReference` Point is materialized at."""
    dx, dy, dz = _sub(point, basis.origin)
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    return (dx * xx + dy * xy + dz * xz, dx * yx + dy * yy + dz * yz)


def signed_distance_to_plane(basis: ResolvedPlane, point: Vector3) -> float:
    """On-device feedback ("when I offset a curved edge it creates a
    straight line"): the piece `resolve_planar_circle` needs that
    `world_point_to_basis` alone doesn't give - how far `point` sits
    *off* `basis`'s own plane (its component along `normal`), not just
    where it projects *onto* it. Positive on the side `normal` points
    towards."""
    return _dot(_sub(point, basis.origin), basis.normal)


def resolve_planar_circle(
    basis: ResolvedPlane,
    *,
    circle_center: Vector3,
    circle_axis: Vector3,
    circle_radius: float,
    tolerance: float = 1e-4,
) -> tuple[float, float, float] | None:
    """On-device feedback ("when I offset a curved edge it creates a
    straight line"): `Sketch.offset_chain`'s (and Convert Entities'/Offset's
    body-edge-picking) missing piece for a circular Body edge - whether
    its underlying OCCT circle actually lies *in* `basis`'s own plane, and
    if so, its centre projected into that plane's local (x, y).
    `circle_radius` passes straight through unchanged: a circle coplanar
    with a *flat* embedding plane is never foreshortened, so there is no
    "effective 2D radius" distinct from its real 3D one the way there
    would be for e.g. an ellipse cross-section.

    A circle is coplanar with a plane exactly when its own axis (normal)
    is parallel or anti-parallel to the plane's normal *and* its centre
    lies on the plane (the axis check alone only proves the two planes are
    parallel, not coincident - a circle sitting in a parallel plane a
    fixed distance away would pass an axis-only check while still being
    very much not embeddable as flat 2D geometry here). Both checks use
    the same `tolerance` (unitless for the axis's own dot product, world
    units for the centre's off-plane distance) - deliberately loose enough
    to tolerate ordinary floating-point noise from OCCT's own tessellation/
    projection pipeline while still rejecting a curve that's genuinely not
    flat against this plane (e.g. a helix, or a circle on an unrelated
    face). Returns `None` when either check fails - callers fall back to
    the existing chord-Line behaviour in that case, exactly as before this
    fix existed.
    """
    axis = _normalized(circle_axis)
    if abs(abs(_dot(axis, basis.normal)) - 1.0) > tolerance:
        return None
    if abs(signed_distance_to_plane(basis, circle_center)) > tolerance:
        return None
    center_x, center_y = world_point_to_basis(basis, circle_center)
    return (center_x, center_y, circle_radius)


def resolve_planar_ellipse(
    basis: ResolvedPlane,
    *,
    centre: Vector3,
    axis: Vector3,
    x_direction: Vector3,
    major_radius: float,
    minor_radius: float,
    tolerance: float = 1e-4,
) -> tuple[float, float, float, float, float] | None:
    """`resolve_planar_circle`'s sibling for an ELLIPTICAL Body edge (reference-overhaul R-F): whether the ellipse lies in `basis`'s own plane (its normal parallel to the plane's and its
    centre on the plane) and, if so, its centre in the sketch's (x, y), its two radii and the angle (radians from the sketch's +x) of its major axis. None when it is not flat in this plane."""
    normal = _normalized(axis)
    if abs(abs(_dot(normal, basis.normal)) - 1.0) > tolerance:
        return None
    if abs(signed_distance_to_plane(basis, centre)) > tolerance:
        return None
    centre_x, centre_y = world_point_to_basis(basis, centre)
    direction = _normalized(x_direction)
    angle = math.atan2(_dot(direction, basis.y_axis), _dot(direction, basis.x_axis))
    return (centre_x, centre_y, major_radius, minor_radius, angle)


def resolve_ccw_arc_endpoints(
    center_xy: tuple[float, float],
    start_xy: tuple[float, float],
    mid_xy: tuple[float, float],
    end_xy: tuple[float, float],
) -> tuple[tuple[float, float], tuple[float, float]]:
    """On-device feedback ("when I offset a curved edge it creates a
    straight line"): `Sketch.add_arc` always sweeps counter-clockwise from
    its own start Point to its end Point (see e.g. `app.sketch.
    intersections`' own module doc comment) - but a real OCCT edge's own
    direction, once projected into a Sketch's local 2D basis, sweeps
    whichever way it actually sweeps, with no guarantee it lines up with
    that convention (a mirrored Sketch, or simply which of the edge's two
    topological endpoints OCCT happened to call "first", can go either
    way). `mid_xy` - a genuine third point sampled from partway along the
    real curve, not derived from `start_xy`/`end_xy` alone - is what makes
    this decidable at all: swaps `(start_xy, end_xy)` to `(end_xy,
    start_xy)` whenever `mid_xy` falls on the *clockwise* arc from
    `start_xy` to `end_xy` instead of the counter-clockwise one, so the
    returned pair always sweeps CCW through the real edge's own actual
    path - the same "which one is really first" correction
    `is_mirrored_basis`'s own doc comment describes for a different
    (Slot/Trim+Extend Arc-loop) code path, solved here by directly
    checking the real sampled direction instead of reasoning about
    handedness in the abstract.
    """
    start_angle = math.atan2(start_xy[1] - center_xy[1], start_xy[0] - center_xy[0])
    mid_angle = math.atan2(mid_xy[1] - center_xy[1], mid_xy[0] - center_xy[0])
    end_angle = math.atan2(end_xy[1] - center_xy[1], end_xy[0] - center_xy[0])
    if angle_in_ccw_sweep(mid_angle, start_angle, end_angle):
        return start_xy, end_xy
    return end_xy, start_xy


def _basis_vector(basis: ResolvedPlane, dx: float, dy: float) -> Vector3:
    """The world-space *direction* (not position - no `origin` offset) for a
    local-space delta `(dx, dy)` in `basis` - correct because `basis_point`
    is linear in (x, y) (an origin-preserving affine map once the origin
    offset is set aside), so mapping a delta gives exactly the same result
    as mapping the two endpoints and subtracting."""
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    return (dx * xx + dy * yx, dx * xy + dy * yy, dx * xz + dy * yz)


def _sub(a: Vector3, b: Vector3) -> Vector3:
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _collinear_points() -> HTTPException:
    """C4: structured 422, same envelope every other Create Plane validation
    error uses, for a `THREE_POINTS` CreatePlaneFeature whose three points
    are collinear (or coincident) - there is no single well-defined plane
    through a straight line (or a single point) alone."""
    return HTTPException(status_code=422, detail={"type": "collinear_points"})


def resolve_three_points(p0: Vector3, p1: Vector3, p2: Vector3) -> ResolvedPlane:
    """C4: resolves a THREE_POINTS CreatePlaneFeature from three already-
    resolved world-space positions (see `app.document.create_plane.
    resolve_three_points_from_bodies`, which resolves each `PointRef` - a
    Body vertex or a Sketch Point - into the `Vector3` this function actually
    consumes, keeping this function itself OCCT-free).

    `origin` is `p0` (it necessarily lies in the plane by construction);
    `x_axis` is the normalized `p0 -> p1` direction (a natural, deterministic
    in-plane reference - the plane doesn't "spin" between requests as long as
    which point is `p0`/`p1`/`p2` stays stable, which it does: `PointRef`
    order is preserved end to end from the client's selection through to
    here); `normal` is the normalized cross product of `p0 -> p1` and
    `p0 -> p2`; `y_axis = normal x x_axis` completes a right-handed
    orthonormal basis. Fails closed with `collinear_points` (see
    `_collinear_points`) when the three points don't actually span a plane -
    an exact zero-length-cross-product check, not a tolerance-based "nearly
    collinear" one, consistent with this project's no-implicit-inference
    principle."""
    v1 = _sub(p1, p0)
    v2 = _sub(p2, p0)
    raw_normal = _cross(v1, v2)
    raw_normal_length = math.sqrt(sum(c * c for c in raw_normal))
    if raw_normal_length == 0.0:
        raise _collinear_points()

    normal = tuple(c / raw_normal_length for c in raw_normal)
    v1_length = math.sqrt(sum(c * c for c in v1))
    x_axis = tuple(c / v1_length for c in v1)
    y_axis = _cross(normal, x_axis)
    return ResolvedPlane(origin=p0, normal=normal, x_axis=x_axis, y_axis=y_axis)


# A pure, OCCT-free restatement of `_PLANE_BASIS`'s own `origin + x*x_axis +
# y*y_axis` embedding, kept as a literal per-plane table rather than calling
# `basis_point(sketch_basis_for_plane(plane), x, y)` for exactly the reason
# the module docstring gives: OCCT-free callers here can't afford to import
# anything that would pull OCCT in at load time. `app.document.extrude` no
# longer keeps its own separate copy of this (it calls `basis_point_to_world`,
# which goes through `sketch_basis_for_plane`/`basis_point` above directly) -
# this one and the client's own `sketchPointToWorld`
# (client/lib/viewport3d/sketch_geometry_3d.dart) are the two that must stay
# in sync with `_PLANE_BASIS` by hand. XZ is `(-x, 0.0, y)`, not `(x, 0.0,
# y)` - see `_PLANE_BASIS`'s own doc comment on why.
def _sketch_point_to_world(plane: Plane, x: float, y: float) -> Vector3:
    return {
        Plane.XY: (x, y, 0.0),
        Plane.XZ: (-x, 0.0, y),
        Plane.YZ: (0.0, x, y),
    }[plane]


def _point_not_on_line(line_ref: SketchEntityRef, point_ref: SketchEntityRef) -> HTTPException:
    """C2: the structured `point_not_on_line` validation error - a plain
    HTTPException with a structured `detail` dict, same 422 envelope B1/C1
    already established for `missing_reference`. Raised when `point_ref`'s
    `entity_id` is not literally the resolved Line's own `start_point_id`
    or `end_point_id` - an id comparison, not a distance/tolerance check,
    consistent with this project's no-auto-merge/no-implicit-coincidence
    principle (see this prompt's own scope doc)."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "point_not_on_line",
            "sketch_id": line_ref.sketch_id,
            "line_id": line_ref.entity_id,
            "point_id": point_ref.entity_id,
        },
    )


def resolve_normal_to_line_at_point(
    line_ref: SketchEntityRef, point_ref: SketchEntityRef, basis: ResolvedPlane
) -> ResolvedPlane:
    """C2/C3: resolves a NORMAL_TO_LINE_AT_POINT CreatePlaneFeature - a plane
    normal to `line_ref`'s direction, passing through `point_ref`'s
    position. Fully determined by the two references alone, no numeric
    input (per this prompt's own scope). Resolves both refs via C1's
    `resolve_sketch_entity` (fails closed with `missing_reference` for an
    unknown sketch/entity id, same as every other consumer of that
    resolver), then validates `point_ref` is literally one of the resolved
    Line's own endpoints - fails closed with `point_not_on_line` otherwise
    (see `_point_not_on_line`).

    C3: `basis` is the referenced Line's own Sketch's resolved anchor plane
    (see `app.document.create_plane.resolve_sketch_basis`) - a fixed plane's
    `sketch_basis_for_plane(sketch.plane)`, or (new in C3) a custom plane's
    own already-resolved `ResolvedPlane` when the Sketch is anchored to one
    via `SketchFeature.plane_feature_id`. Threaded in explicitly rather than
    derived from `sketch.plane` internally (C2's original approach) so this
    function has no OCCT dependency of its own even now that a Sketch can
    live on an OCCT-derived custom plane - resolving *that* basis is the
    caller's job, this function only ever consumes the result.

    The line's direction vector maps into world space via `_basis_vector`
    applied to the (dx, dy) delta directly, not just to positions - see that
    helper's own docstring for why a delta and a position/position
    subtraction agree."""
    line = resolve_sketch_entity(line_ref)
    assert isinstance(line, Line)  # entity_type already validated LINE by resolve_sketch_entity
    point = resolve_sketch_entity(point_ref)
    assert isinstance(point, Point)  # entity_type already validated POINT by resolve_sketch_entity

    if point_ref.entity_id not in (line.start_point_id, line.end_point_id):
        raise _point_not_on_line(line_ref, point_ref)

    sketch = get_sketch_or_404(line_ref.sketch_id)
    start = sketch.points[line.start_point_id]
    end = sketch.points[line.end_point_id]

    dx, dy = end.x - start.x, end.y - start.y
    return plane_square_to(basis_point(basis, point.x, point.y), _basis_vector(basis, dx, dy))


def plane_square_to(origin: Vector3, direction: Vector3) -> ResolvedPlane:
    """The plane through `origin` square to `direction` (of any length above nothing). It has no in-plane direction of its own to inherit."""
    length = math.sqrt(sum(c * c for c in direction))
    normal = tuple(c / length for c in direction)
    x_axis, y_axis = arbitrary_perpendicular_basis(normal)
    return ResolvedPlane(origin=origin, normal=normal, x_axis=x_axis, y_axis=y_axis)


def _point_not_on_curve(line_ref: SketchEntityRef, point_ref: SketchEntityRef) -> HTTPException:
    """[_point_not_on_line]'s Arc-shaped sibling, for `NORMAL_TO_CURVE_AT_
    POINT`. Same 422 envelope as `point_not_on_line`, but (on-device
    feedback: "it should also support a point on the curve that is not the
    end point") a genuine distance/tolerance check against the Arc's own
    circle and sweep (see `resolve_normal_to_arc_at_point`'s own doc
    comment for why an id comparison, workable for a Line's fixed
    endpoints, can't work here) rather than an id comparison. Named
    `point_not_on_curve` (not `..._on_arc`) since `PlaneType`'s own doc
    comment already frames this as the general "point and curve"
    combination the on-device feedback asked for, even though only Arc is
    wired up so far."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "point_not_on_curve",
            "sketch_id": line_ref.sketch_id,
            "curve_id": line_ref.entity_id,
            "point_id": point_ref.entity_id,
        },
    )


# On-device feedback ("it should also support a point on the curve that is
# not the end point"): how close (as a fraction of the Arc's own radius) a
# Point's distance from centre must be to the radius itself to count as "on
# the curve" - scale-invariant (a fixed absolute tolerance would be too
# loose for a tiny Arc, too tight for a huge one), the same reasoning
# solver.py's own residual tolerances already use. Floored at 1e-6 (world
# units) for a degenerate near-zero-radius Arc.
_ON_CURVE_TOLERANCE = 1e-3


def resolve_normal_to_arc_at_point(
    line_ref: SketchEntityRef, point_ref: SketchEntityRef, basis: ResolvedPlane
) -> ResolvedPlane:
    """On-device feedback ("allow 'point and curve' as a valid combination
    to create a plane, on point and normal to arc" / follow-up: "it should
    also support a point on the curve that is not the end point"):
    [resolve_normal_to_line_at_point]'s Arc-shaped sibling - a plane normal
    to a Sketch Arc's *tangent* direction at a Point on its own curve,
    through that same Point (a Line's direction is constant along its whole
    length, so normal-to-line needs no "at which point" question beyond
    which endpoint to center the plane on; an Arc's direction varies
    continuously, so which point on it is picked genuinely changes the
    resulting normal, not just the origin). `line_ref` names the Arc
    despite the field's name - see `PlaneType.NORMAL_TO_CURVE_AT_POINT`'s
    own doc comment for why this reuses the same field pair `NORMAL_TO_
    LINE_AT_POINT` does rather than adding a parallel one.

    Fails closed with `point_not_on_curve` (see `_point_not_on_curve`)
    unless `point_ref` lies on the Arc's own circle (its distance from
    centre matches the Arc's radius, within `_ON_CURVE_TOLERANCE`) *and*
    within its CCW sweep from start to end (`angle_in_ccw_sweep`, the same
    "which of the two possible arcs is 'the' arc" convention every other
    Arc-sweep check in this codebase already uses) - unlike `resolve_
    normal_to_line_at_point`'s exact id comparison against a Line's fixed
    two endpoints, a Point "on" an Arc's continuously-varying curve has no
    finite set of ids to compare against, so this is necessarily a
    distance/tolerance check instead (the centre itself, or any Point off
    the curve/outside the sweep, still fails closed).

    The tangent at a Point `P` on a circle of centre `C`, swept
    counter-clockwise (`Sketch.add_arc`'s own fixed convention - see the
    `Arc` class's own doc comment), is the radius vector `P - C` rotated 90
    degrees counter-clockwise: `d/dtheta (cos theta, sin theta) = (-sin
    theta, cos theta)`, i.e. `(-(Py - Cy), Px - Cx)` before normalizing -
    already the general formula for any `P` at radius `r` from `C`, not
    just the two endpoints, so no change was needed here once the
    validation above was relaxed to allow any of them through. Maps into
    world space via `_basis_vector` the same way `resolve_normal_to_line_
    at_point`'s own direction vector does."""
    arc = resolve_sketch_entity(line_ref)
    assert isinstance(arc, Arc)  # entity_type already validated ARC by resolve_sketch_entity
    point = resolve_sketch_entity(point_ref)
    assert isinstance(point, Point)  # entity_type already validated POINT by resolve_sketch_entity

    sketch = get_sketch_or_404(line_ref.sketch_id)
    center = sketch.points[arc.center_point_id]
    start = sketch.points[arc.start_point_id]
    end = sketch.points[arc.end_point_id]
    radius = math.hypot(start.x - center.x, start.y - center.y)
    point_dist = math.hypot(point.x - center.x, point.y - center.y)
    tolerance = max(radius * _ON_CURVE_TOLERANCE, 1e-6)
    if abs(point_dist - radius) > tolerance:
        raise _point_not_on_curve(line_ref, point_ref)

    point_angle = math.atan2(point.y - center.y, point.x - center.x)
    start_angle = math.atan2(start.y - center.y, start.x - center.x)
    end_angle = math.atan2(end.y - center.y, end.x - center.x)
    if not angle_in_ccw_sweep(point_angle, start_angle, end_angle):
        raise _point_not_on_curve(line_ref, point_ref)

    dx, dy = -(point.y - center.y), point.x - center.x
    direction = _basis_vector(basis, dx, dy)
    length = math.sqrt(sum(c * c for c in direction))
    normal = tuple(c / length for c in direction)

    origin = basis_point(basis, point.x, point.y)
    x_axis, y_axis = arbitrary_perpendicular_basis(normal)
    return ResolvedPlane(origin=origin, normal=normal, x_axis=x_axis, y_axis=y_axis)
