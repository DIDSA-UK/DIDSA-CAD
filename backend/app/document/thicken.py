"""OCCT geometry construction for `ThickenFeature` - Phase 2 surfacing
package, first of four surface-consuming tools (Thicken/Knit Surfaces/Solid
from Surfaces/Offset Surface). Thickens the shell produced by an existing
upstream surface-producing Feature into a brand-new, standalone solid Body,
via `app.document.loft.thicken_shell_to_solid` (the Phase-0-extracted
function `LoftFeature`'s own thin/open-chain path already uses, including
its own volume-sign fixup) - not reimplemented here, matching this
codebase's "shared low-level primitives live in a neutral/source module,
never cross-imported between sibling Feature modules" convention (`app.
document.loft` is the proven source for this one, the same way `app.
document.surface_ops` is for Knit Surfaces/Solid from Surfaces).

**Verification status**: like every other genuinely new OCCT technique in
this project, this module needs a real on-device/CI pass before being
trusted - this repo's dev sandbox has never had `pythonocc-core` installed."""

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Check
from OCC.Core.TopAbs import TopAbs_COMPOUND, TopAbs_FACE
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Iterator, TopoDS_Shape

from app.document.extrude import compute_part_bodies
from app.document.graph import resolve_feature_produces
from app.document.loft import thicken_shell_to_solid
from app.document.models import Part, Produces, ThickenFeature


# `BRepAlgoAPI_Check(solid, False, True)` (the self-intersection test alone) costs
# roughly 8 ms a face and grows faster than linearly (measured on gears: 82
# faces 0.3 s, 242 faces 1.3 s, 602 faces 4.9 s), and it runs again whenever the
# Thicken or anything upstream of it is recomputed. Above this many faces the
# check is skipped (no warning). This is a bound on the face-count cost only, not
# a time limit: a few-face solid whose offset faces overlap heavily can cost as
# much as a 242-face one (the repro takes 1.2 to 1.8 s). See docs/status.md, W3.
SELF_INTERSECTION_CHECK_MAX_FACES = 250

SELF_INTERSECTING_WARNING = (
    "self_intersecting: the thickened solid overlaps itself (the offset faces cross near a sharp "
    "corner or a tight curve). It is kept, but Split, Combine and volume results on it can be wrong. "
    "Try a smaller thickness or a smoother surface."
)


def _face_count(shape: TopoDS_Shape) -> int:
    explorer = TopExp_Explorer(shape, TopAbs_FACE)
    count = 0
    while explorer.More():
        count += 1
        explorer.Next()
    return count


def self_intersection_warnings(solid: TopoDS_Shape) -> list[str]:
    """`[SELF_INTERSECTING_WARNING]` when OCCT's boolean-operation checker finds
    the solid crossing itself, else `[]`. `BRepCheck_Analyzer` passes such a
    solid (a ruled surface over an arc and a kinked polyline, thickened by 1 mm),
    so it is not enough. Only the self-intersection test is run (`bTestSE=False,
    bTestSI=True`): the small-edge test also fails on these shapes but is a
    different, harmless finding. Skipped above `SELF_INTERSECTION_CHECK_MAX_FACES`
    faces (cost). Best effort: a checker error gives no warning."""
    if _face_count(solid) > SELF_INTERSECTION_CHECK_MAX_FACES:
        return []
    try:
        return [] if BRepAlgoAPI_Check(solid, False, True).IsValid() else [SELF_INTERSECTING_WARNING]
    except Exception:  # noqa: BLE001 - OCCT raises RuntimeError subclasses; a failed check must never fail the Thicken
        return []


def _invalid_surface_feature_ref(surface_feature_id: str, detail: str) -> HTTPException:
    """`surface_feature_id` doesn't resolve to a real, currently-computable
    `Produces.SURFACE` Feature in this Part - a stale/deleted/wrong-type
    reference, mirrors every other tool's own "structurally-valid-looking
    reference that doesn't actually resolve" 422 convention."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "invalid_surface_feature_ref",
            "surface_feature_id": surface_feature_id,
            "detail": detail,
        },
    )


def _thicken_failed(detail: str) -> HTTPException:
    """A structurally-valid surface source that OCCT nonetheless couldn't
    thicken - mirrors `app.document.loft._loft_failed`'s own "resolvable
    parameters, unresolvable geometry" distinction. Wraps `app.document.
    loft.thicken_shell_to_solid`'s own `ValueError`."""
    return HTTPException(status_code=422, detail={"type": "thicken_failed", "detail": detail})


def resolve_surface_feature_shape(
    part: Part, surface_feature_id: str, bodies_so_far: dict[str, TopoDS_Shape]
) -> TopoDS_Shape:
    """Resolves `surface_feature_id` to its live shape in `bodies_so_far` -
    shared resolution shape every Phase 2 surface-consuming tool uses
    (Thicken/Knit Surfaces/Solid from Surfaces/Offset Surface each call an
    equivalent of this in their own module, not cross-imported from here,
    matching this codebase's own "no sibling-Feature-module internals
    reuse" convention - kept as one function per module rather than a
    shared one since each call site's own error type/detail differs
    slightly). Validates the referenced Feature exists and currently
    `produces == Produces.SURFACE`, then fetches its shape from `bodies_
    so_far` (raises if missing - a stale reference that resolved
    structurally but has no live shape, e.g. its own upstream Sketch was
    deleted)."""
    source_feature = part.get_feature(surface_feature_id)
    if source_feature is None or resolve_feature_produces(source_feature, part) != Produces.SURFACE:
        raise _invalid_surface_feature_ref(
            surface_feature_id, "does not refer to a surface-producing Feature in this Part"
        )
    shape = bodies_so_far.get(surface_feature_id)
    if shape is None:
        raise _invalid_surface_feature_ref(surface_feature_id, "could not be resolved to a live shape")
    return shape


def _thickened(surface: TopoDS_Shape, thickness: float) -> TopoDS_Shape:
    """`thicken_shell_to_solid`, for each piece of a surface in several (a Wrap or a Surface of more than one shape): the kernel takes one
    connected surface at a time."""
    pieces = []
    if surface.ShapeType() == TopAbs_COMPOUND:
        children = TopoDS_Iterator(surface)
        while children.More():
            pieces.append(children.Value())
            children.Next()
    if len(pieces) < 2:
        return thicken_shell_to_solid(surface, thickness)
    builder, result = BRep_Builder(), TopoDS_Compound()
    builder.MakeCompound(result)
    for piece in pieces:
        builder.Add(result, _thickened(piece, thickness))
    return result


def resolve_thicken_from_bodies(
    feature: ThickenFeature,
    part: Part,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
    check_self_intersection: bool = False,
) -> tuple[TopoDS_Shape, list[str]]:
    """The raw thickened solid for `feature`, plus its non-blocking warnings
    (`self_intersection_warnings`, only when `check_self_intersection`: the
    caller passes it when the result will be recorded, i.e. a real rebuild with no
    excluded features, so a rollback preview or a validation compute never pays
    for a check whose answer is dropped) - a Thicken has exactly one
    required input, no legitimate "temporarily nothing to build" state to
    tolerate (mirrors `app.document.loft.resolve_loft_from_bodies`'s own
    "always raise" reasoning), so this always either returns a real solid
    or raises."""
    shell = resolve_surface_feature_shape(part, feature.surface_feature_id, bodies_so_far)
    try:
        solid = _thickened(shell, feature.thickness)
    except ValueError as exc:
        raise _thicken_failed(str(exc)) from None
    return solid, (self_intersection_warnings(solid) if check_self_intersection else [])


def resolve_thicken(
    part: Part, feature: ThickenFeature, excluded_feature_ids: frozenset[str] = frozenset()
) -> TopoDS_Shape:
    """Fresh entry point for the router's create/update validation - mirrors
    `app.document.loft.resolve_loft`'s own self-exclusion convention
    exactly (computes `bodies` as if `feature` weren't in `part.features`
    yet)."""
    all_excluded = excluded_feature_ids | {feature.id}
    bodies = compute_part_bodies(part, all_excluded)
    # Validation only: no self-intersection check here (its answer would be
    # dropped); the response reads it from the real rebuild's warnings cache.
    solid, _ = resolve_thicken_from_bodies(feature, part, bodies, all_excluded)
    return solid
