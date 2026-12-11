"""OCCT geometry construction for PatternFeature (Pattern/Mirror scoping's
Phase 2/4 - see `docs/pattern-mirror-scope.md` §2.2/§2.3/§4):

- **Rectangular** (`pattern_type=RECTANGULAR`, Phase 2): repeats one Body
  along one or two directions via OCCT `gp_Trsf.SetTranslation`.
- **Circular** (`pattern_type=CIRCULAR`, Phase 4): repeats one Body around
  an axis via OCCT `gp_Trsf.SetRotation`.

Both share the identical "index 0 is the untouched seed Body itself, never
re-created" convention (see `PatternFeature`'s own docstring). Kept in its
own module and imported from `app.document.extrude`'s own
`compute_part_bodies` via a function-local import (see that function's own
doc comment) to avoid a circular import - same convention `app.document.
mirror`/`fillet`/`chamfer` already establish, since this module needs
`compute_part_bodies` at module level.
"""

import logging
import math

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps
from OCC.Core.gp import gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Shape

from app.document.reference_history import note_operation
from app.document.extrude import compute_part_bodies
from app.document.graph import (
    body_ids_for_feature_id,
    tool_feature_qualifies,
)
from app.document.origin_refs import axis_ref_direction, resolve_axis_ref
from app.document.models import (
    Part,
    PatternFeature,
    PatternOrientationMode,
    PatternType,
)

logger = logging.getLogger(__name__)

def _pattern_source_not_found(body_id: str) -> HTTPException:
    """One of `source_body_ids`' entries doesn't currently resolve to a Body
    in the accumulator - same structured 422 envelope as every other
    `missing_reference` in this codebase (`app.document.mirror.
    _mirror_source_not_found`, `app.document.extrude._missing_reference`)."""
    return HTTPException(status_code=422, detail={"type": "missing_reference", "body_id": body_id})


def _pattern_source_feature_not_found(feature_id: str) -> HTTPException:
    """Pattern/Mirror Phase 6: one of `source_feature_ids`' entries doesn't
    currently resolve to any Body at all - mirrors `app.document.mirror.
    _mirror_source_feature_not_found`'s identical reasoning."""
    return HTTPException(status_code=422, detail={"type": "missing_reference", "feature_id": feature_id})


def effective_pattern_source_body_ids(bodies: dict[str, TopoDS_Shape], feature: PatternFeature) -> list[str]:
    """Pattern/Mirror Phase 6 (`docs/pattern-mirror-scope.md` §2.8/§4):
    `feature.source_body_ids` (explicit Body picks) combined with every
    Body each `feature.source_feature_ids` entry (a Feature-tree pick)
    currently resolves to (`app.document.graph.body_ids_for_feature_id`) -
    deduplicated, preserving first-occurrence order, so a Body named both
    directly and via its own owning Feature is only ever patterned once.
    Mirrors `app.document.mirror.effective_mirror_source_body_ids` exactly
    (public for the same reason - `app.document.extrude.compute_part_
    bodies`'s own `PatternFeature` branch needs the identical expanded list
    for its `MergeMode.FUSE_INTO_ONE` base ids). Raises `_pattern_source_
    feature_not_found` for a `source_feature_ids` entry that currently
    resolves to no Body at all."""
    seen: set[str] = set()
    ordered: list[str] = []
    for body_id in feature.source_body_ids:
        if body_id not in seen:
            seen.add(body_id)
            ordered.append(body_id)
    for feature_id in feature.source_feature_ids:
        matches = body_ids_for_feature_id(bodies, feature_id)
        if not matches:
            raise _pattern_source_feature_not_found(feature_id)
        for body_id in matches:
            if body_id not in seen:
                seen.add(body_id)
                ordered.append(body_id)
    return ordered


def _pattern_failed(body_id: str) -> HTTPException:
    """`BRepBuilderAPI_Transform` produced an invalid result for the seed
    Body named by `body_id` - rare for a rigid translation (unlike a
    boolean, a pattern instance essentially never fails geometrically the
    way a fillet/chamfer/fuse can), but kept for the same "never let a raw
    OCCT failure surface as an uncaught 500" reason every other structured
    geometry error in this codebase exists for."""
    return HTTPException(status_code=422, detail={"type": "pattern_failed", "body_id": body_id})


def _rectangular_instances(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    source: TopoDS_Shape,
    source_id: str,
    excluded_feature_ids: frozenset[str],
) -> dict[int, TopoDS_Shape]:
    """The Rectangular Pattern (Phase 2) instance loop - `direction_1` is
    always resolved and used; `direction_2` is only resolved when
    `count_2 > 1` (see `PatternFeature`'s own docstring - a stale/unset
    `direction_2` is otherwise functionally inert anyway, since `j` never
    exceeds 0 when `count_2 == 1`, but skipping its resolution entirely
    also means a stale `direction_2` reference can never break a pattern
    it doesn't actually affect). `reverse_1`/`reverse_2` flip each
    direction before any instance is generated. Index 0 (`i=0, j=0`) is
    never a key in the returned dict - see `resolve_pattern_from_bodies`'s
    own doc comment. `skip_indices` (Phase 3) is filtered out the same
    way - a skipped instance's `BRepBuilderAPI_Transform` is never even
    briefly built, cheaper than generate-then-discard."""
    dir_1 = axis_ref_direction(part, bodies, feature.direction_1, excluded_feature_ids)
    if feature.reverse_1:
        dir_1 = dir_1.Reversed()
    dir_2 = None
    if feature.count_2 > 1 and feature.direction_2 is not None:
        dir_2 = axis_ref_direction(part, bodies, feature.direction_2, excluded_feature_ids)
        if feature.reverse_2:
            dir_2 = dir_2.Reversed()

    skip_indices = set(feature.skip_indices)
    instances: dict[int, TopoDS_Shape] = {}
    for i in range(feature.count_1):
        for j in range(feature.count_2):
            index = i * feature.count_2 + j
            if index == 0 or index in skip_indices:
                continue
            offset = gp_Vec(dir_1) * (i * feature.spacing_1)
            if dir_2 is not None:
                offset = offset + gp_Vec(dir_2) * (j * feature.spacing_2)
            trsf = gp_Trsf()
            trsf.SetTranslation(offset)
            transform = BRepBuilderAPI_Transform(source, trsf, True)
            if not transform.IsDone():
                raise _pattern_failed(source_id)
            instances[index] = transform.Shape()
    return instances


def _shape_centroid(shape: TopoDS_Shape) -> gp_Pnt:
    """Centre of mass of `shape`, used by `MAINTAIN_ORIENTATION` as the
    point that orbits the axis. Volume properties for a solid; falls back
    to surface, then linear, properties when the shape has no volume (a
    Surface Body seed, or a wire-only tool) so the centroid is never the
    meaningless origin a zero-mass `GProp_GProps` would report."""
    for compute in (brepgprop.VolumeProperties, brepgprop.SurfaceProperties, brepgprop.LinearProperties):
        props = GProp_GProps()
        compute(shape, props)
        if abs(props.Mass()) > 1e-12:
            return props.CentreOfMass()
    return gp_Pnt(0.0, 0.0, 0.0)


def _circular_instances(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    source: TopoDS_Shape,
    source_id: str,
    excluded_feature_ids: frozenset[str],
) -> dict[int, TopoDS_Shape]:
    """The Circular Pattern (Phase 4) instance loop - `count_angular`
    instances spaced evenly across `angle_total` degrees (the per-instance
    angular step is `angle_total / count_angular`, so a full-360 pattern
    distributes evenly around the circle with no overlapping duplicate at
    both 0° and 360° - see `PatternFeature`'s own docstring).
    `reverse_angular` flips the rotation direction. Index 0 (angle 0) is
    never a key in the returned dict, same convention as the Rectangular
    case - it is always the untouched seed Body. `skip_indices` (Phase 3)
    is filtered out the same way `_rectangular_instances` does.

    `orientation_mode` (`PatternOrientationMode`) picks the per-instance
    transform:
    - `ROTATE_WITH_PATTERN` / `RADIAL_TO_AXIS`: rigid rotation of the whole
      seed about `axis` (`SetRotation`). These two are the *same* transform
      on purpose. A rigid rotation R about an axis fixes every point on the
      axis, so for a seed centroid c whose foot on the axis is p, the seed's
      own "points at the axis" vector (p - c) maps to R(p - c) = R(p) - R(c)
      = p - R(c) - exactly the "points at the axis" vector at the copy's new
      centroid R(c) (and R(p) = p is still that centroid's foot, since R
      preserves distances along the axis). Likewise the tangential and
      axial directions map onto the copy's own tangential/axial directions.
      So every body-local direction keeps its radial/tangential/axial
      attitude at every instance - which is what "radial to axis" asks for.
      `RADIAL_TO_AXIS` is therefore a label-only distinction for users who
      think of it that way, not different geometry.
    - `MAINTAIN_ORIENTATION`: only the seed's centroid is rotated about the
      axis; the whole seed is then moved by a pure translation from the old
      centroid to the rotated one, so every copy keeps the seed's exact
      local orientation (no spin)."""
    axis = resolve_axis_ref(part, bodies, feature.axis, excluded_feature_ids)
    step_radians = math.radians(feature.angle_total / feature.count_angular)
    if feature.reverse_angular:
        step_radians = -step_radians

    maintain_orientation = feature.orientation_mode == PatternOrientationMode.MAINTAIN_ORIENTATION
    centroid = _shape_centroid(source) if maintain_orientation else None

    skip_indices = set(feature.skip_indices)
    instances: dict[int, TopoDS_Shape] = {}
    for i in range(feature.count_angular):
        if i == 0 or i in skip_indices:
            continue
        trsf = gp_Trsf()
        if centroid is not None:
            target = centroid.Rotated(axis, step_radians * i)
            trsf.SetTranslation(gp_Vec(centroid, target))
        else:
            trsf.SetRotation(axis, step_radians * i)
        transform = BRepBuilderAPI_Transform(source, trsf, True)
        if not transform.IsDone():
            raise _pattern_failed(source_id)
        instances[i] = transform.Shape()
    return instances


def resolve_pattern_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    excluded_feature_ids: frozenset[str],
) -> dict[str, dict[int, TopoDS_Shape]]:
    """Every non-origin instance `feature` produces, keyed first by source
    Body id (`effective_pattern_source_body_ids` - Phase 6's combined
    `source_body_ids`/`source_feature_ids`, same order) and then by that
    source's own linear index (Rectangular: the flattened `i * count_2 +
    j`, row-major; Circular: simply the angular-step index `i` - see
    `PatternFeature`'s own docstring for both) - resolved against `bodies`,
    an already-in-progress `app.document.extrude.compute_part_bodies`
    accumulator, never a fresh recompute (same recursion-avoidance
    reasoning `app.document.mirror.resolve_mirror_from_bodies`'s own doc
    comment gives, since resolving a `sketch_line_ref` direction/axis may
    itself recurse into a referenced `CreatePlaneFeature` via `resolve_
    sketch_basis`).

    Every source shares the identical instance-transform grid (Phase 6 -
    `direction_1`/`direction_2`/`axis`, `count_1`/`count_2`/`count_
    angular`, `spacing_1`/`spacing_2`, `reverse_1`/`reverse_2`/`reverse_
    angular`, `skip_indices` all apply the same way to every source), so
    `axis_ref_direction`/`resolve_axis_ref` are (harmlessly) re-resolved once
    per source rather than hoisted out - simpler than threading a resolved
    direction/axis through, and every one of their own inputs is otherwise
    identical across sources anyway.

    Index 0 is never a key in either source's own inner dict - it is
    always that source's own seed Body itself, already registered under
    its own id and left completely untouched (this Feature never modifies
    any source, same Boss-with-no-target semantics `MirrorFeature` uses).
    Dispatches to `_rectangular_instances`/`_circular_instances` per
    `feature.pattern_type` - the two instance-generation loops share no
    code beyond this common source-lookup/dispatch, since a translation
    loop and a rotation loop have genuinely different per-instance
    parameters (a direction pair vs. a single axis+angle)."""
    result: dict[str, dict[int, TopoDS_Shape]] = {}
    for source_id in effective_pattern_source_body_ids(bodies, feature):
        source = bodies.get(source_id)
        if source is None:
            raise _pattern_source_not_found(source_id)
        if feature.pattern_type == PatternType.CIRCULAR:
            result[source_id] = _circular_instances(
                part, bodies, feature, source, source_id, excluded_feature_ids
            )
        else:
            result[source_id] = _rectangular_instances(
                part, bodies, feature, source, source_id, excluded_feature_ids
            )
    return result


def _invalid_tool_feature_ref(tool_feature_id: str) -> HTTPException:
    """Pattern/Mirror scoping's Phase 8 (`docs/pattern-mirror-scope.md`
    §2.11/§4): mirrors `app.document.mirror._invalid_tool_feature_ref`'s
    identical shape - `tool_feature_id` doesn't currently resolve to a
    qualifying Feature (missing, wrong type, or a disqualified Cut/Boss -
    see `app.document.graph.tool_feature_qualifies`)."""
    return HTTPException(
        status_code=422, detail={"type": "invalid_tool_feature_ref", "feature_id": tool_feature_id}
    )


def _resolve_pattern_tool_shape_and_target(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    excluded_feature_ids: frozenset[str],
    tool_feature_id: str | None = None,
) -> tuple[str, TopoDS_Shape, bool]:
    """Shared prefix of `resolve_pattern_tool_feature_from_bodies` (real)
    and `resolve_pattern_coarse_from_bodies` (LOD, `docs/lod-strategy/
    01-design.md` SS3): resolves `feature.tool_feature_id`'s own
    standalone, pre-boolean tool shape and this Pattern's own current
    target Body id, without realizing any instance or running any
    fuse/boolean of its own - both callers diverge only in what they do
    with the returned tool shape (real: realize + fuse instances into one
    combined tool, then boolean into the target; coarse: realize instances
    and stop there). Returns `(target_body_id, tool_shape, is_cut)`.

    Re-checks `tool_feature_qualifies` here for the same recompute-time
    drift tolerance `app.document.mirror.resolve_mirror_tool_feature_from_
    bodies`'s own identical check gives (see that function's own doc
    comment for the full reasoning). v1 scope: exactly one target -
    `target_body_ids[0]`.

    Bug fix (on-device feedback: "trying to pattern a hole produced no
    visible second hole, and a small stray cut showed up in the wrong
    corner"): `resolve_feature_tool_shape` re-derives `tool_feature_id`'s
    own standalone tool shape - which means re-resolving *its* own
    upstream dependencies (its Sketch's anchor - a `CreatePlaneFeature`'s
    `face_ref`, in the reported case) from scratch. Passing this function's
    own `bodies`/`excluded_feature_ids` straight through was wrong: those
    reflect the Part as of *this Pattern's own* position in the walk,
    which is *after* `tool_feature_id` already ran - i.e. after its own
    Cut/Boss already modified the very Body a dependency like that anchor
    Plane's `face_ref` points at. A raw OCCT face index isn't a persistent
    label (see `app.document.graph.excluded_feature_ids_after`'s own
    docstring) - resolving the Plane's `face_ref` against the *post-cut*
    Body silently returned a different face than the one actually used
    when `tool_feature_id` itself was first created, producing a
    correctly-computed-but-wrong-shaped tool (confirmed via direct
    reproduction: the anchor Plane's own resolved origin/normal differed
    between the two calls). Fixed by resolving `tool_feature_id`'s own
    pre-boolean tool shape against a *separate*, causally-consistent
    snapshot - the Part exactly as it stood right before `tool_feature_id`
    ran - rather than this Pattern's own further-advanced accumulator."""
    from app.document.extrude import resolve_feature_tool_shape_as_it_ran

    # `tool_feature_id` picks which of the Pattern's tool Features to resolve (the first when omitted).
    tool_feature_id = tool_feature_id if tool_feature_id is not None else feature.tool_feature_id
    assert tool_feature_id is not None

    tool_feature = part.get_feature(tool_feature_id)
    if not tool_feature_qualifies(tool_feature):
        raise _invalid_tool_feature_ref(tool_feature_id)

    result = resolve_feature_tool_shape_as_it_ran(part, tool_feature_id, excluded_feature_ids)
    if result is None:
        raise _invalid_tool_feature_ref(tool_feature_id)
    tool_shape, target_body_ids, is_cut = result
    if not target_body_ids:
        raise _invalid_tool_feature_ref(tool_feature_id)
    target_id = target_body_ids[0]
    if target_id not in bodies:
        raise _invalid_tool_feature_ref(tool_feature_id)
    return target_id, tool_shape, is_cut


def resolve_pattern_tool_feature_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    excluded_feature_ids: frozenset[str],
) -> tuple[str, TopoDS_Shape]:
    """Pattern/Mirror scoping's Phase 8 (`docs/pattern-mirror-scope.md`
    §2.11/§4): `PatternFeature.tool_feature_id` mode - repeats the
    referenced upstream Cut/Boss-into-target Feature's own standalone,
    pre-boolean tool shape (`_resolve_pattern_tool_shape_and_target`, which
    wraps `app.document.extrude.resolve_feature_tool_shape`) `count - 1`
    times into the *same* shared target, rather than `count` independent
    Body copies.

    Index 0 is already baked into the target - the seed Cut/Boss already
    ran once, earlier in feature order (this Feature can only reference an
    upstream Feature) - so this reuses `_rectangular_instances`/`_circular_
    instances` unchanged (passing the tool shape in as their own `source`
    parameter) to compute exactly the *other* `count - 1` transformed tool
    copies, `skip_indices` filtered the same way as the ordinary Body-seed
    path. Every realized copy is unioned into one combined tool
    (`BRepAlgoAPI_Fuse`), then a single `BRepAlgoAPI_Cut`/`BRepAlgoAPI_Fuse`
    (matching the referenced Feature's own Cut/Boss mode) is applied
    against the target's *current* shape - not `count - 1` separate
    booleans, the same "union then one boolean" reasoning `app.document.
    extrude._fuse_realized_instances` already uses for `MergeMode.FUSE_
    INTO_ONE`.

    v1 scope: exactly one target - `target_body_ids[0]`. Returns
    `(target_body_id, new_shape)`, mirroring that function's own return
    shape exactly."""
    tool_ids = feature.all_tool_feature_ids
    assert tool_ids

    # Every tool Feature is repeated on its own and applied to the one shared target, in feature order (a cut after a boss sees the boss's copies). They must
    # all act on the same Body: a Pattern has exactly one target by construction (`merge` is never KEEP_SEPARATE here).
    target_id: str | None = None
    current: TopoDS_Shape | None = None
    for tool_feature_id in tool_ids:
        this_target, tool_shape, is_cut = _resolve_pattern_tool_shape_and_target(
            part, bodies, feature, excluded_feature_ids, tool_feature_id
        )
        if target_id is None:
            target_id, current = this_target, bodies[this_target]
        elif this_target != target_id:
            raise HTTPException(
                status_code=422,
                detail={"type": "tool_features_different_targets", "feature_id": tool_feature_id, "body_id": this_target},
            )
        assert current is not None
        if feature.pattern_type == PatternType.CIRCULAR:
            instances = _circular_instances(part, bodies, feature, tool_shape, tool_feature_id, excluded_feature_ids)
        else:
            instances = _rectangular_instances(part, bodies, feature, tool_shape, tool_feature_id, excluded_feature_ids)

        combined_tool: TopoDS_Shape | None = None
        for shape in instances.values():
            combined_tool = shape if combined_tool is None else BRepAlgoAPI_Fuse(combined_tool, shape).Shape()
        if combined_tool is None:
            # Every instance beyond index 0 was skipped (or the counts collapsed to 1): nothing new from this tool Feature; index 0 is already baked into
            # the target by the Feature itself.
            continue
        tool_op = BRepAlgoAPI_Cut(current, combined_tool) if is_cut else BRepAlgoAPI_Fuse(current, combined_tool)
        current = tool_op.Shape()
        note_operation(tool_op)

    assert target_id is not None and current is not None
    return target_id, current


def resolve_pattern(
    part: Part, feature: PatternFeature, excluded_feature_ids: frozenset[str] = frozenset()
) -> dict[str, dict[int, TopoDS_Shape]] | tuple[str, TopoDS_Shape]:
    """Fresh entry point for the router's create/update validation -
    computes `bodies` *as if `feature` weren't in `part.features` yet*
    (excludes its own id in addition to whatever the caller already
    excludes), matching every other resolver's self-exclusion convention
    in this codebase (`app.document.mirror.resolve_mirror`, `app.document.
    revolve.resolve_revolve`, ...).

    Phase 8 (§2.11): dispatches to `resolve_pattern_tool_feature_from_
    bodies` when `feature.tool_feature_id` is set, mirroring `app.document.
    mirror.resolve_mirror`'s own identical dispatch - see that function's
    own doc comment for why the differing return shape is never an issue
    for any of this function's own call sites."""
    all_excluded = excluded_feature_ids | {feature.id}
    bodies = compute_part_bodies(part, all_excluded)
    if feature.tool_feature_id is not None:
        return resolve_pattern_tool_feature_from_bodies(part, bodies, feature, all_excluded)
    return resolve_pattern_from_bodies(part, bodies, feature, all_excluded)


# Coarse (LOD) construction - `docs/lod-strategy/01-design.md` SS3: a
# `PatternFeature` without `merge == MergeMode.FUSE_INTO_ONE` (and without
# `tool_feature_id`) is already cheap - rigid-transform-only instance
# placement via `BRepBuilderAPI_Transform`, reused here completely
# unchanged (`_rectangular_instances`/`_circular_instances`,
# `resolve_pattern_from_bodies` itself). The expensive part is exclusively
# the sequential `BRepAlgoAPI_Fuse` chain `MergeMode.FUSE_INTO_ONE` (or a
# `tool_feature_id`) requires - the coarse builder below skips that chain
# entirely, unconditionally (regardless of `feature.merge`), returning
# every non-seed instance as its own disjoint solid instead of one fused
# result. This is a correct, if unmerged, real coarse pass - not a lossy
# approximation of shape.
#
# **Never persisted, never enters the Feature graph** - same invariant
# every other coarse builder in this codebase (`app.document.gear.
# coarse_gear_solid` et al) already honors; see this module's own real
# resolvers above for the construction this stands in for.


def resolve_pattern_coarse_from_bodies(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature: PatternFeature,
    excluded_feature_ids: frozenset[str],
) -> TopoDS_Shape:
    """The coarse stand-in for one `PatternFeature`: every non-seed
    instance, realized via the same rigid-transform placement the real
    construction uses, combined into one `TopoDS_Compound` of disjoint
    solids rather than fused together - `app.document.extrude.
    _register_solids`/`app.document.router._coarse_preview_response`
    (chunk 2's own convention for a multi-Body coarse Feature, e.g.
    `BevelPairFeature`/`GearChainFeature`) split that compound back into
    one Body per instance for the caller.

    Dispatches on `feature.tool_feature_id` exactly like `resolve_pattern`'s
    own top-level dispatch, but - unlike the real per-case resolvers
    (`resolve_pattern_from_bodies`/`resolve_pattern_tool_feature_from_
    bodies`) - a coarse caller never booleans anything into an existing
    target Body: even when `tool_feature_id` is set, this returns the
    realized-but-unfused tool copies alone (the target Body itself is left
    exactly as whatever earlier step in the walk already produced it,
    unmodified) - a coarse rendering frame has no need to also represent
    the boolean effect on the target, only to show where the pattern's own
    instances land, real-if-coarse. `app.document.router`'s `tier=coarse`
    mesh query and coarse-preview endpoint both call this (via `resolve_
    pattern_coarse`/`app.document.extrude.compute_part_bodies_coarse`),
    never anything that persists or registers against the Feature graph."""
    if feature.tool_feature_id is not None:
        solids = []
        for tool_feature_id in feature.all_tool_feature_ids:
            _target_id, tool_shape, _is_cut = _resolve_pattern_tool_shape_and_target(
                part, bodies, feature, excluded_feature_ids, tool_feature_id
            )
            if feature.pattern_type == PatternType.CIRCULAR:
                instances = _circular_instances(part, bodies, feature, tool_shape, tool_feature_id, excluded_feature_ids)
            else:
                instances = _rectangular_instances(part, bodies, feature, tool_shape, tool_feature_id, excluded_feature_ids)
            solids.extend(instances.values())
    else:
        per_source_instances = resolve_pattern_from_bodies(part, bodies, feature, excluded_feature_ids)
        solids = [shape for instances in per_source_instances.values() for shape in instances.values()]

    compound = TopoDS_Compound()
    builder = BRep_Builder()
    builder.MakeCompound(compound)
    for solid in solids:
        builder.Add(compound, solid)
    return compound


def resolve_pattern_coarse(
    part: Part, feature: PatternFeature, excluded_feature_ids: frozenset[str] = frozenset()
) -> TopoDS_Shape:
    """Fresh entry point for a not-yet-created `PatternFeature` payload
    (the coarse-preview endpoint) or for `tier=coarse` mesh serving -
    mirrors `resolve_pattern`'s own self-exclusion convention exactly."""
    all_excluded = excluded_feature_ids | {feature.id}
    bodies = compute_part_bodies(part, all_excluded)
    return resolve_pattern_coarse_from_bodies(part, bodies, feature, all_excluded)
