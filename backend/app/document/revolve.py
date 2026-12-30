"""OCCT geometry construction for RevolveFeature (Prompt F) - the Revolve
module described in the project brief's section 4.4, kept separate from
app.document.router the same way app.document.extrude/fillet/chamfer already
are.

Boss/Cut parity with Extrude (Prompt F's own resolved decision, not
re-litigated here): a RevolveFeature's raw solid (`resolve_revolve_from_bodies`
below) is combined with `target_body_ids` by the exact same fuse/cut/register
dispatch `app.document.extrude.compute_part_bodies` already uses for
ExtrudeFeature (see `app.document.extrude._apply_boss_or_cut`, shared rather
than duplicated) - this module only builds the raw revolved solid, mirroring
`app.document.extrude._solid_for_extrude_feature`'s own contract (return
`None` if the backing Sketch has no extrudable/revolvable profile).

Imported from app.document.extrude's own compute_part_bodies via a
function-local import (see that function's own doc comment), the same
circular-import avoidance app.document.fillet/chamfer already use: this
module needs compute_part_bodies/face_for_profile/EXTRUDABLE_STATUSES from
extrude.py at module level, so extrude.py cannot import this module back at
its own module level.
"""

import logging
import math

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeRevol
from OCC.Core.BRep import BRep_Tool
from OCC.Core.gp import gp_Pln
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Shape

from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import (
    EXTRUDABLE_STATUSES,
    EdgeProvenanceEntry,
    _edge_provenance_from_builder,
    _profile_boundary_shapes,
    _record_feature_edge_provenance,
    basis_normal,
    compute_part_bodies,
    excluded_with_own_id,
    face_for_profile,
    select_profiles,
    wire_for_profile,
)
from app.document.loft import wire_for_open_chain
from app.document.origin_refs import revolve_axis
from app.document.models import Part, RevolveFeature, SketchFeature
from app.document.thin_profile import (
    ThinProfileError,
    checked_ring,
    ring_for_closed_wire,
    ring_for_open_wire,
    side_away_from_axis,
    wall_section_closed,
    wall_section_open,
)
from app.document.wall_profile import sketch_gp_plane
from app.sketch.profile import OpenChainStatus, ProfileStatus, detect_open_chain, detect_profile, with_islands, with_outlined_islands
from app.sketch.store import get_sketch_or_404

logger = logging.getLogger(__name__)


def _revolve_failed() -> HTTPException:
    """Prompt F: `BRepPrimAPI_MakeRevol.IsDone()` returned false - a
    geometric failure (the axis passes through the Profile in a way that
    self-intersects the swept solid, etc.), not a malformed reference. 422,
    matching `app.document.fillet._fillet_failed`/`app.document.chamfer.
    _chamfer_failed`'s identical "structured error, not an uncaught OCCT
    exception surfacing as a 500" convention."""
    return HTTPException(status_code=422, detail={"type": "revolve_failed"})


def _thin_revolve_failed(reason: str) -> HTTPException:
    """Item 5 (thin Revolve): the wall could not be built. `reason`: `inward_collapsed` (the wall is thicker than the profile),
    `offset_failed`, `invalid_ring`, `crosses_axis` (the wall would reach across the axis, so the revolve would intersect itself),
    `near_axis` (an open chain's end is almost, but not exactly, on the axis) or `revolve_failed`."""
    return HTTPException(status_code=422, detail={"type": "thin_revolve_failed", "reason": reason})


def resolve_revolve_from_bodies(
    feature: RevolveFeature,
    sketch_feature: SketchFeature,
    part: Part,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> TopoDS_Shape | None:
    """The raw revolved solid for `feature`, or `None` if its backing Sketch
    no longer has a revolvable profile - mirrors `app.document.extrude.
    _solid_for_extrude_feature`'s own contract exactly (callers skip rather
    than error, per the same "a stale/edited-away profile shouldn't fail the
    whole mesh request" reasoning).

    Boss/Cut dispatch (fusing/cutting the returned solid into `bodies_so_far`)
    is the caller's job - see `app.document.extrude._apply_boss_or_cut`,
    shared with `ExtrudeFeature` - not this function's, since that logic is
    identical regardless of which Feature type produced the new solid.

    A MultiProfile Sketch (disjoint outer loops, C2) produces one revolved
    solid per sub-profile, combined into a `TopoDS_Compound` - transparent to
    every caller, exactly like `_solid_for_extrude_feature`'s own MultiProfile
    handling.

    Prompt G: `feature.profile_refs`, if non-empty, narrows the MultiProfile
    case down to just the named outer profile(s) - see `app.document.
    extrude.select_profiles`, reused directly rather than re-derived (can
    raise `invalid_profile_ref`, same as Extrude's own resolver)."""
    sketch = get_sketch_or_404(sketch_feature.sketch_id)
    result = detect_profile(sketch)
    # Sketcher-roadmap Phase 7 (2D Pattern/Mirror): see extrude.py's
    # identical call site for why this re-expansion is needed here too (a
    # no-instance Sketch is a no-op, returning the same object).
    sketch = sketch.expand_pattern_and_mirror_instances()
    if feature.thickness is not None:
        return _thin_revolve_solid(feature, sketch_feature, sketch, result, part, bodies_so_far, excluded_feature_ids)
    if result.status not in EXTRUDABLE_STATUSES:
        logger.warning(
            "Skipping RevolveFeature %s: sketch %s has no closed profile (status=%s)",
            feature.id,
            sketch.id,
            result.status.value,
        )
        return None

    basis = resolve_sketch_basis(part, sketch_feature, bodies_so_far, excluded_feature_ids)
    axis = revolve_axis(part, bodies_so_far, feature.axis, basis, excluded_feature_ids)
    angle_radians = math.radians(feature.angle)

    if result.status == ProfileStatus.CLOSED_LOOP:
        assert result.profile is not None
        candidates = [result.profile]
    else:
        candidates = result.loops
    profiles = select_profiles(candidates, feature.profile_refs)

    solids = []
    provenance_by_profile: list[dict[str, dict[str, EdgeProvenanceEntry]] | None] = []
    for profile in with_islands(profiles):
        face = face_for_profile(sketch, profile, basis)
        revol_maker = BRepPrimAPI_MakeRevol(face, axis, angle_radians)
        if not revol_maker.IsDone():
            raise _revolve_failed()
        shape = revol_maker.Shape()
        solids.append(shape)
        point_to_vertex, line_to_edge = _profile_boundary_shapes(sketch, profile, basis, face)
        provenance_by_profile.append(_edge_provenance_from_builder(revol_maker, point_to_vertex, line_to_edge, shape))

    if len(solids) == 1:
        # Workstream 12 (docs/ai-modelling/12-provenance-edge-selectors.md):
        # same "only the common single-profile, no-target case" reasoning
        # as `app.document.extrude._solid_for_extrude_feature`'s identical
        # guard - see that function's own comment.
        provenance = provenance_by_profile[0]
        if not feature.target_body_ids and provenance is not None:
            _record_feature_edge_provenance(part, feature.id, provenance, excluded_feature_ids)
        return solids[0]

    builder = BRep_Builder()
    compound = TopoDS_Compound()
    builder.MakeCompound(compound)
    for solid in solids:
        builder.Add(compound, solid)
    return compound


def _first_vertex(wire):
    from OCC.Core.TopExp import topexp
    from OCC.Core.TopoDS import TopoDS_Vertex

    first, last = TopoDS_Vertex(), TopoDS_Vertex()
    topexp.Vertices(wire, first, last)
    return first


def _closed_ring(outer_wire, thickness: float, direction, basis):
    """The 2D ring, and when it fails (lines mixed with splines) the wall section Extrude and Sweep use."""
    try:
        return ring_for_closed_wire(outer_wire, thickness, direction)
    except ThinProfileError as error:
        try:
            return wall_section_closed(outer_wire, thickness, direction, sketch_gp_plane(basis))
        except ThinProfileError:
            raise error from None  # the reason an app already knows


def _open_ring(open_wire, thickness: float, direction, axis, plane):
    """`_closed_ring` for an open chain (a spline's 2D offset fails). The side is still the one away from, or toward, the axis."""
    try:
        return ring_for_open_wire(open_wire, thickness, direction, axis, plane)
    except ThinProfileError as error:
        if error.reason == "near_axis":
            raise
        try:
            return wall_section_open(open_wire, thickness, direction, plane, side_away_from_axis(open_wire, plane, axis))
        except ThinProfileError:
            raise error from None


def _thin_revolve_solid(
    feature: RevolveFeature,
    sketch_feature: SketchFeature,
    sketch,
    result,
    part: Part,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> TopoDS_Shape | None:
    """A thin Revolve (`feature.thickness` set): offset the profile's wire in 2D (`app.document.thin_profile`) and revolve the
    ring between the offsets. A closed profile always wins (its outer wire; holes are not thinned in v1); a Sketch with no closed
    profile but one open chain is revolved as that chain (same fallback as Revolve Surface). `profile_refs` applies to closed
    profiles only. No edge provenance is recorded for this branch (as for a thin Extrude)."""
    basis = resolve_sketch_basis(part, sketch_feature, bodies_so_far, excluded_feature_ids)
    axis = revolve_axis(part, bodies_so_far, feature.axis, basis, excluded_feature_ids)
    angle_radians = math.radians(feature.angle)
    thickness = abs(feature.thickness)

    rings = []
    try:
        if result.status in EXTRUDABLE_STATUSES:
            candidates = [result.profile] if result.status == ProfileStatus.CLOSED_LOOP else result.loops
            for profile in with_outlined_islands(select_profiles(candidates, feature.profile_refs)):
                outer_wire = wire_for_profile(sketch, profile, basis)
                rings.append(checked_ring(_closed_ring(outer_wire, thickness, feature.thickness_direction, basis), axis))
        else:
            open_result = detect_open_chain(sketch)
            if open_result.status != OpenChainStatus.SINGLE_CHAIN:
                logger.warning(
                    "Skipping thin RevolveFeature %s: sketch %s has no closed profile or single open chain",
                    feature.id,
                    sketch.id,
                )
                return None
            try:
                open_wire = wire_for_open_chain(sketch, open_result.chain, basis)
            except RuntimeError:  # a line shrunk to nothing
                raise ThinProfileError("offset_failed") from None
            first_point = BRep_Tool.Pnt(_first_vertex(open_wire))
            plane = gp_Pln(first_point, basis_normal(basis))
            rings.append(checked_ring(_open_ring(open_wire, thickness, feature.thickness_direction, axis, plane), axis))
    except ThinProfileError as error:
        raise _thin_revolve_failed(error.reason) from None

    solids = []
    for ring in rings:
        revol_maker = BRepPrimAPI_MakeRevol(ring, axis, angle_radians)
        if not revol_maker.IsDone():
            raise _thin_revolve_failed("revolve_failed")
        solids.append(revol_maker.Shape())
    if len(solids) == 1:
        return solids[0]
    builder = BRep_Builder()
    compound = TopoDS_Compound()
    builder.MakeCompound(compound)
    for solid in solids:
        builder.Add(compound, solid)
    return compound


def resolve_revolve(
    part: Part, feature: RevolveFeature, excluded_feature_ids: frozenset[str] = frozenset()
) -> TopoDS_Shape | None:
    """Fresh entry point for the router's create/update validation - computes
    `bodies` *as if `feature` weren't in `part.features` yet* (excludes its
    own id in addition to whatever the caller already excludes), mirroring
    `app.document.fillet.resolve_fillet`'s self-exclusion convention. Needed
    here for the same reason it's needed there even though Revolve is
    Boss/Cut-shaped (not an in-place modify like Fillet/Chamfer): re-
    validating an *edit* to an existing Revolve must be checked against its
    target Body's shape *before* this Revolve's own (about-to-be-replaced)
    Boss/Cut effect, not stacked on top of it - without this, `compute_part_
    bodies` would apply this Revolve's *old* angle/axis/mode to its target(s)
    before this function ever got a chance to validate the *candidate* one
    against them. A brand-new Feature (not yet in `part.features`) is
    unaffected - its id isn't there to exclude in the first place."""
    sketch_feature = part.get_feature(feature.sketch_feature_id)
    if not isinstance(sketch_feature, SketchFeature):
        raise HTTPException(
            status_code=400,
            detail="sketch_feature_id does not refer to a SketchFeature in this Part",
        )
    all_excluded = excluded_feature_ids | {feature.id}
    bodies = compute_part_bodies(part, excluded_with_own_id(part, feature.id, excluded_feature_ids)) # (see resolve_sweep)
    return resolve_revolve_from_bodies(feature, sketch_feature, part, bodies, all_excluded)
