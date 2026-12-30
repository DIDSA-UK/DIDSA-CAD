"""OCCT geometry for CreatePlaneFeature's OFFSET_FACE/MIDPLANE cases (C2/C3)
- the only plane-construction methods that need a real OCCT environment,
since checking a face is planar (BRepAdaptor_Surface(face).GetType() ==
GeomAbs_Plane) has no pure-Python equivalent. See app.document.plane_geometry
for the NORMAL_TO_LINE_AT_POINT case, which needs no OCCT of its own (though,
since C3, resolving *this* module's `resolve_sketch_basis` for a Sketch
anchored to a custom plane does) - kept in a separate module for exactly that
reason, mirroring the existing app.document.extrude / app.sketch.store split
by OCCT dependency.

C5: `OFFSET_FACE`/`MIDPLANE`/`PARALLEL_TO_FACE_THROUGH_VERTEX` no longer
require a Body face specifically - `resolve_plane_ref` dispatches a
`PlaneRef` to whichever of a Body face (still OCCT, via `_resolve_planar_
face`), a fixed reference plane, or an existing Plane it actually names, so
this module's own resolvers work against a single, uniform `ResolvedPlane`
regardless of which kind of reference they were given.

C3 also splits every resolver here into a `_from_bodies` core (accepts an
already-computed `bodies` dict, never recomputes) plus a "fresh" wrapper
(computes `bodies` once via `compute_part_bodies`) - needed because `app.
document.extrude._solid_for_extrude_feature` now calls into this module
(via `resolve_sketch_basis`, function-local import to break the circular
import this module's own module-level `from app.document.extrude import
resolve_subshape` would otherwise create) *from inside* `compute_part_
bodies`'s own topological-order loop, using its in-progress `bodies`
accumulator - calling back into a fresh top-level `compute_part_bodies`
there would recurse forever.

C3 also splits every resolver here into a `_from_bodies` core (accepts an
already-computed `bodies` dict, never recomputes) plus a "fresh" wrapper
(computes `bodies` once via `compute_part_bodies`) - needed because `app.
document.extrude._solid_for_extrude_feature` now calls into this module
(via `resolve_sketch_basis`, function-local import to break the circular
import this module's own module-level `from app.document.extrude import
resolve_subshape` would otherwise create) *from inside* `compute_part_
bodies`'s own topological-order loop, using its in-progress `bodies`
accumulator - calling back into a fresh top-level `compute_part_bodies`
there would recurse forever.
"""

import copy
import math
from dataclasses import replace
from typing import TYPE_CHECKING

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Line, GeomAbs_Plane
from OCC.Core.gp import gp_Pnt
from OCC.Core.TopAbs import TopAbs_REVERSED
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import TopoDS_Shape, topods

from app.document.face_normal import plane_axis_points_inward
from app.document.extrude import compute_part_bodies, resolve_subshape_from_bodies
from app.document.graph import sketch_feature_id_for_sketch
from app.document.models import (
    Sketch3DEntityRef,
    CreatePlaneFeature,
    Part,
    PlaneRef,
    PlaneType,
    PointRef,
    ResolvedPlane,
    SketchFeature,
    SketchOrigin,
    SubShapeRef,
    SubShapeType,
)
from app.document.plane_geometry import (
    apply_orientation,
    arbitrary_perpendicular_basis,
    basis_point,
    oriented_basis_for_plane,
    resolve_normal_to_arc_at_point,
    plane_square_to,
    resolve_normal_to_line_at_point,
    resolve_three_points,
    sketch_basis_for_plane,
    world_point_to_basis,
)
from app.document.reference_signature import BodyVertexMeasurer, measurer_for
from app.document.square_to_line import resolve_square_to_line
from app.sketch.constraints import DistanceConstraint
from app.sketch.models import Arc, Circle, ExternalVertexReference, Line, Point, Sketch
from app.sketch.reference_signature import (
    SEARCH_TOLERANCE_REL,
    LineageOrigin,
    ReferenceDecision,
    ReferenceStatus,
    NORMAL_TOLERANCE_DEGREES,
    ShapeSignature,
    decide_reference,
    fingerprint_matches,
    shape_distance,
)
from app.sketch.store import get_sketch_or_404, resolve_sketch_entity
from app.sketch3d.models import SAME_PLACE

if TYPE_CHECKING:
    from app.document.reference_history import ReferenceHistory


def _non_planar_reference(ref: SubShapeRef) -> HTTPException:
    """C2: structured 422, same envelope B1/C1 already established for
    `missing_reference`, for an OFFSET_FACE/MIDPLANE `face_refs` entry that
    resolves to a real face but not a planar one - rejecting rather than
    silently taking a tangent plane at some arbitrary point on a curved
    surface."""
    return HTTPException(
        status_code=422,
        detail={"type": "non_planar_reference", "body_id": ref.body_id, "index": ref.index},
    )


def _describe_plane_ref(ref: PlaneRef) -> dict:
    """C5: a small JSON-safe description of whichever of `ref`'s three
    kinds is set, for embedding in a structured error - a single
    (body_id, index) pair can no longer describe every `face_refs` entry,
    now that one can be a fixed reference plane or an existing Plane
    instead of a Body face."""
    if ref.face_ref is not None:
        return {"kind": "face", "body_id": ref.face_ref.body_id, "index": ref.face_ref.index}
    if ref.fixed_plane is not None:
        return {"kind": "fixed_plane", "plane": ref.fixed_plane.value}
    assert ref.plane_feature_id is not None
    return {"kind": "create_plane", "feature_id": ref.plane_feature_id}


def _faces_not_parallel(ref_a: PlaneRef, ref_b: PlaneRef) -> HTTPException:
    """C3/C5: structured 422 for a MIDPLANE whose two `face_refs` do not
    resolve to parallel planes - a midplane is only meaningful between two
    references that face each other (or away from each other) along a
    shared normal direction; anything else has no single well-defined
    equidistant plane. C5: `ref_a`/`ref_b` describe whichever of a face, a
    fixed plane, or an existing Plane each entry actually was (see
    `_describe_plane_ref`) - the error detail shape changed from C3's
    Body-face-only `body_id_a`/`index_a`/`body_id_b`/`index_b` fields to
    accommodate that; nothing in this project's client inspects those
    fields individually (only `type`), so this is not a breaking change in
    practice."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "faces_not_parallel",
            "ref_a": _describe_plane_ref(ref_a),
            "ref_b": _describe_plane_ref(ref_b),
        },
    )


def _non_linear_edge(ref: SubShapeRef) -> HTTPException:
    """C4: structured 422, same envelope as `_non_planar_reference`, for a
    `NORMAL_TO_EDGE_THROUGH_VERTEX` `edge_ref` that resolves to a real edge
    but not a straight one - a curved edge has no single well-defined
    direction to be normal to."""
    return HTTPException(
        status_code=422,
        detail={"type": "non_linear_edge", "body_id": ref.body_id, "index": ref.index},
    )


def _resolve_vertex_position(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> gp_Pnt:
    """C4: `ref`'s world-space position - shared by every plane-construction
    method that references a Body vertex (`NORMAL_TO_EDGE_THROUGH_VERTEX`,
    `PARALLEL_TO_FACE_THROUGH_VERTEX`, `THREE_POINTS`'s own `PointRef.
    vertex_ref`). Fails closed with `missing_reference` via `resolve_
    subshape_from_bodies`, same as every other `SubShapeRef` resolution."""
    shape = resolve_subshape_from_bodies(bodies, ref)
    vertex = topods.Vertex(shape)
    return BRep_Tool.Pnt(vertex)


def _resolve_planar_face(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> ResolvedPlane:
    """The full natural frame (origin, normal, x_axis, y_axis) OCCT's own
    `gp_Ax3` already derives for a planar face's underlying surface -
    corrected for `TopAbs_REVERSED` (a face's `Orientation()` can flip its
    effective normal without changing the underlying surface, same quirk
    `app.document.extrude._wire_normal` already handles). When `normal` is
    flipped, `y_axis` is flipped too (not `x_axis`) to keep `normal ==
    x_axis cross y_axis` - a genuinely arbitrary, brand-new plane derived
    fresh from real OCCT geometry has no pre-existing in-plane convention to
    preserve (unlike the fixed XY/XZ/YZ planes - see `app.document.plane_
    geometry`'s own docstring for why *those* use an explicit lookup table
    instead of trusting a formula), so trusting `gp_Ax3`'s own XDirection/
    YDirection here, with this one sign correction, is both correct and the
    simplest option.

    C5: returns a `ResolvedPlane` (plain float tuples) rather than the four
    raw OCCT `gp_Pnt`/`gp_Dir` values it used to - every caller now also
    needs to combine this with `resolve_plane_ref`'s other two, OCCT-free
    branches (a fixed reference plane, an existing Plane), so converting at
    this one boundary lets every caller work against the same plain-tuple
    `ResolvedPlane` shape regardless of which kind of reference it got."""
    shape = resolve_subshape_from_bodies(bodies, ref)
    face = topods.Face(shape)
    surface = BRepAdaptor_Surface(face, True)
    if surface.GetType() != GeomAbs_Plane:
        raise _non_planar_reference(ref)

    plane = surface.Plane()
    position = plane.Position()
    location = position.Location()
    normal = position.Direction()
    x_axis = position.XDirection()
    y_axis = position.YDirection()
    if plane_axis_points_inward(face):
        normal = normal.Reversed()
        y_axis = y_axis.Reversed()
    return ResolvedPlane(
        origin=(location.X(), location.Y(), location.Z()),
        normal=(normal.X(), normal.Y(), normal.Z()),
        x_axis=(x_axis.X(), x_axis.Y(), x_axis.Z()),
        y_axis=(y_axis.X(), y_axis.Y(), y_axis.Z()),
    )


def resolve_plane_ref(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    ref: PlaneRef,
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C5: `ref`'s own resolved plane, regardless of which of its three
    kinds is set - a Body face (OCCT, `_resolve_planar_face`), a fixed
    reference plane (pure Python, `sketch_basis_for_plane`), or an existing
    Plane (recursive `resolve_create_plane_from_bodies`, against the same
    `bodies` accumulator - never a fresh `compute_part_bodies` call, same
    "would recurse forever from inside `compute_part_bodies`'s own loop"
    reasoning this module's own docstring already gives for
    `basis_for_sketch`). A cycle (a Plane transitively referencing itself)
    is structurally impossible: a `plane_feature_id` can only ever name a
    Feature created *before* this one, and Feature creation is strictly
    append-only, so the reference graph is a DAG by construction. The
    router guarantees exactly one of the three fields is set before this is
    ever called.

    Public (no leading underscore) since Pattern/Mirror scoping's Phase 1
    (`app.document.mirror.resolve_mirror_from_bodies`) is a second real
    consumer outside this module - same "promote to public once a second
    module needs it" convention `sketch_feature_id_for_sketch` (app.
    document.graph) already follows."""
    if ref.face_ref is not None:
        return _resolve_planar_face(bodies, ref.face_ref)
    if ref.fixed_plane is not None:
        return sketch_basis_for_plane(ref.fixed_plane)
    # A stored Feature's ref was checked when it was created; a mate's or an AI plan's arrives here unchecked.
    plane_feature = part.get_feature(ref.plane_feature_id) if ref.plane_feature_id is not None else None
    if not isinstance(plane_feature, CreatePlaneFeature):
        raise HTTPException(status_code=422, detail={"type": "missing_plane", "plane_feature_id": ref.plane_feature_id})
    return resolve_create_plane_from_bodies(part, plane_feature, bodies, excluded_feature_ids)


def resolve_offset_face_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    plane_ref: PlaneRef,
    offset: float,
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C2/C3/C5: the `_from_bodies` core of `resolve_offset_face` - a plane
    parallel to the referenced plane-like reference, translated `offset`
    along its own normal (positive = along the normal direction, matching
    `ExtrudeFeature`'s own signed-distance convention). C5: `plane_ref` can
    be a Body face, a fixed reference plane, or an existing Plane (see
    `resolve_plane_ref`) - `part`/`excluded_feature_ids` are only actually
    used by the existing-Plane case, a Body face or fixed plane ignores
    both, but every caller threads them through uniformly rather than
    branching on `plane_ref`'s own kind itself."""
    resolved = resolve_plane_ref(part, bodies, plane_ref, excluded_feature_ids)
    nx, ny, nz = resolved.normal
    ox, oy, oz = resolved.origin
    origin = (ox + nx * offset, oy + ny * offset, oz + nz * offset)
    return ResolvedPlane(origin=origin, normal=resolved.normal, x_axis=resolved.x_axis, y_axis=resolved.y_axis)


def resolve_offset_face(
    part: Part,
    plane_ref: PlaneRef,
    offset: float,
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C2/C5: resolves an OFFSET_FACE CreatePlaneFeature - fresh wrapper
    around `resolve_offset_face_from_bodies` that computes `bodies` itself
    via `compute_part_bodies`, for callers (the router) that don't already
    have one on hand. Fails closed with `missing_reference` (via `resolve_
    subshape_from_bodies`) or `non_planar_reference` (see `_resolve_planar_
    face`) for the Body-face case."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_offset_face_from_bodies(part, bodies, plane_ref, offset, excluded_feature_ids)


def resolve_midplane_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    plane_ref_a: PlaneRef,
    plane_ref_b: PlaneRef,
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C3/C5: the `_from_bodies` core of `resolve_midplane` - a plane
    equidistant between two parallel plane-like references (any mix of
    Body faces, fixed reference planes, and existing Planes - see
    `resolve_plane_ref`), oriented along the first reference's own
    (corrected) normal. Fails closed with `faces_not_parallel` (see
    `_faces_not_parallel`) unless the two references' normals are parallel
    or anti-parallel (`abs(dot) ~= 1`) - anything else has no single
    well-defined midplane.

    The origin is the plain component-wise average of the two references'
    own origins. This is always a point exactly on the true midplane
    regardless of where within its own plane each reference's origin
    happens to sit: if `dot(origin_a, n)` and `dot(origin_b, n)` are planes
    A/B's own signed offsets along the shared normal `n`, their average
    trivially satisfies the midpoint offset by linearity, with no
    assumption needed about the two origins lining up on the other two
    axes. That assumption-free property matters in practice - a real bug
    shipped here originally by instead projecting from `resolved_a.origin`
    along the normal by half the separation, which silently produces a
    *different*, still-technically-on-plane point whenever the two
    origins aren't already aligned off-axis. OCCT's own raw `Geom_Plane`
    location has no guarantee of that alignment: confirmed via CI that a
    box's four side faces each report their location at a *corner*, while
    its top/bottom faces report a true face-center, so a pair of side
    faces broke the old formula while a pair of top/bottom faces
    coincidentally didn't. C5: plain-tuple math now that `_resolve_plane_
    ref` always returns a `ResolvedPlane`, not raw OCCT `gp_Pnt`/`gp_Dir`
    values - no OCCT construction needed in this function at all anymore
    (resolving the references themselves may still need it, for the
    Body-face case)."""
    resolved_a = resolve_plane_ref(part, bodies, plane_ref_a, excluded_feature_ids)
    resolved_b = resolve_plane_ref(part, bodies, plane_ref_b, excluded_feature_ids)
    return midplane_of_resolved(resolved_a, resolved_b, plane_ref_a, plane_ref_b)


def midplane_of_resolved(
    resolved_a: ResolvedPlane, resolved_b: ResolvedPlane, plane_ref_a: PlaneRef, plane_ref_b: PlaneRef
) -> ResolvedPlane:
    """The pure maths of `resolve_midplane_from_bodies`, on two already-resolved planes in one common frame (a Width mate
    resolves its two faces in different Parts and brings them into one frame first)."""
    dot = sum(a * b for a, b in zip(resolved_a.normal, resolved_b.normal))
    if abs(abs(dot) - 1.0) > 1e-6:
        raise _faces_not_parallel(plane_ref_a, plane_ref_b)

    origin = tuple((a + b) / 2.0 for a, b in zip(resolved_a.origin, resolved_b.origin))
    return ResolvedPlane(
        origin=origin, normal=resolved_a.normal, x_axis=resolved_a.x_axis, y_axis=resolved_a.y_axis
    )


def resolve_midplane(
    part: Part,
    plane_ref_a: PlaneRef,
    plane_ref_b: PlaneRef,
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C3/C5: resolves a MIDPLANE CreatePlaneFeature - fresh wrapper around
    `resolve_midplane_from_bodies`, mirroring `resolve_offset_face`'s own
    fresh-vs-`_from_bodies` split."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_midplane_from_bodies(part, bodies, plane_ref_a, plane_ref_b, excluded_feature_ids)


def resolve_normal_to_edge_through_vertex_from_bodies(
    bodies: dict[str, TopoDS_Shape], edge_ref: SubShapeRef, vertex_ref: SubShapeRef
) -> ResolvedPlane:
    """C4: the `_from_bodies` core of `resolve_normal_to_edge_through_vertex`
    - a plane normal to `edge_ref`'s direction, through `vertex_ref`'s
    position. Fails closed with `non_linear_edge` (see `_non_linear_edge`)
    unless the edge's own underlying curve is a straight line
    (`BRepAdaptor_Curve.GetType() == GeomAbs_Line`) - a curved edge has no
    single direction to be normal to. Has no natural in-plane reference of
    its own (unlike `OFFSET_FACE`/`MIDPLANE`, which inherit one from their
    referenced face's own OCCT frame), so its basis comes from
    `arbitrary_perpendicular_basis`, same as `NORMAL_TO_LINE_AT_POINT`."""
    shape = resolve_subshape_from_bodies(bodies, edge_ref)
    edge = topods.Edge(shape)
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() != GeomAbs_Line:
        raise _non_linear_edge(edge_ref)

    direction = curve.Line().Direction()
    normal = (direction.X(), direction.Y(), direction.Z())
    vertex_point = _resolve_vertex_position(bodies, vertex_ref)
    origin = (vertex_point.X(), vertex_point.Y(), vertex_point.Z())
    x_axis, y_axis = arbitrary_perpendicular_basis(normal)
    return ResolvedPlane(origin=origin, normal=normal, x_axis=x_axis, y_axis=y_axis)


def resolve_normal_to_edge_through_vertex(
    part: Part,
    edge_ref: SubShapeRef,
    vertex_ref: SubShapeRef,
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C4: resolves a NORMAL_TO_EDGE_THROUGH_VERTEX CreatePlaneFeature -
    fresh wrapper around `resolve_normal_to_edge_through_vertex_from_bodies`,
    mirroring `resolve_offset_face`'s own fresh-vs-`_from_bodies` split."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_normal_to_edge_through_vertex_from_bodies(bodies, edge_ref, vertex_ref)


def resolve_parallel_face_through_vertex_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    plane_ref: PlaneRef,
    vertex_ref: SubShapeRef,
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C4/C5: the `_from_bodies` core of `resolve_parallel_face_through_vertex`
    - a plane parallel to `plane_ref`'s own plane (a Body face, a fixed
    reference plane, or an existing Plane - see `resolve_plane_ref`),
    passing through `vertex_ref`'s position instead of `OFFSET_FACE`'s
    numeric offset. `vertex_ref`'s own position becomes `origin` directly
    (rather than, say, the reference's own origin projected along its
    normal) - the vertex necessarily lies on the resulting plane by
    construction, so using its own position as the plane's origin is both
    correct and the simplest option, and renders the plane's quad naturally
    centered on the point the user actually picked."""
    resolved = resolve_plane_ref(part, bodies, plane_ref, excluded_feature_ids)
    vertex_point = _resolve_vertex_position(bodies, vertex_ref)
    origin = (vertex_point.X(), vertex_point.Y(), vertex_point.Z())
    return ResolvedPlane(origin=origin, normal=resolved.normal, x_axis=resolved.x_axis, y_axis=resolved.y_axis)


def resolve_parallel_face_through_vertex(
    part: Part,
    plane_ref: PlaneRef,
    vertex_ref: SubShapeRef,
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C4/C5: resolves a PARALLEL_TO_FACE_THROUGH_VERTEX CreatePlaneFeature -
    fresh wrapper around `resolve_parallel_face_through_vertex_from_bodies`,
    mirroring `resolve_offset_face`'s own fresh-vs-`_from_bodies` split."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_parallel_face_through_vertex_from_bodies(
        part, bodies, plane_ref, vertex_ref, excluded_feature_ids
    )


def basis_for_sketch(
    part: Part,
    sketch: Sketch,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C3: `sketch`'s own resolved anchor plane - a fixed plane's `sketch_
    basis_for_plane(sketch.plane)`, or (new in C3) the `ResolvedPlane` of
    the `CreatePlaneFeature` its owning `SketchFeature.plane_feature_id`
    names, resolved recursively against the *same* `bodies` accumulator
    (never a fresh `compute_part_bodies` call - see this module's own
    docstring for why that would recurse forever from inside `app.document.
    extrude._solid_for_extrude_feature`).

    Falls back to `sketch.plane` when no owning `SketchFeature` exists at
    all (a bare `Sketch` created directly via the standalone `/sketch` API,
    bypassing the Document/Part/Feature layer entirely, or a hand-built
    `Part` in a unit test) - such a Sketch is never anchored to a custom
    plane (there is no `SketchFeature.plane_feature_id` to read), so it must
    already carry a fixed `plane`.

    Bug fix: the custom-plane branch used to return the anchor plane's
    resolved basis unmodified, silently ignoring `sketch.flip`/`sketch.
    rotation_quarter_turns` - a custom-plane Sketch's orientation controls
    had no effect on the real Extrude solid, only on its own rendering
    (which already applied orientation correctly client-side). Both
    branches now go through `apply_orientation` the same way."""
    sketch_feature_id = sketch_feature_id_for_sketch(part, sketch.id)
    sketch_feature = part.get_feature(sketch_feature_id) if sketch_feature_id else None
    oriented = oriented_anchor_basis(part, sketch, bodies, excluded_feature_ids)
    if isinstance(sketch_feature, SketchFeature):
        return basis_with_sketch_origin(part, sketch_feature, oriented, bodies, excluded_feature_ids)
    return oriented


def anchor_basis_unoriented(
    part: Part,
    sketch: Sketch,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """`sketch`'s anchor plane exactly as its fixed plane / Plane feature gives it: not aligned, not flipped or turned, origin not moved."""
    sketch_feature_id = sketch_feature_id_for_sketch(part, sketch.id)
    sketch_feature = part.get_feature(sketch_feature_id) if sketch_feature_id else None
    if isinstance(sketch_feature, SketchFeature) and sketch_feature.plane_feature_id is not None:
        plane_feature = part.get_feature(sketch_feature.plane_feature_id)
        assert isinstance(plane_feature, CreatePlaneFeature)
        return resolve_create_plane_from_bodies(part, plane_feature, bodies, excluded_feature_ids)
    assert sketch.plane is not None, f"Sketch {sketch.id} has neither a fixed plane nor an anchor plane"
    return oriented_basis_for_plane(sketch.plane, flip=False, rotation_quarter_turns=0)


def oriented_anchor_basis(
    part: Part,
    sketch: Sketch,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """`sketch`'s anchor plane, aligned to its `x_axis_ref` (when set and it resolves: `aligned_anchor_basis`), THEN with the Sketch's own flip / rotation applied, WITHOUT
    its origin moved (`basis_for_sketch` = this + `basis_with_sketch_origin`). The frame the "auto" origin default is worked out in. Flip and rotate therefore act relative to
    the edge the Sketch is aligned to."""
    sketch_feature_id = sketch_feature_id_for_sketch(part, sketch.id)
    sketch_feature = part.get_feature(sketch_feature_id) if sketch_feature_id else None
    anchor_basis = anchor_basis_unoriented(part, sketch, bodies, excluded_feature_ids)
    if isinstance(sketch_feature, SketchFeature):
        anchor_basis = aligned_anchor_basis(part, sketch_feature, anchor_basis, bodies, excluded_feature_ids)
    return apply_orientation(anchor_basis, flip=sketch.flip, rotation_quarter_turns=sketch.rotation_quarter_turns)


# --- Sketch alignment (docs/flutter-testing-feedback-2026-11-11-plan.md item 2) -------------------------------------------------------------


def sketch_alignment_is_upstream(part: Part, sketch_feature: SketchFeature) -> bool:
    """Whether `sketch_feature.x_axis_ref` only names things that exist BEFORE the Sketch: a Sketch Line must belong to a Sketch whose SketchFeature comes earlier in
    `part.features` (never the Sketch itself); a Body edge is upstream by construction (resolved against the Bodies as of the Sketch's place in the history). True for
    no alignment at all."""
    ref = sketch_feature.x_axis_ref
    if ref is None or ref.sketch_entity_ref is None:
        return True
    other_id = sketch_feature_id_for_sketch(part, ref.sketch_entity_ref.sketch_id)
    if other_id is None or other_id == sketch_feature.id:
        return False
    ids = [f.id for f in part.features]
    return other_id in ids and sketch_feature.id in ids and ids.index(other_id) < ids.index(sketch_feature.id)


def _alignment_not_straight(detail: dict | None = None) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "alignment_edge_not_straight", **(detail or {})})


def resolve_alignment_direction(
    part: Part,
    sketch_feature: SketchFeature,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> tuple[float, float, float]:
    """The world direction (start -> end, unnormalised) of `sketch_feature.x_axis_ref`: a Sketch Line's `start` -> `end` through its own Sketch's resolved basis, or a
    LINEAR Body edge's first -> last vertex (orientation-aware). 422 `alignment_edge_not_straight` for a curve, `alignment_reference_not_upstream` for a Line of this Sketch
    or a later one, the usual `missing_reference` when it no longer resolves."""
    ref = sketch_feature.x_axis_ref
    assert ref is not None
    if (ref.sketch_entity_ref is None) == (ref.edge_ref is None) or ref.curve_feature_id is not None:
        raise HTTPException(status_code=422, detail="x_axis_ref must have exactly one of sketch_entity_ref or edge_ref")
    if ref.sketch_entity_ref is not None:
        if not sketch_alignment_is_upstream(part, sketch_feature):
            raise HTTPException(status_code=422, detail={"type": "alignment_reference_not_upstream"})
        entity = resolve_sketch_entity(ref.sketch_entity_ref)
        if not isinstance(entity, Line):
            raise _alignment_not_straight()
        other = get_sketch_or_404(ref.sketch_entity_ref.sketch_id)
        basis = basis_for_sketch(part, other, bodies, excluded_feature_ids)
        start, end = other.points[entity.start_point_id], other.points[entity.end_point_id]
        a, b = basis_point(basis, start.x, start.y), basis_point(basis, end.x, end.y)
        return (b[0] - a[0], b[1] - a[1], b[2] - a[2])
    edge = topods.Edge(resolve_subshape_from_bodies(bodies, ref.edge_ref))
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() != GeomAbs_Line:
        raise _alignment_not_straight({"body_id": ref.edge_ref.body_id, "index": ref.edge_ref.index})
    first, last = topexp.FirstVertex(edge, True), topexp.LastVertex(edge, True)
    a, b = BRep_Tool.Pnt(first), BRep_Tool.Pnt(last)
    return (b.X() - a.X(), b.Y() - a.Y(), b.Z() - a.Z())


def align_basis(basis: ResolvedPlane, direction: tuple[float, float, float]) -> ResolvedPlane:
    """`basis` with its X axis turned onto `direction` projected into the plane (`d - dot(d, n) n`, normalised) and Y = n x X, so the frame stays right-handed. The origin and
    normal do not change. 422 `alignment_edge_parallel_to_normal` when the projection is (nearly) nothing: the edge runs along the plane's normal."""
    n = basis.normal
    dot = sum(d * c for d, c in zip(direction, n))
    projected = tuple(d - dot * c for d, c in zip(direction, n))
    length = math.sqrt(sum(c * c for c in projected))
    full = math.sqrt(sum(c * c for c in direction))
    if full < 1e-12 or length < 1e-6 * full:
        raise HTTPException(status_code=422, detail={"type": "alignment_edge_parallel_to_normal"})
    x_axis = tuple(c / length for c in projected)
    y_axis = (n[1] * x_axis[2] - n[2] * x_axis[1], n[2] * x_axis[0] - n[0] * x_axis[2], n[0] * x_axis[1] - n[1] * x_axis[0])
    return replace(basis, x_axis=x_axis, y_axis=y_axis)


def aligned_anchor_basis(
    part: Part,
    sketch_feature: SketchFeature,
    basis: ResolvedPlane,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """`basis` (the anchor plane, not yet flipped or turned) aligned to the Sketch's `x_axis_ref`, or `basis` itself when there is none or it does not resolve (lost, not
    upstream, curved, degenerate): the Sketch never fails because of it, it falls back to the unaligned frame and the response reports the reference as lost."""
    if sketch_feature.x_axis_ref is None:
        return basis
    try:
        return align_basis(basis, resolve_alignment_direction(part, sketch_feature, bodies, excluded_feature_ids))
    except HTTPException:
        return basis


# --- Sketch origin (docs/view-override-edit-alone-sketch-origin-plan.md Item 3) ----------------------------------------------------------


def sketch_origin_is_upstream(part: Part, sketch_feature: SketchFeature) -> bool:
    """Whether `sketch_feature.origin` only names things that exist BEFORE the Sketch: a Sketch Point must belong to a Sketch whose SketchFeature comes earlier in
    `part.features` (never the Sketch itself). A Body vertex / circular edge is upstream by construction (`basis_for_sketch` resolves it against the Bodies as of the
    Sketch's place in the history, so a Body made later cannot resolve). True for no origin at all."""
    origin = sketch_feature.origin
    if origin is None or origin.point_ref is None:
        return True
    if origin.point_ref.sketch_3d_ref is not None:
        other_id = origin.point_ref.sketch_3d_ref.feature_id
    elif origin.point_ref.sketch_point_ref is not None:
        other_id = sketch_feature_id_for_sketch(part, origin.point_ref.sketch_point_ref.sketch_id)
    else:
        return True
    if other_id is None or other_id == sketch_feature.id:
        return False
    ids = [f.id for f in part.features]
    return other_id in ids and sketch_feature.id in ids and ids.index(other_id) < ids.index(sketch_feature.id)


def _circle_centre_of_edge(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> tuple[float, float, float]:
    """The centre of the CIRCULAR Body edge `ref` (422 `not_a_circular_edge` when it is not one; `missing_reference` when it no longer resolves)."""
    edge = topods.Edge(resolve_subshape_from_bodies(bodies, ref))
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() != GeomAbs_Circle:
        raise HTTPException(status_code=422, detail={"type": "not_a_circular_edge", "body_id": ref.body_id, "index": ref.index})
    centre = curve.Circle().Location()
    return (centre.X(), centre.Y(), centre.Z())


def resolve_sketch_origin_point(
    part: Part,
    sketch_feature: SketchFeature,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> tuple[float, float, float]:
    """The world position `sketch_feature.origin` names, before projection onto the plane. Raises `HTTPException` when it does not resolve (the caller falls back)."""
    origin = sketch_feature.origin
    assert origin is not None
    if not sketch_origin_is_upstream(part, sketch_feature):
        raise HTTPException(status_code=422, detail={"type": "origin_reference_not_upstream"})
    if origin.circle_centre_ref is not None:
        return _circle_centre_of_edge(bodies, origin.circle_centre_ref)
    assert origin.point_ref is not None
    return resolve_point_ref_position(part, bodies, origin.point_ref, excluded_feature_ids)


def project_point_onto_basis_plane(basis: ResolvedPlane, point: tuple[float, float, float]) -> tuple[float, float, float]:
    """`point - dot(point - origin, normal) * normal`: the point's foot on `basis`'s plane."""
    offset = sum((p - o) * n for p, o, n in zip(point, basis.origin, basis.normal))
    return (point[0] - offset * basis.normal[0], point[1] - offset * basis.normal[1], point[2] - offset * basis.normal[2])


def basis_with_sketch_origin(
    part: Part,
    sketch_feature: SketchFeature,
    basis: ResolvedPlane,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """`basis` (already oriented) with its origin moved to the Sketch's chosen origin, projected onto the plane; the axes and normal do not change. A reference that
    does not resolve (lost, or not upstream) leaves `basis` as it is: the anchor plane's own origin, never a failure of the Sketch."""
    if sketch_feature.origin is None:
        return basis
    try:
        point = resolve_sketch_origin_point(part, sketch_feature, bodies, excluded_feature_ids)
    except HTTPException:
        return basis
    return replace(basis, origin=project_point_onto_basis_plane(basis, point))


def resolve_sketch_basis(
    part: Part,
    sketch_feature: SketchFeature,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C3: `sketch_feature`'s own resolved anchor plane - the public entry
    point `app.document.extrude._solid_for_extrude_feature` calls (function-
    local import, see this module's docstring) to embed its Sketch's local
    2D geometry into world space regardless of whether that Sketch sits on
    a fixed plane or a custom one."""
    sketch = get_sketch_or_404(sketch_feature.sketch_id)
    return basis_for_sketch(part, sketch, bodies, excluded_feature_ids)


def resolve_external_vertex_position(
    part: Part,
    sketch: Sketch,
    ref: ExternalVertexReference,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> tuple[float, float]:
    """Sketcher-roadmap Phase 4.3 v1: `ref`'s current position projected
    into `sketch`'s own local (x, y) - the one piece of OCCT/Part-aware
    work `Sketch.add_external_vertex_reference`/`solve_sketch` can't do
    themselves (see those doc comments). Converts the sketch layer's own
    `ExternalVertexReference` into the document layer's `SubShapeRef`
    (`shape_type=VERTEX`) at this exact boundary, then reuses
    `_resolve_vertex_position` (fails closed with `missing_reference`,
    same as every other `SubShapeRef` resolution) and `basis_for_sketch`
    (the same basis every other embedding of this Sketch's geometry into
    world space already goes through) verbatim - no new resolution or
    projection logic, just composing two already-existing pieces."""
    vertex_ref = SubShapeRef(body_id=ref.body_id, shape_type=SubShapeType.VERTEX, index=ref.vertex_index)
    world_point = _resolve_vertex_position(bodies, vertex_ref)
    basis = basis_for_sketch(part, sketch, bodies, excluded_feature_ids)
    return world_point_to_basis(basis, (world_point.X(), world_point.Y(), world_point.Z()))


def make_external_vertex_reference(
    bodies: dict[str, TopoDS_Shape], body_id: str, vertex_index: int, lineage: LineageOrigin | None = None
) -> ExternalVertexReference:
    """A new `ExternalVertexReference` carrying the geometric signature of the vertex it names, measured on `bodies` now (reference-identity overhaul,
    docs/reference-identity-design.md (a)). Fails closed with the usual `missing_reference` 422 if the vertex does not exist."""
    resolve_subshape_from_bodies(bodies, SubShapeRef(body_id=body_id, shape_type=SubShapeType.VERTEX, index=vertex_index))
    signature = BodyVertexMeasurer(bodies[body_id]).signature(vertex_index)
    return ExternalVertexReference(body_id=body_id, vertex_index=vertex_index, signature=signature, lineage=lineage)


def make_circle_centre_reference(
    bodies: dict[str, TopoDS_Shape], body_id: str, edge_index: int, lineage: LineageOrigin | None = None
) -> ExternalVertexReference:
    """A new `kind="circle_centre"` reference: the centre of the CIRCULAR Body edge `edge_index` (a hole's or boss's rim), signed with the edge's own signature
    (circle, axis, adjacent faces, plus the centre and radius it is re-derived from). Fails closed with `missing_reference` if the edge does not exist and with
    `not_a_circular_edge` (422) if it is not a circle - an arc's or full circle's centre is only defined for a circular edge."""
    resolve_subshape_from_bodies(bodies, SubShapeRef(body_id=body_id, shape_type=SubShapeType.EDGE, index=edge_index))
    signature = measurer_for(bodies[body_id], "edge").signature(edge_index)
    if signature.curve_kind != "circle":
        raise HTTPException(status_code=422, detail={"type": "not_a_circular_edge", "body_id": body_id, "index": edge_index})
    return ExternalVertexReference(body_id=body_id, vertex_index=edge_index, signature=signature, lineage=lineage, kind="circle_centre")


def capture_external_reference(
    bodies: dict[str, TopoDS_Shape], ref: ExternalVertexReference, lineage: LineageOrigin | None = None
) -> ExternalVertexReference:
    """`ref` re-captured against `bodies` as it names its sub-shape now (confirm / re-attach): a fresh signature, whatever the kind. A circle centre keeps
    naming its converted Circle (`copy_circle_id`)."""
    if ref.kind == "circle_centre":
        return replace(make_circle_centre_reference(bodies, ref.body_id, ref.vertex_index, lineage), copy_circle_id=ref.copy_circle_id)
    return make_external_vertex_reference(bodies, ref.body_id, ref.vertex_index, lineage)


def _measurer_kind(ref: ExternalVertexReference) -> str:
    return "edge" if ref.kind == "circle_centre" else "vertex"


def _decide_external_reference(
    ref: ExternalVertexReference,
    bodies: dict[str, TopoDS_Shape],
    history: "ReferenceHistory | None",
) -> ReferenceDecision:
    return _decide_subshape(ref.body_id, ref.vertex_index, ref.signature, ref.lineage, _measurer_kind(ref), bodies, history)


def _decide_subshape(
    body_id: str,
    index: int,
    signature,
    lineage: LineageOrigin | None,
    kind: str,
    bodies: dict[str, TopoDS_Shape],
    history: "ReferenceHistory | None",
) -> ReferenceDecision:
    """Where Body sub-shape `index` (a "vertex" or an "edge") of `body_id` that was measured as `signature` is now: the shared decision of a vertex
    reference, a circle-centre reference and (plan part C) a projected body edge's `ExternalCurveReference`."""
    body = bodies.get(body_id)
    if body is None:
        return ReferenceDecision(ReferenceStatus.LOST, None, reason="body_missing")
    measurer = measurer_for(body, kind)
    in_range = 0 <= index < measurer.count

    if signature is None:
        # A reference made before signatures existed (an old file): trust the index once and adopt its signature.
        if in_range:
            return ReferenceDecision(ReferenceStatus.OK, index, reason="signature_adopted", method="index")
        return ReferenceDecision(ReferenceStatus.LOST, None, reason="no_match")

    # Fast path, measuring only the one sub-shape the index names: same fingerprint and still where it was (to within the search tolerance).
    if in_range:
        here = measurer.signature(index)
        tolerance = SEARCH_TOLERANCE_REL * (signature.body_diagonal or measurer.diagonal)
        if fingerprint_matches(signature, here) and shape_distance(signature, here) <= tolerance:
            return ReferenceDecision(ReferenceStatus.OK, index, method="index")

    signature_decision = decide_reference(signature, index, measurer.all())
    if history is not None and lineage is not None:
        return history.refine_lineage(
            lineage,
            body_id,
            index,
            signature,
            signature_decision,
            measurer,
            final_body_id=body_id,
            kind=kind,
        )
    return signature_decision


def _reference_world_position(ref: ExternalVertexReference, signature: ShapeSignature) -> tuple[float, float, float]:
    return signature.centre if ref.kind == "circle_centre" else signature.position


def _follow_circle_centre(
    sketch: Sketch,
    centre_point_id: str,
    old_xy: tuple[float, float],
    new_xy: tuple[float, float],
    new_radius: float,
    copy_circle_id: str | None,
    moved_point_ids: set[str],
) -> bool:
    """Moves what a re-found circle centre must move itself, and nothing else: the converted copy of the edge (`copy_circle_id`, set by
    `convert_body_edge`), and any other Circle or Arc built on the centre that is pinned whole (a FixedConstraint pins a Point where it is, so the solve
    cannot carry it). Returns whether anything moved or resized (the centre Point itself is the caller's). `moved_point_ids` collects every Point moved
    here, across all the centres of one refresh, so a Point two of them share is moved once.

    The copy takes the edge's radius only while its rim is still locked (a user who removes the copy's Fix has made its size theirs): its pinned Points are
    moved with the centre and scaled about it. A user's Fixed Circle or Arc on the centre (and what is left of a trimmed copy, which the owner decided
    stops following the edge, 2026-12-04) is moved with it and keeps its size. An entity only partly pinned (a Fixed line ending on a user circle's rim)
    is not moved: moving its pinned Point would drag the other entity's Fix with it. Every Point that is not pinned (a user Circle's rim, a user Arc's
    ends, a line ending on them) is left where it is: the re-solve after the refresh (`resolve_after_refresh`) carries it with the centre by its
    constraints. Moving those Points here (as this did before part 5 of docs/bug-report-2026-12-03-sketch-dof-plan.md) dragged geometry that shares them
    out of its own constraints, and left a user Arc's ends behind. Rescaling every Circle on the centre set every rebuild's profile back to the edge's
    radius, whatever the sketch's dimensions said (bug report 2026-12-03: "Sketch circle lost diameter")."""
    changed = math.dist(old_xy, new_xy) > 1e-12
    for entity in sketch.entities.values():
        follows_edge = False
        if isinstance(entity, Circle) and entity.center_point_id == centre_point_id:
            follows_edge = entity.id == copy_circle_id and sketch.is_point_locked(entity.radius_point_id)
            point_ids = {entity.radius_point_id, *entity.cardinal_point_ids}
        elif isinstance(entity, Arc) and entity.center_point_id == centre_point_id:
            point_ids = {entity.start_point_id, entity.end_point_id}
        else:
            continue
        own = point_ids - set(sketch.external_references)  # an external reference is moved by its own refresh
        pinned = {pid for pid in own if sketch.is_point_locked(pid)}
        if not follows_edge and pinned != own:
            continue  # partly pinned or free: left to the re-solve
        scale = 1.0
        if follows_edge:
            radius_point = sketch.points[entity.radius_point_id]
            old_radius = math.dist(old_xy, (radius_point.x, radius_point.y))
            scale = new_radius / old_radius if old_radius > 1e-12 else 1.0
            if abs(scale - 1.0) > 1e-12:
                changed = True
        for point_id in pinned - moved_point_ids:
            moved_point_ids.add(point_id)
            point = sketch.points[point_id]
            point.x = new_xy[0] + (point.x - old_xy[0]) * scale
            point.y = new_xy[1] + (point.y - old_xy[1]) * scale
    return changed


def _sync_provisional_radius_dimensions(sketch: Sketch, centre_point_ids: set[str]) -> None:
    """The provisional radius DistanceConstraint a converted Circle / Arc carries stores a length; after its centre moved it must say the geometry's own.
    Only where both ends of the radius are pinned (the geometry decides the length): a user's Circle or Arc whose rim the re-solve has yet to carry keeps
    its own length, which is what carries it."""
    for entity in sketch.entities.values():
        if isinstance(entity, Circle) and entity.center_point_id in centre_point_ids:
            far_point_id = entity.radius_point_id
        elif isinstance(entity, Arc) and entity.center_point_id in centre_point_ids:
            far_point_id = entity.start_point_id
        else:
            continue
        if not sketch.is_point_locked(far_point_id):
            continue
        constraint = sketch.constraints.get(entity.radius_constraint_id)
        if isinstance(constraint, DistanceConstraint) and getattr(constraint, "provisional", False):
            centre, far = sketch.points[entity.center_point_id], sketch.points[far_point_id]
            constraint.distance = math.dist((centre.x, centre.y), (far.x, far.y))


# A refresh that moves no Point by more than this (mm) changed nothing worth a solve: a reference re-derived from the same body lands within float noise.
_REFRESH_MOVE_TOLERANCE = 1e-9


def resolve_after_refresh(
    sketch: Sketch, before: dict[str, tuple[float, float]], centre_moves: dict[str, tuple[tuple[float, float], tuple[float, float]]]
) -> bool:
    """Part 5 of docs/bug-report-2026-12-03-sketch-dof-plan.md: after a refresh moved anything, geometry tied to the moved Points by constraints must
    follow them now, not at the next edit (the profile is built from these Points). Solves a scratch copy with every external reference pinned (as
    `solve_sketch` always does) and writes its positions back only if it converged; otherwise only the starting guess below is written back.

    `before` is every Point's position before the refresh. `centre_moves` maps a moved circle-centre reference to its (old, new) position: in the scratch
    copy, the Points of the Circles and Arcs built on it that are free are first moved with it, as the solve's starting guess, so a user's circle or arc
    is carried whole rather than stretched (the solve decides where they end up; when it does not converge, they are moved rigidly, as the refresh did
    before part 5). Returns whether the solve converged and was written back."""
    moved = any(
        pid in before and math.dist(before[pid], (point.x, point.y)) > _REFRESH_MOVE_TOLERANCE for pid, point in sketch.points.items()
    )
    if not moved:
        return False
    from app.sketch.solver import solve_sketch

    scratch = copy.deepcopy(sketch)
    guessed: set[str] = set()  # across all centres: a free Point shared by geometry on two moved centres takes one move, not both
    for centre_id, (old_xy, new_xy) in centre_moves.items():
        dx, dy = new_xy[0] - old_xy[0], new_xy[1] - old_xy[1]
        for entity in scratch.entities.values():
            if isinstance(entity, Circle) and entity.center_point_id == centre_id:
                point_ids = {entity.radius_point_id, *entity.cardinal_point_ids}
            elif isinstance(entity, Arc) and entity.center_point_id == centre_id:
                point_ids = {entity.start_point_id, entity.end_point_id}
            else:
                continue
            for point_id in point_ids - guessed:
                guessed.add(point_id)
                if scratch.is_point_locked(point_id):
                    continue
                point = scratch.points[point_id]
                point.x += dx
                point.y += dy
    guess = {pid: (p.x, p.y) for pid, p in scratch.points.items()}
    # Positions only: the freedom analysis (part 1) is for the sketcher, not for a refresh inside the features listing.
    if solve_sketch(scratch, freedom=False).converged:
        positions = {pid: (p.x, p.y) for pid, p in scratch.points.items()}
        written = True
    else:
        # The solve cannot carry them (a conflict the user kept, say): the starting guess is still better than a user's circle or arc stretched
        # between a moved centre and a rim left behind, which no later refresh would re-solve (code review of part 5).
        positions = guess
        written = False
    for point_id, point in sketch.points.items():
        if point_id in positions:
            point.x, point.y = positions[point_id]
    return written


def refresh_external_references(
    part: Part,
    sketch: Sketch,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str] = frozenset(),
    history: "ReferenceHistory | None" = None,
    basis: ResolvedPlane | None = None,
) -> list[str]:
    """Sketcher-roadmap Phase 4.3 v1, rebuilt by the reference-identity overhaul (docs/reference-identity-design.md): re-validates every one of
    `sketch`'s `external_references` against `bodies`' *current* topology and returns the ids of the Points whose reference is lost.

    A reference is no longer just "the index still resolves". Each one carries the signature of the sub-shape it was made against, and the stored index is
    only trusted while the sub-shape it now names still has that fingerprint (`app.sketch.reference_signature.decide_reference`). When it does not, it
    is re-found by signature (and, for a vertex, by OCCT history, `history`), unique match only; the new index is persisted, so downstream resolution by
    index keeps working. A reference that cannot be found unambiguously is *never rebound*: it is left at its last-known position (so the rest of the Sketch
    does not visually collapse), its Point id is returned, and the reason is on `sketch.external_reference_decisions` for the response layer.
    Each healthy outcome also refreshes the stored signature (the sub-shape legitimately moves with parametric edits); a `potentially_moved` binding keeps
    its old signature until the user confirms it.

    Two kinds of reference: `"vertex"` (the Point sits on a Body vertex) and `"circle_centre"` (the Point sits at the centre of a circular Body edge; the Circle /
    Arc built on it follows its position and radius, and the reference is lost - `not_coplanar` - if the edge no longer lies in the Sketch's plane).

    Every decision of this refresh (ok / followed / potentially_moved / lost, and why) is left on `sketch.external_reference_decisions`.

    First, on every sketch whatever it holds (docs/origin-scope.md 5.1, O2): the origin Point goes to the part origin projected onto the plane and the
    world axis Lines are made, placed or retired (`sketch_part_origin.place_part_origin`); the re-solve at the end then carries what is tied to them.
    `basis` is the sketch's frame when the caller has already worked it out (`basis_for_sketch`); otherwise it is worked out here. When it cannot be,
    the origin geometry stays where it is and every external reference is lost (`sketch_plane_unresolved`)."""
    from app.document.sketch_part_origin import place_part_origin

    lost_point_ids: list[str] = []
    decisions: dict[str, ReferenceDecision] = {}
    moved_centres: set[str] = set()
    centre_moves: dict[str, tuple[tuple[float, float], tuple[float, float]]] = {}
    moved_point_ids: set[str] = set()
    before = {pid: (p.x, p.y) for pid, p in sketch.points.items()}
    if basis is None:
        try:
            basis = basis_for_sketch(part, sketch, bodies, excluded_feature_ids)
        except HTTPException:
            basis = None
    if basis is not None:
        place_part_origin(sketch, basis)
    for point_id, ref in list(sketch.external_references.items()):
        if basis is None:
            decision = ReferenceDecision(ReferenceStatus.LOST, None, reason="sketch_plane_unresolved")
        else:
            decision = _decide_external_reference(ref, bodies, history)
        if decision.index is not None and decision.status != ReferenceStatus.LOST and ref.kind == "circle_centre":
            here = measurer_for(bodies[ref.body_id], "edge").signature(decision.index)
            axis_alignment = abs(sum(a * b for a, b in zip(here.direction, basis.normal)))
            if axis_alignment < math.cos(math.radians(NORMAL_TOLERANCE_DEGREES)):
                decision = ReferenceDecision(ReferenceStatus.LOST, None, reason="not_coplanar")
        decisions[point_id] = decision
        if decision.status == ReferenceStatus.LOST or decision.index is None:
            lost_point_ids.append(point_id)
            continue
        here = measurer_for(bodies[ref.body_id], _measurer_kind(ref)).signature(decision.index)
        refreshed = replace(ref, vertex_index=decision.index)
        if decision.status != ReferenceStatus.POTENTIALLY_MOVED:
            refreshed = replace(refreshed, signature=here)
        if decision.lineage is not None:
            refreshed = replace(refreshed, lineage=decision.lineage)
        sketch.external_references[point_id] = refreshed
        x, y = world_point_to_basis(basis, _reference_world_position(ref, here))
        point = sketch.points[point_id]
        if ref.kind == "circle_centre" and _follow_circle_centre(
            sketch, point_id, (point.x, point.y), (x, y), here.radius, ref.copy_circle_id, moved_point_ids
        ):
            moved_centres.add(point_id)
            centre_moves[point_id] = ((point.x, point.y), (x, y))
        point.x = x
        point.y = y
    if moved_centres:
        _sync_provisional_radius_dimensions(sketch, moved_centres)
    if sketch.external_curves:
        lost_point_ids.extend(_refresh_external_curves(part, sketch, basis, bodies, history, decisions))
    sketch.external_reference_decisions = decisions
    resolve_after_refresh(sketch, before, centre_moves)
    return lost_point_ids


def _refresh_external_curves(
    part: Part,
    sketch: Sketch,
    basis: ResolvedPlane | None,
    bodies: dict[str, TopoDS_Shape],
    history: "ReferenceHistory | None",
    decisions: dict[str, ReferenceDecision],
) -> list[str]:
    """Plan part C: every projected copy (`Sketch.external_curves`) is projected again from its source and moved onto it (`apply_projection`); returns the
    ids of the Points of the copies that cannot follow (each with a lost decision: `edge_missing`-style reasons from the body-edge decision,
    `source_sketch_missing`, `source_after_sketch`, `source_entity_deleted`, `shape_changed`, `sketch_plane_unresolved`). A copy the user deleted takes its
    reference with it. Runs after the vertex references, so a copy's live vertex-reference ends are already where they belong."""
    from app.document.projected_curves import apply_projection, copy_point_ids, made_kind

    lost: list[str] = []
    sources: dict[tuple, object] = {}
    source_cache: dict = {}
    for made_id, ref in list(sketch.external_curves.items()):
        if made_kind(sketch, made_id) is None:
            del sketch.external_curves[made_id]
            continue
        reason = None
        projected = None
        found = None  # a body edge's decision when it was found again (ok / followed / potentially moved)
        if basis is None:
            reason = "sketch_plane_unresolved"
        elif ref.source == "body_edge":
            reason, projected, found = _reproject_body_edge(sketch, made_id, ref, bodies, history, basis)
        else:
            key = (ref.source_sketch_feature_id, ref.source_entity_id, ref.sampled_segments)
            if key not in sources:
                sources[key] = _reproject_sketch_entity(part, sketch, ref, basis, source_cache)
            reason, projected = sources[key]
        if reason is None and (projected is None or ref.piece >= len(projected) or not apply_projection(sketch, made_id, projected[ref.piece])):
            reason = "shape_changed"
        if reason is None:
            if found is not None and found.status in (ReferenceStatus.POTENTIALLY_MOVED, ReferenceStatus.FOLLOWED):
                # Reported on the copy's own Points, as on a vertex reference's: "potentially moved" asks the user to confirm, "followed" is information.
                for pid in copy_point_ids(sketch, made_id):
                    if pid not in sketch.external_references:
                        decisions.setdefault(pid, found)
            continue
        points = copy_point_ids(sketch, made_id)
        flagged = [pid for pid in points if pid not in sketch.external_references] or points
        for pid in flagged:
            decisions.setdefault(pid, ReferenceDecision(ReferenceStatus.LOST, None, reason=reason))
            if pid not in lost:
                lost.append(pid)
    return lost


def _reproject_body_edge(sketch: Sketch, made_id: str, ref, bodies, history, basis: ResolvedPlane):
    """(lost reason or None, the projection, the decision) for a body-edge copy: the edge is re-found as a vertex reference is (signature, then OCCT
    history), and the reference keeps the index and, unless the binding is only potentially right, the signature it was found by. A potentially-moved
    binding is still followed, and reported on the copy's Points (`moved_reference_point_ids`) as a vertex reference's is."""
    from app.sketch.projection import project_edge_onto_sketch

    decision = _decide_subshape(ref.body_id, ref.edge_index, ref.signature, ref.lineage, "edge", bodies, history)
    if decision.status == ReferenceStatus.LOST or decision.index is None:
        return decision.reason or "no_match", None, decision
    refreshed = replace(ref, edge_index=decision.index)
    if decision.status != ReferenceStatus.POTENTIALLY_MOVED:
        refreshed = replace(refreshed, signature=measurer_for(bodies[ref.body_id], "edge").signature(decision.index))
    if decision.lineage is not None:
        refreshed = replace(refreshed, lineage=decision.lineage)
    sketch.external_curves[made_id] = refreshed
    edge = topods.Edge(resolve_subshape_from_bodies(bodies, SubShapeRef(body_id=ref.body_id, shape_type=SubShapeType.EDGE, index=decision.index)))
    return None, project_edge_onto_sketch(edge, basis, sampled_segments=ref.sampled_segments or None), decision


def _reproject_sketch_entity(part: Part, sketch: Sketch, ref, basis: ResolvedPlane, cache: dict):
    """(lost reason or None, the projection) for a copy of another Sketch's entity (plan part C2): see `app.document.projected_curves.project_source_entity`."""
    from app.document.projected_curves import project_source_entity

    return project_source_entity(
        part, sketch, ref.source_sketch_feature_id, ref.source_entity_id, basis, sampled_segments=ref.sampled_segments or None, cache=cache
    )


def resolve_point_ref_position(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    point_ref: PointRef,
    excluded_feature_ids: frozenset[str],
) -> tuple[float, float, float]:
    """C4: `point_ref`'s own world-space position - a Body vertex's directly
    (see `_resolve_vertex_position`), or a Sketch Point's local (x, y)
    mapped through its own Sketch's resolved basis (fixed or custom, via
    `basis_for_sketch` - the same recursive resolution `resolve_create_
    plane_from_bodies`'s own `NORMAL_TO_LINE_AT_POINT` branch already uses).

    Renamed from `_resolve_point_ref_position` (Phase 6, `docs/assembly-
    scope.md` §3) and promoted to public - `app.document.assembly_solver`
    needs the exact same "resolve a `PointRef` to a world position" logic
    for a mate's own point-like references, mirroring `resolve_plane_ref`'s
    own identical public-promotion precedent in this same file. Behavior is
    unchanged - only the name and its one call site below moved.

    `fixed_point` (`docs/origin-scope.md` section 4.3): the part origin, (0, 0, 0) in the Part's own frame - a three-point plane
    through it, a Sketch whose placement origin is it (projected onto its plane), a mate to it."""
    if point_ref.fixed_point is not None:
        return (0.0, 0.0, 0.0)
    if point_ref.sketch_3d_ref is not None:
        from app.document.sketch_3d import point_position

        return point_position(part, point_ref.sketch_3d_ref, bodies, excluded_feature_ids)
    if point_ref.vertex_ref is not None:
        point = _resolve_vertex_position(bodies, point_ref.vertex_ref)
        return (point.X(), point.Y(), point.Z())
    assert point_ref.sketch_point_ref is not None
    ref = point_ref.sketch_point_ref
    sketch_point = resolve_sketch_entity(ref)
    assert isinstance(sketch_point, Point)  # entity_type already validated POINT by resolve_sketch_entity
    sketch = get_sketch_or_404(ref.sketch_id)
    basis = basis_for_sketch(part, sketch, bodies, excluded_feature_ids)
    return basis_point(basis, sketch_point.x, sketch_point.y)


def resolve_three_points_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    point_refs: list[PointRef],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """C4: the `_from_bodies` core of `resolve_three_points_feature` -
    resolves each of `point_refs`' three entries to a world position (see
    `resolve_point_ref_position`) and delegates the actual plane math to
    `app.document.plane_geometry.resolve_three_points`, which needs no OCCT
    of its own once given three plain positions."""
    p0, p1, p2 = (
        resolve_point_ref_position(part, bodies, point_ref, excluded_feature_ids)
        for point_ref in point_refs
    )
    return resolve_three_points(p0, p1, p2)


def resolve_three_points_feature(
    part: Part,
    point_refs: list[PointRef],
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C4: resolves a THREE_POINTS CreatePlaneFeature - fresh wrapper around
    `resolve_three_points_from_bodies`, mirroring `resolve_offset_face`'s own
    fresh-vs-`_from_bodies` split. Named with a `_feature` suffix (unlike
    every other `resolve_<type>` fresh wrapper here) only to avoid shadowing
    `app.document.plane_geometry.resolve_three_points`, which this calls
    (via `resolve_three_points_from_bodies`) rather than duplicates."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_three_points_from_bodies(part, bodies, point_refs, excluded_feature_ids)


def resolve_normal_to_curve_feature_at_parameter_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    curve_feature_id: str,
    parameter: float,
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """`NORMAL_TO_CURVE_FEATURE_AT_PARAMETER`'s own resolver - a plane normal
    to a Curve feature's (Helix/Intersection curve) own tangent at `parameter`
    (a 0-1 arc-length fraction along it), through the point there. Unlike
    `resolve_normal_to_arc_at_point` (pure-Python 2D circle math on a Sketch
    Arc), this always resolves a real OCCT `TopoDS_Edge`/`Geom_Curve` (via
    `app.document.curve.resolve_curve_feature_by_id`), so it lives here with
    this module's other OCCT-based resolvers - same "no in-plane reference of
    its own, use `arbitrary_perpendicular_basis`" treatment `resolve_normal_
    to_edge_through_vertex_from_bodies` already gives a straight Body edge.

    Function-local import of `app.document.curve` (not a module-level one):
    that module itself imports `resolve_plane_ref`/`resolve_sketch_basis`
    from here (for a Helix's own `axis_ref`/an Intersection curve's own
    Sketch basis) - a module-level import here would be circular."""
    from app.document.curve import point_and_tangent_at_fraction, resolve_curve_feature_by_id

    resolved_curve = resolve_curve_feature_by_id(part, curve_feature_id, bodies, excluded_feature_ids)
    point, tangent = point_and_tangent_at_fraction(resolved_curve.wire, resolved_curve.length, parameter)
    normal = (tangent.X(), tangent.Y(), tangent.Z())
    magnitude = math.sqrt(sum(component**2 for component in normal))
    normal = tuple(component / magnitude for component in normal)
    origin = (point.X(), point.Y(), point.Z())
    x_axis, y_axis = arbitrary_perpendicular_basis(normal)
    return ResolvedPlane(origin=origin, normal=normal, x_axis=x_axis, y_axis=y_axis)


def resolve_create_plane_from_bodies(
    part: Part,
    feature: CreatePlaneFeature,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> ResolvedPlane:
    """C2/C3/C4: the `_from_bodies` core of `resolve_create_plane` - the
    single dispatch point for every `PlaneType` that never triggers its
    own top-level `compute_part_bodies` call (see module docstring)."""
    if feature.plane_type == PlaneType.SQUARE_TO_LINE:
        return resolve_square_to_line(part, feature, bodies, excluded_feature_ids).plane
    if feature.plane_type == PlaneType.OFFSET_FACE:
        assert len(feature.face_refs) == 1 and feature.offset is not None
        return resolve_offset_face_from_bodies(
            part, bodies, feature.face_refs[0], feature.offset, excluded_feature_ids
        )
    if feature.plane_type == PlaneType.MIDPLANE:
        assert len(feature.face_refs) == 2
        return resolve_midplane_from_bodies(
            part, bodies, feature.face_refs[0], feature.face_refs[1], excluded_feature_ids
        )
    if feature.plane_type == PlaneType.NORMAL_TO_EDGE_THROUGH_VERTEX:
        assert feature.edge_ref is not None and feature.vertex_ref is not None
        return resolve_normal_to_edge_through_vertex_from_bodies(
            bodies, feature.edge_ref, feature.vertex_ref
        )
    if feature.plane_type == PlaneType.PARALLEL_TO_FACE_THROUGH_VERTEX:
        assert len(feature.face_refs) == 1 and feature.vertex_ref is not None
        return resolve_parallel_face_through_vertex_from_bodies(
            part, bodies, feature.face_refs[0], feature.vertex_ref, excluded_feature_ids
        )
    if feature.plane_type == PlaneType.THREE_POINTS:
        assert len(feature.point_refs) == 3
        return resolve_three_points_from_bodies(part, bodies, feature.point_refs, excluded_feature_ids)
    if feature.plane_type == PlaneType.NORMAL_TO_CURVE_FEATURE_AT_PARAMETER:
        assert feature.curve_feature_id is not None and feature.curve_parameter is not None
        return resolve_normal_to_curve_feature_at_parameter_from_bodies(
            part, bodies, feature.curve_feature_id, feature.curve_parameter, excluded_feature_ids
        )
    if feature.sketch_3d_line_ref is not None:
        assert feature.sketch_3d_point_ref is not None
        return _resolve_normal_to_sketch_3d_line(part, feature.sketch_3d_line_ref, feature.sketch_3d_point_ref, bodies, excluded_feature_ids)
    assert feature.line_ref is not None and feature.point_ref is not None
    sketch = get_sketch_or_404(feature.line_ref.sketch_id)
    basis = basis_for_sketch(part, sketch, bodies, excluded_feature_ids)
    if feature.plane_type == PlaneType.NORMAL_TO_CURVE_AT_POINT:
        return resolve_normal_to_arc_at_point(feature.line_ref, feature.point_ref, basis)
    return resolve_normal_to_line_at_point(feature.line_ref, feature.point_ref, basis)


def _resolve_normal_to_sketch_3d_line(
    part: Part,
    line_ref: Sketch3DEntityRef,
    point_ref: Sketch3DEntityRef,
    bodies: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> ResolvedPlane:
    """NORMAL_TO_LINE_AT_POINT on a 3D sketch: square to the line (from its `a` to its `b`) at the end named. 422 `point_not_on_line` for a point
    that is not an end of it, and `collinear_points` (as three points in one place) for a line of no length."""
    from app.document.sketch_3d import line_ends, point_position

    a, b = line_ends(part, line_ref, bodies, excluded_feature_ids)
    origin = point_position(part, point_ref, bodies, excluded_feature_ids)
    line = next(line for line in part.get_feature(line_ref.feature_id).state.lines if line.id == line_ref.entity_id)
    if point_ref.feature_id != line_ref.feature_id or point_ref.entity_id not in (line.a, line.b):
        raise HTTPException(
            status_code=422,
            detail={"type": "point_not_on_line", "feature_id": line_ref.feature_id, "line_id": line_ref.entity_id, "point_id": point_ref.entity_id},
        )
    direction = tuple(q - p for p, q in zip(a, b))
    if math.dist(a, b) < SAME_PLACE:
        raise HTTPException(status_code=422, detail={"type": "collinear_points"})
    return plane_square_to(origin, direction)


def resolve_create_plane(
    part: Part, feature: CreatePlaneFeature, excluded_feature_ids: frozenset[str] = frozenset()
) -> ResolvedPlane:
    """C2: the single dispatch point `app.document.router` uses regardless
    of `feature.plane_type` - callers never need to branch on `plane_type`
    themselves. Fresh wrapper around `resolve_create_plane_from_bodies`,
    mirroring `resolve_offset_face`/`resolve_midplane`'s own fresh-vs-
    `_from_bodies` split. Every branch raises its own structured 422 on
    failure; this function adds no behavior of its own beyond the dispatch
    and the one-time `bodies` computation."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_create_plane_from_bodies(part, feature, bodies, excluded_feature_ids)
