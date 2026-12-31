"""Generic dependency-graph topological sort used to drive Part recompute
(A1), plus the graph-building (`build_feature_graph`) and cascade-delete
(`transitive_dependents`) logic that walks it (B2) - deliberately has no
OCCT/pythonocc-core import anywhere in this file (only `app.document.models`,
which is itself OCCT-free) so all of it can be unit-tested without the real
OCCT environment.

Recompute used to be driven by `part.features`' list order directly (a
single flat fold - see the old app.document.extrude.compute_part_solid).
A1 replaces that with an explicit dependency graph over Feature ids
(edges built by `build_feature_graph` below) and a real topological sort
over it, so a Feature can depend on more than just "the Feature immediately
before it in the list" - e.g. an ExtrudeFeature's `target_body_ids` (A1's
multi-body identity) can name a body produced far earlier in the history.

Kahn's algorithm is used with one deliberate choice: among all nodes
currently ready to run, the one that appears earliest in the original
input order is picked first. For every part.features history that has no
"reach back past the immediately preceding Feature" edges (i.e. every
single-body scenario that existed before A1), this reduces to exactly the
original list order, satisfying A1's regression requirement by
construction rather than by coincidence.

B2 (`build_feature_graph`/`base_feature_id`, moved here from
app.document.extrude; `transitive_dependents`, new) reuses these same
`GraphNode`/edges for graph-aware cascade delete - deleting a Feature now
deletes exactly its real transitive dependents, not "everything after it
in the list" (see `transitive_dependents`'s own docstring)."""

from __future__ import annotations

import re
from collections.abc import Iterable
from dataclasses import dataclass

from app.document.models import (
    AxisRef,
    BevelGearFeature,
    BevelPairFeature,
    BooleanFeature,
    ChamferFeature,
    CreatePlaneFeature,
    CurveFeature,
    CurveType,
    DeleteBodyFeature,
    DeleteFaceFeature,
    ExtrudeFeature,
    ExtrudeType,
    FabricationFeature,
    Feature,
    FillSurfaceFeature,
    FilletFeature,
    GearChainFeature,
    GearFeature,
    KnitSurfaceFeature,
    LoftFeature,
    LoftMode,
    LoftSurfaceFeature,
    MergeFeature,
    MirrorFeature,
    MoveBodyFeature,
    MoveFaceFeature,
    OffsetSurfaceFeature,
    Part,
    PatternFeature,
    PlanarSurfaceFeature,
    PlanetaryGearFeature,
    PlaneRef,
    PlaneType,
    Produces,
    RackFeature,
    Sketch3DFeature,
    Sketch3DPartRef,
    SpringFeature,
    WrapFeature,
    WrapOutput,
    RevolveFeature,
    RevolveMode,
    RevolveSurfaceFeature,
    RuledSurfaceFeature,
    ScaleBodyFeature,
    ShellFeature,
    SketchFeature,
    SketchOrEdgeRef,
    SolidFromSurfacesFeature,
    SplitFeature,
    SurfaceFeature,
    SweepFeature,
    SweepMode,
    SweptSurfaceFeature,
    ThickenFeature,
)
from app.sketch.store import all_sketches


class CycleError(ValueError):
    """Raised when the graph has no valid topological order - a Feature
    (directly or transitively) depends on itself. Should not be reachable
    through the client-facing API today (a Feature can only ever reference
    ids that already exist by the time it is created), but recompute stays
    defensive against malformed/hand-crafted documents rather than
    recursing forever or silently dropping nodes."""


@dataclass(frozen=True)
class GraphNode:
    """One node in a Feature dependency graph. `depends_on` holds the ids
    of every node that must be processed before this one - duplicates and
    ids that don't correspond to any node in the graph are both tolerated
    (the latter simply never contributes an edge), so callers don't need
    to pre-filter."""

    id: str
    depends_on: tuple[str, ...] = ()


def topological_order(nodes: list[GraphNode]) -> list[str]:
    """Returns node ids in an order where every id appears after all of its
    `depends_on` ids - Kahn's algorithm, with ties among simultaneously
    "ready" nodes broken by original input order (see module docstring).

    Raises CycleError if no valid order exists. Dependency ids with no
    matching node are ignored (not an error) - only edges between two
    known nodes are ever enforced."""
    index_of_id = {node.id: i for i, node in enumerate(nodes)}
    known_ids = set(index_of_id)

    dependents: dict[str, list[str]] = {node.id: [] for node in nodes}
    remaining_dep_count: dict[str, int] = {}
    for node in nodes:
        deps = {dep for dep in node.depends_on if dep in known_ids and dep != node.id}
        remaining_dep_count[node.id] = len(deps)
        for dep in deps:
            dependents[dep].append(node.id)

    ready = sorted(
        (node.id for node in nodes if remaining_dep_count[node.id] == 0),
        key=lambda node_id: index_of_id[node_id],
    )

    order: list[str] = []
    while ready:
        ready.sort(key=lambda node_id: index_of_id[node_id])
        current = ready.pop(0)
        order.append(current)
        for dependent in dependents[current]:
            remaining_dep_count[dependent] -= 1
            if remaining_dep_count[dependent] == 0:
                ready.append(dependent)

    if len(order) != len(nodes):
        raise CycleError("Feature dependency graph has a cycle - no valid recompute order exists")

    return order


def base_feature_id(body_id: str) -> str:
    """The original creating ExtrudeFeature's id for `body_id` - strips the
    `#N` split-index suffix `app.document.extrude._register_solids` appends
    when a single operation produces more than one maximally-connected solid
    (a multi-profile Boss, or a Cut that severs a Body into disconnected
    pieces - see `_register_solids`'s own docstring). A plain, unsuffixed
    `body_id` (the common single-solid case) is returned unchanged.

    Used anywhere a composite Body id needs to be resolved back to "which
    Feature does this ultimately trace back to" - the merge-survivor
    tie-break in `app.document.extrude.compute_part_bodies`,
    `build_feature_graph`'s dependency edges below, and
    `app.document.router._validate_target_body_ids`, which all only care
    about the owning Feature, not the exact (possibly split) Body id.

    B2: moved here from app.document.extrude (which imports OCCT/pythonocc-
    core at module level for unrelated geometry-construction reasons) since
    this function - like `build_feature_graph` below - touches no OCCT API
    at all and B2's cascade-delete graph walk needs to unit-test it without
    a real OCCT environment, the same way `topological_order` already is."""
    return body_id.split("#", 1)[0]


def body_ids_for_feature_id(body_ids: Iterable[str], feature_id: str) -> list[str]:
    """Pattern/Mirror Phase 6 (`docs/pattern-mirror-scope.md` §2.8/§4): every
    entry of `body_ids` whose `base_feature_id` is `feature_id` - the exact
    one-line Feature-tree-entry-as-selection-source lookup the scope doc
    itself specifies (`{bid for bid in bodies if base_feature_id(bid) ==
    fid}`), generalized only to preserve `body_ids`' own iteration order (a
    bare set comprehension would not) since `app.document.mirror.resolve_
    mirror_from_bodies`/`app.document.pattern.resolve_pattern_from_bodies`
    need deterministic per-source ordering for their own Body registration.

    Works identically regardless of which body-producing Feature type
    `feature_id` names - an ExtrudeFeature/RevolveFeature/SweepFeature/
    ImportFeature that mints exactly one un-suffixed id, or a MirrorFeature/
    PatternFeature that may mint several `#N`-suffixed ones - no per-type
    branching needed, the whole point of `base_feature_id` already being
    generic. Returns an empty list (never raises) when `feature_id` doesn't
    currently produce any Body at all - callers raise their own structured
    `missing_reference`-shaped error for that, keeping this helper itself
    OCCT-free and side-effect-free like every other lookup in this module."""
    return [bid for bid in body_ids if base_feature_id(bid) == feature_id]


def resolve_feature_produces(feature: Feature, part: Part, *, _visited: frozenset[str] = frozenset()) -> Produces:
    """Bug fix (on-device feedback: "mirrored and patterned surfaces present
    in the build tree as bodies... they should present as surfaces like
    their parent surface"): `MirrorFeature.produces`/`PatternFeature.
    produces` are both hardcoded to `Produces.BODY`, regardless of whether
    their sources are solid- or surface-producing - this is the source-
    aware replacement every caller that used to read `feature.produces`
    directly for one of these two types should use instead (every other
    Feature type's own `.produces` is already correct as a bare static
    value, so this just passes those straight through unchanged).

    Resolves every one of `feature`'s sources (`source_body_ids` mapped
    through `base_feature_id` - the same "which Feature does this Body
    ultimately trace back to" lookup `_mirror_dependencies`/
    `_pattern_dependencies` already use - plus `source_feature_ids` and
    `tool_feature_id`, both already bare Feature ids) back to their own
    owning Feature and recurses on each (so a Mirror-of-a-Mirror-of-a-
    Surface, or a Pattern of one, still resolves through to `SURFACE`) -
    `Produces.SURFACE` only if *every* resolved source is itself `SURFACE`;
    `BODY` for a solid source, a mix of both, or no resolvable source at
    all (matches `_validate_mirror_source_body_ids`/`_validate_pattern_
    source_body_ids`'s own new uniformity check, which rejects a mixed
    solid+surface source set at creation time - see those functions' own
    doc comments - so "mixed" should never actually reach here for a
    Feature that was allowed to be created, this is just the same safe
    fallback as "no source" for a hypothetically malformed one).

    `_visited` is purely defensive - the create-time uniformity check plus
    `build_feature_graph`'s own cycle detection mean a real cycle should
    never reach this function, but this is also called from payload
    *validation* itself, before a new Feature has been added to `part`
    (and so before that graph check could catch anything involving it) -
    a `frozenset` (not a mutable set threaded by reference) so sibling
    branches of the same recursive call never see each other's visited
    ids, only each one's own ancestor chain."""
    if not isinstance(feature, (MirrorFeature, PatternFeature)):
        return feature.produces
    if feature.id in _visited:
        return Produces.BODY
    visited = _visited | {feature.id}

    source_ids: set[str] = {base_feature_id(bid) for bid in feature.source_body_ids}
    source_ids.update(feature.source_feature_ids)
    if feature.tool_feature_id is not None:
        source_ids.add(feature.tool_feature_id)
    source_ids.update(feature.extra_tool_feature_ids)

    resolved: set[Produces] = set()
    for source_id in source_ids:
        source_feature = part.get_feature(source_id)
        if source_feature is not None:
            resolved.add(resolve_feature_produces(source_feature, part, _visited=visited))

    return Produces.SURFACE if resolved == {Produces.SURFACE} else Produces.BODY


def tool_feature_qualifies(feature: Feature | None) -> bool:
    """Pattern/Mirror Phase 8 (`docs/pattern-mirror-scope.md` §2.11/§4):
    whether `feature` is an eligible `tool_feature_id` target - an Extrude/
    Revolve/Sweep Feature in Cut mode, or Boss mode with a non-empty
    `target_body_ids`. A targetless Boss has no "shared target" problem at
    all (Option A's ordinary `source_body_ids`/`source_feature_ids` path
    already copies it correctly as an independent Body - see §2.11's own
    scope-boundary note), so it's deliberately excluded here even though
    it's a perfectly valid Extrude/Revolve/Sweep Feature in every other
    sense. Fillet/Chamfer (no standalone tool shape - §2.11's own reasoning
    for why they stay out of this phase) and every non-body-producing
    Feature type simply fall through to `False`.

    Pure model-level check, no `bodies` accumulator needed - unlike
    `app.document.extrude.resolve_feature_tool_shape`'s own geometry
    resolution, this only inspects `feature`'s own persisted fields, so
    both `app.document.router._validate_tool_feature_id`'s eager check and
    `app.document.mirror`/`pattern`'s own recompute-time re-check (the same
    "validate eagerly, tolerate drift at recompute" split every other
    reference kind in this codebase already uses) can share this one
    implementation. `None` (a `tool_feature_id` that doesn't currently
    resolve to any Feature at all) is tolerated, returning `False` rather
    than raising - callers already raise their own structured
    `invalid_tool_feature_ref` for that."""
    if isinstance(feature, ExtrudeFeature):
        return feature.extrude_type == ExtrudeType.CUT or bool(feature.target_body_ids)
    if isinstance(feature, RevolveFeature):
        return feature.mode == RevolveMode.CUT or bool(feature.target_body_ids)
    if isinstance(feature, SweepFeature):
        return feature.mode == SweepMode.CUT or bool(feature.target_body_ids)
    if isinstance(feature, LoftFeature):
        return feature.mode == LoftMode.CUT or bool(feature.target_body_ids)
    if isinstance(feature, WrapFeature):
        return feature.output in (WrapOutput.RAISE, WrapOutput.ENGRAVE)
    return False


def excluded_feature_ids_after(part: Part, feature_id: str) -> frozenset[str]:
    """The `excluded_feature_ids` set to pass to `compute_part_bodies`/any
    resolver taking one, when resolving an already-persisted Feature's own
    live geometry against the causally-consistent snapshot of the Part as
    it stood right after that Feature was added - every Feature id that
    comes *after* `feature_id` in `part.features`' own list order (append-
    only, creation order - see `Part`'s own docstring: a Feature can only
    be edited/deleted while it is the last one). Empty if `feature_id`
    isn't found or is already last - nothing to exclude.

    Two call sites: `app.document.router`'s own `_create_plane_feature_
    response`/`_sketch_has_lost_reference` (an already-persisted Plane's
    `origin`/`normal`, and a Sketch's `external_references`, re-resolved on
    every `GET .../features` call - a display/refresh-time bug found via
    on-device feedback), and `app.document.pattern`/`mirror`'s own
    `resolve_pattern_tool_feature_from_bodies`/`resolve_mirror_tool_
    feature_from_bodies` (Phase 8's `tool_feature_id` mode - re-deriving an
    *upstream* Feature's own standalone tool shape from a *later* Pattern/
    Mirror Feature's own position in the walk, a second bug of the
    identical class found while root-causing an on-device "pattern
    produced a stray cut in the wrong place" report).

    Bug fix (both instances): `compute_part_bodies(part)` alone (no
    exclusions) always computes the Part's *final*, fully-built state - the
    wrong snapshot to resolve a stored `SubShapeRef`/face-index against for
    a Feature that isn't the last one in the Part. A raw OCCT face/edge/
    vertex index (see `SubShapeRef`'s own docstring - `topexp.MapShapes`'s
    own enumeration order over a *specific* shape) is only stable when
    resolved against the same shape it was captured against; it is not a
    persistent label attached to "the same" face forever. A *later*
    Boolean (a Cut/Boss into the same Body a Plane is anchored to, that a
    Sketch's own external reference points at, or - Phase 8's own new case
    - that a `tool_feature_id`-referenced upstream Cut/Boss itself already
    modified before the referencing Pattern/Mirror re-derives its own
    pre-boolean tool shape) can restructure that Body's own B-rep graph
    enough that the identical index now lands on a genuinely different
    face/edge/vertex, even though the stored reference itself never
    changed.

    Deliberately list-position-based, not graph-dependency-based. A first
    attempt at the router.py fix used `transitive_dependents` (B2's own
    cascade-delete graph query) instead - wrong, and caught only by writing
    a real reproduction against the exact reported scenario before
    trusting it: `transitive_dependents` only catches Features that
    *explicitly reference* `feature_id` by id. It missed the actual
    reported case entirely - a later Cut that modifies the *same Body* a
    Plane is anchored to, with no dependency edge between the Cut and the
    Plane at all, since the Cut's own `target_body_ids` references the Body
    directly, never the Plane. List position is always a superset of graph
    dependents (nothing can depend on a Feature that doesn't exist yet, so
    every transitive dependent necessarily comes later in the list too) -
    excluding "everything after" is safe (a Feature's own dependencies
    always come before it in the list, so this can never accidentally
    exclude something it needs) and correctly covers coincidental same-Body
    siblings that graph dependents alone cannot.

    The Feature's own *actual* geometry construction (inside `compute_part_
    bodies`'s own topological walk - e.g. a Cut's own tool solid resolving
    the Plane/Sketch it depends on, *at that Feature's own turn in the
    walk*) never has this problem: it naturally only ever sees `bodies_so_
    far` as of itself, i.e. exactly this same exclusion, since anything
    downstream of it hasn't run yet at that point. Phase 8's `tool_feature_
    id` mode is the one place that *deliberately* re-derives an earlier
    Feature's own construction from a later point in the walk (to get an
    independent, transformable copy of its tool shape) - which is exactly
    why it needs this same causally-consistent snapshot threaded back in
    explicitly, rather than inheriting whatever `bodies` its own caller
    happens to be sitting on."""
    ids = [f.id for f in part.features]
    try:
        index = ids.index(feature_id)
    except ValueError:
        return frozenset()
    return frozenset(ids[index + 1 :])


def sketch_feature_id_for_sketch(part: Part, sketch_id: str) -> str | None:
    """C2: resolves a `SketchEntityRef.sketch_id` (an `app.sketch.models.
    Sketch` id) back to the `SketchFeature` id that wraps it in `part` - the
    two are different ids (a Feature's own id vs. the Sketch it wraps, see
    `SketchFeature`'s own docstring), so a `CreatePlaneFeature`'s
    `NORMAL_TO_LINE_AT_POINT` dependency edge (below) can't just reuse
    `sketch_id` directly the way an ExtrudeFeature's `sketch_feature_id`
    already is a Feature id. Returns None (never raises) if no such
    SketchFeature exists - `build_feature_graph`'s caller already tolerates
    unresolvable dependency ids, same as `target_body_ids` entries that
    don't resolve to a real ExtrudeFeature.

    C3: public (no leading underscore) since `app.document.create_plane.
    basis_for_sketch` now also needs it, to find a Sketch's owning
    SketchFeature (and so its `plane_feature_id`, if any) starting from just
    a bare `Sketch` - the same lookup this module's own `build_feature_graph`
    already needed for a `NORMAL_TO_LINE_AT_POINT` CreatePlaneFeature's
    dependency edge."""
    for feature in part.features:
        if isinstance(feature, SketchFeature) and feature.sketch_id == sketch_id:
            return feature.id
    return None


def points_referenced_by_features(sketch_id: str) -> set[str]:
    """The ids of the Points of Sketch `sketch_id` that a Part feature or a Mate of the current document refers to (a Loft's `reference_point` /
    `alignment_point`, a Create Plane's or a Mate's `PointRef.sketch_point_ref`...): such a Point can't be absorbed by a Point merge (a mate left naming
    an absorbed Point would no longer resolve; found in O2's review, fixed in O4, docs/origin-scope.md section 14). The sketch layer can't see features (it never imports
    `app.document`), so its router asks here.

    Walks every Part's features and mates generically - any `SketchEntityRef` with `entity_type == POINT` and this `sketch_id`, at any depth of dataclass / list / tuple /
    dict - rather than naming Loft and Create Plane, so a future feature that holds a Sketch Point is covered without touching this. A standalone Sketch
    (no document) gets the empty set."""
    from app.sketch.models import SketchEntityType

    return sketch_ids_referenced_by_features(sketch_id, SketchEntityType.POINT)


def sketch_ids_referenced_by_features(sketch_id: str, entity_type=None) -> set[str]:
    """The ids of the entities (or, with `entity_type`, only those of that type) of Sketch `sketch_id` that a Part feature of the current document
    refers to through a `SketchEntityRef` at any depth, or a Mate does (its axis can be a Sketch Line, its point a Sketch Point). Used for a
    world axis Line (docs/origin-scope.md 5.1): a Revolve about it, or a mate on it, keeps it when its axis stops being parallel to the plane.
    `points_referenced_by_features` is the Points' case (Point merge). A standalone Sketch (no document) gets the empty set."""
    from dataclasses import fields, is_dataclass

    from app.document.store import get_document
    from app.sketch.models import SketchEntityRef

    found: set[str] = set()

    def walk(value: object) -> None:
        if isinstance(value, SketchEntityRef):
            if value.sketch_id == sketch_id and (entity_type is None or value.entity_type == entity_type):
                found.add(value.entity_id)
        elif is_dataclass(value) and not isinstance(value, type):
            for f in fields(value):
                walk(getattr(value, f.name))
        elif isinstance(value, (list, tuple, set, frozenset)):
            for item in value:
                walk(item)
        elif isinstance(value, dict):
            for item in value.values():
                walk(item)

    for part in get_document().parts.values():
        walk(part.features)
        walk(part.mates)  # a mate's axis can be a Sketch Line (`AxisRef.sketch_line_ref`), its point a Sketch Point (`PointRef.sketch_point_ref`)
    return found


def _sketch_or_edge_ref_dependency(part: Part, ref: SketchOrEdgeRef) -> str | None:
    """On-device feedback ("surface tools should support edges, curves...
    as well as sketch lines"): the Feature id one `SketchOrEdgeRef` entry
    (a `path_refs`/`guide_curve_refs` entry) depends on - `ref.sketch_
    entity_ref`'s own owning SketchFeature (`sketch_feature_id_for_sketch`,
    unchanged from every pre-existing call site's own behaviour), or `ref.
    edge_ref`'s own owning Body Feature (`base_feature_id`, the same helper
    every `target_body_ids` entry already resolves through), or (Curve
    features) `ref.curve_feature_id` directly - a Curve feature is itself a
    node in this graph, so no further lookup is needed. Whichever of the
    three is set. Returns `None` (never raises) if it doesn't resolve, same
    tolerance every other reference kind in this module already has."""
    if ref.edge_ref is not None:
        return base_feature_id(ref.edge_ref.body_id)
    if ref.curve_feature_id is not None:
        return ref.curve_feature_id
    if ref.sketch_3d_ref is not None:
        return ref.sketch_3d_ref.feature_id
    assert ref.sketch_entity_ref is not None
    return sketch_feature_id_for_sketch(part, ref.sketch_entity_ref.sketch_id)


def _sketch_external_reference_dependencies(feature: SketchFeature) -> tuple[str, ...]:
    """Sketcher-roadmap Phase 4.3 v1: a `SketchFeature` also depends on the
    owning ExtrudeFeature(s) of every Body its Sketch's own
    `external_references` names (see `app.sketch.models.Sketch.
    external_references`'s own doc comment) - without this, cascade-
    deleting the Feature that created a Body a Sketch dimensions off of
    would leave the Sketch's external reference dangling instead of
    flagging/handling it via `has_lost_reference`, the same "everything
    that references something must depend on it" rule every other branch
    here already follows.

    Looked up via `all_sketches()` (not `get_sketch_or_404`, which raises)
    since a `SketchFeature.sketch_id` that doesn't resolve to a real Sketch
    is tolerated everywhere else in this module too - `topological_order`/
    `transitive_dependents` already ignore any dependency id that doesn't
    correspond to a real node, so simply contributing no extra edges here
    is consistent with that, not a special case."""
    sketch = all_sketches().get(feature.sketch_id)
    if sketch is None:
        return ()
    found = {base_feature_id(ref.body_id) for ref in sketch.external_references.values()}
    # Plan part C: a projected body edge depends on the Body's Feature, as a vertex reference does. A copy of another Sketch's entities does NOT depend
    # on that Sketch (owner, 2026-11-19): deleting the source keeps the copies where they are, flagged as lost references (`source_sketch_missing`),
    # instead of cascading the delete into this Sketch.
    for curve in sketch.external_curves.values():
        if curve.source == "body_edge":
            found.add(base_feature_id(curve.body_id))
    return tuple(found)


def _sketch_origin_dependencies(part: Part, feature: SketchFeature) -> tuple[str, ...]:
    """A Sketch whose origin names a Body vertex / circular edge depends on the Feature that made that Body; one whose origin is a Sketch Point depends on the
    SketchFeature wrapping that Sketch (so deleting either takes this Sketch's origin with it instead of leaving it dangling, the rule every reference kind
    here follows). Ids that do not resolve are skipped, as everywhere in this module."""
    origin = feature.origin
    if origin is None:
        return ()
    found: list[str] = []
    if origin.circle_centre_ref is not None:
        found.append(base_feature_id(origin.circle_centre_ref.body_id))
    if origin.point_ref is not None:
        if origin.point_ref.vertex_ref is not None:
            found.append(base_feature_id(origin.point_ref.vertex_ref.body_id))
        if origin.point_ref.sketch_point_ref is not None:
            owner = sketch_feature_id_for_sketch(part, origin.point_ref.sketch_point_ref.sketch_id)
            if owner is not None and owner != feature.id:
                found.append(owner)
        if origin.point_ref.sketch_3d_ref is not None:
            found.append(origin.point_ref.sketch_3d_ref.feature_id)
    return tuple(found)


def _sketch_alignment_dependencies(part: Part, feature: SketchFeature) -> tuple[str, ...]:
    """A Sketch aligned to a Body edge depends on the Feature that made that Body; one aligned to a Sketch Line depends on the SketchFeature wrapping that Sketch
    (the same rule as its origin: deleting either takes the alignment with it instead of leaving it dangling)."""
    ref = feature.x_axis_ref
    if ref is None:
        return ()
    found: list[str] = []
    if ref.edge_ref is not None:
        found.append(base_feature_id(ref.edge_ref.body_id))
    if ref.sketch_entity_ref is not None:
        owner = sketch_feature_id_for_sketch(part, ref.sketch_entity_ref.sketch_id)
        if owner is not None and owner != feature.id:
            found.append(owner)
    return tuple(found)


def build_feature_graph(part: Part) -> list[GraphNode]:
    """The dependency edges recompute is driven by (A1) - every
    ExtrudeFeature depends on the SketchFeature it extrudes plus every Body
    it names in `target_body_ids`. A Body's id is always derived from the
    id of the ExtrudeFeature that created it (see `base_feature_id`), so a
    `target_body_ids` entry always resolves to a real Feature id once split
    suffixes are stripped - no separate Feature<->Body lookup table is
    needed to build these edges, the graph is entirely over `part.features`
    ids.

    C3: a `SketchFeature` anchored to a custom plane (`plane_feature_id` set
    - see its own docstring) depends on that `CreatePlaneFeature` too - a
    fixed-plane Sketch (the common case, `plane_feature_id` is None) still
    has no dependencies of its own.

    Feature ids that don't resolve to anything (already invalid input,
    rejected at creation time - see
    app.document.router._validate_target_body_ids) are simply ignored by
    `topological_order`/`transitive_dependents` rather than raising here.

    C2/C3/C4: a `CreatePlaneFeature` depends on whatever it references too -
    the owning ExtrudeFeature(s) of any Body face/edge/vertex it names, or
    the SketchFeature wrapping any Sketch entity it names (see
    `_create_plane_dependencies` for the full per-`plane_type` breakdown) -
    without this, cascade-deleting the Feature a Plane references would
    silently leave it dangling instead of taking it down too, the exact
    "everything after it in the list" bug class B2 fixed for Boss/Cut's
    `target_body_ids`, just for a new reference kind.

    Prompt D: a `FilletFeature` depends on the owning ExtrudeFeature(s) of
    every `edge_refs` entry's `body_id` (deduplicated via a `set` - by
    construction they should all be the same Body, see
    `app.document.fillet._mixed_body_selection`, but this tolerates an
    already-invalid/hand-crafted Feature the same defensive way
    `topological_order`/`transitive_dependents` already tolerate any
    unresolvable dependency id). Deleting the Extrude that created a Body a
    Fillet modifies must cascade-delete the Fillet too - it would otherwise
    be left trying to modify a Body that no longer exists.

    Prompt E: `ChamferFeature` gets the identical dependency rule, one
    branch down - see `app.document.chamfer._mixed_body_selection`.

    Prompt F: a `RevolveFeature` depends on the SketchFeature wrapping its
    Profile's Sketch (`sketch_feature_id`, same as `ExtrudeFeature`) *and*,
    separately, the SketchFeature wrapping its `axis_ref`'s Sketch - the two
    are not required to be the same Sketch (confirmed explicitly - see
    `RevolveFeature`'s own docstring), so both edges are added, deduplicated
    via a `set` in case they do happen to coincide (e.g. the axis is one of
    the Profile's own entities). Also depends on every `target_body_ids`
    entry for Cut mode, identical to `ExtrudeFeature`.

    A `SweepFeature` gets the same treatment, generalized: it depends on the
    Profile's own SketchFeature plus the SketchFeature wrapping *every*
    distinct Sketch named across its `path_refs` (each entry may name a
    different Sketch - see `SweepFeature`'s own docstring), not just one
    axis Sketch - see `_sweep_dependencies`.

    Pattern/Mirror Phase 1: a `MirrorFeature` depends on the owning
    ExtrudeFeature(s) of every `source_body_ids` entry (same
    `base_feature_id`-deduplicated-via-`set` treatment as Fillet/Chamfer's
    `edge_refs`) plus whatever `mirror_plane` itself depends on (see
    `_plane_ref_dependency` - already shared with `CreatePlaneFeature`
    above, since `PlaneRef` is reused verbatim). Deleting the Extrude that
    created a mirrored Body, or the Plane/face-owning Feature a Mirror
    reflects across, must cascade-delete the Mirror too - identical
    reasoning to every other reference kind in this function.

    Pattern/Mirror Phase 2: a `PatternFeature` gets the identical treatment
    as `MirrorFeature`, generalized to two direction references instead of
    one plane reference - depends on the owning Feature of its (single,
    Phase 2) `source_body_ids` entry, plus whatever `direction_1`/
    `direction_2` each depend on (see `_pattern_direction_dependency`: a
    Body edge depends on that edge's owning Feature, a Sketch Line depends
    on its owning SketchFeature, a fixed world axis depends on nothing).

    Boolean family, first entry (Merge): a `MergeFeature` depends on the
    owning Feature of every `body_ids` entry (`base_feature_id`-deduplicated
    via a `set`, identical to Fillet/Chamfer's own `edge_refs` treatment
    above) - deleting the Extrude/Revolve/etc. that created a Body a Merge
    fuses must cascade-delete the Merge too, same reasoning as every other
    reference kind in this function.

    Boolean family, Subtract/Common: a `BooleanFeature` depends on the
    owning Feature of every `target_body_ids` AND `tool_body_ids` entry
    (same `base_feature_id`-deduplicated-via-`set` treatment as Merge's own
    `body_ids` just above) - deleting the Extrude/Revolve/etc. that created
    either a target or a tool Body must cascade-delete the Boolean too.

    Boolean family, fourth/last entry: a `SplitFeature` depends on the
    owning Feature of `target_body_id` (`base_feature_id`-mapped, identical
    treatment to every other Body-id reference above) plus whatever `tool`
    itself depends on - `_plane_ref_dependency` for a `plane_ref` tool
    (already shared by `CreatePlaneFeature`/`MirrorFeature`), the
    referenced `SurfaceFeature`'s own id directly (already a bare Feature
    id, no `base_feature_id` mapping needed, mirroring `plane_feature_id`'s
    own identical treatment in `_plane_ref_dependency`) for a `surface_
    feature_id` tool, or `sketch_line_ref`'s own owning `SketchFeature`
    (`sketch_feature_id_for_sketch`, mirroring `_revolve_dependencies`'s
    identical `axis_ref` treatment) for a raw-sketch-curve tool - see
    `_split_dependencies`.

    Pattern/Mirror Phase 8: a `MirrorFeature`/`PatternFeature` with `tool_
    feature_id` set depends on that Feature directly (already a bare
    Feature id, no `base_feature_id` mapping needed, mirroring `source_
    feature_ids`' own identical treatment) - deleting the referenced Cut/
    Boss must cascade-delete the Mirror/Pattern too, same reasoning as
    every other reference kind here.

    B2: also the graph cascade delete walks (see `transitive_dependents`)
    - moved here from app.document.extrude alongside `base_feature_id` for
    the same OCCT-free-testability reason (see that function's docstring)."""
    nodes = []
    for feature in part.features:
        depends_on: tuple[str, ...] = ()
        if isinstance(feature, SketchFeature):
            depends_on = (
                ((feature.plane_feature_id,) if feature.plane_feature_id else ())
                + _sketch_external_reference_dependencies(feature)
                + _sketch_origin_dependencies(part, feature)
                + _sketch_alignment_dependencies(part, feature)
            )
        elif isinstance(feature, ExtrudeFeature):
            depends_on = (
                feature.sketch_feature_id,
                *(base_feature_id(tid) for tid in feature.target_body_ids),
            )
            direction_dep = _axis_dependency(part, feature.direction_ref)
            end_dep = _plane_ref_dependency(feature.end_ref) if feature.end_ref is not None else None
            for dependency in (direction_dep, end_dep):
                if dependency is not None and dependency not in depends_on:
                    depends_on = (*depends_on, dependency)
        elif isinstance(feature, CreatePlaneFeature):
            depends_on = _create_plane_dependencies(part, feature)
        elif isinstance(feature, CurveFeature):
            depends_on = _curve_dependencies(part, feature)
        elif isinstance(feature, Sketch3DFeature):
            depends_on = _sketch_3d_dependencies(feature)
        elif isinstance(feature, FillSurfaceFeature):
            depends_on = _fill_surface_dependencies(part, feature)
        elif isinstance(feature, FilletFeature):
            depends_on = tuple({base_feature_id(ref.body_id) for ref in feature.edge_refs})
        elif isinstance(feature, ChamferFeature):
            depends_on = tuple({base_feature_id(ref.body_id) for ref in feature.edge_refs})
        elif isinstance(feature, ShellFeature):
            # Modifies exactly one Body in place - its own `body_id` (every
            # `faces_to_remove` entry must share it, but include theirs too
            # so a malformed payload can never hide a real dependency).
            depends_on = tuple(
                {base_feature_id(feature.body_id)}
                | {base_feature_id(ref.body_id) for ref in feature.faces_to_remove}
            )
        elif isinstance(feature, RevolveFeature):
            depends_on = _revolve_dependencies(part, feature)
        elif isinstance(feature, SweepFeature):
            depends_on = _sweep_dependencies(part, feature)
        elif isinstance(feature, SurfaceFeature):
            depends_on = _surface_dependencies(part, feature)
        elif isinstance(feature, PlanarSurfaceFeature):
            # Phase 1 surfacing package: the simplest of the five new
            # dependency edges this package adds - just the backing
            # SketchFeature, no target_body_ids/direction_ref (a
            # PlanarSurfaceFeature has neither - see its own docstring).
            depends_on = (feature.sketch_feature_id,)
        elif isinstance(feature, RevolveSurfaceFeature):
            depends_on = _revolve_surface_dependencies(part, feature)
        elif isinstance(feature, SweptSurfaceFeature):
            depends_on = _swept_surface_dependencies(part, feature)
        elif isinstance(feature, LoftSurfaceFeature):
            depends_on = _loft_surface_dependencies(part, feature)
        elif isinstance(feature, RuledSurfaceFeature):
            depends_on = _ruled_surface_dependencies(part, feature)
        elif isinstance(feature, ThickenFeature):
            # Phase 2 surfacing package: a bare Feature id, no base_
            # feature_id mapping needed - mirrors SplitFeature.tool.
            # surface_feature_id's own identical treatment in
            # _split_dependencies.
            depends_on = (feature.surface_feature_id,)
        elif isinstance(feature, KnitSurfaceFeature):
            depends_on = tuple(feature.surface_feature_ids)
        elif isinstance(feature, SolidFromSurfacesFeature):
            depends_on = tuple(feature.surface_feature_ids)
        elif isinstance(feature, OffsetSurfaceFeature):
            depends_on = _offset_surface_dependencies(feature)
        elif isinstance(feature, MirrorFeature):
            depends_on = _mirror_dependencies(feature)
        elif isinstance(feature, MergeFeature):
            depends_on = tuple({base_feature_id(bid) for bid in feature.body_ids})
        elif isinstance(feature, BooleanFeature):
            depends_on = tuple(
                {base_feature_id(bid) for bid in (*feature.target_body_ids, *feature.tool_body_ids)}
            )
        elif isinstance(feature, DeleteBodyFeature):
            # Direct Editing family: identical `body_ids`-derived treatment
            # to MergeFeature just above - deleting the Extrude/Revolve/etc.
            # that created a Body a DeleteBodyFeature removes must cascade-
            # delete the DeleteBodyFeature too, same reasoning as every
            # other reference kind in this function.
            depends_on = tuple(
                {base_feature_id(bid) for bid in feature.body_ids} | _split_piece_dependencies(part, feature)
            )
        elif isinstance(feature, ScaleBodyFeature):
            # Direct Editing family, second entry: a `ScaleBodyFeature`
            # modifies exactly one Body in place (Fillet/Chamfer's own
            # single-Body-derived-dependency treatment, just via a single
            # `body_id` field rather than a list of refs to dedupe).
            depends_on = (base_feature_id(feature.body_id),)
        elif isinstance(feature, MoveBodyFeature):
            # Direct Editing family, third entry ("Move/Copy Body"): the
            # owning Feature of `body_id` (identical single-Body treatment
            # to ScaleBodyFeature just above), plus whatever `rotation_axis`
            # itself depends on (`_axis_dependency`, shared by every
            # `AxisRef` field), deduplicated via a `set` in case they
            # happen to coincide.
            deps = {base_feature_id(feature.body_id)}
            axis_dep = _axis_dependency(part, feature.rotation_axis)
            if axis_dep is not None:
                deps.add(axis_dep)
            depends_on = tuple(deps)
        elif isinstance(feature, DeleteFaceFeature):
            # Direct Editing family, fourth entry, V2: the owning Feature
            # of every `face_refs` entry's own `body_id` - mirrors
            # FilletFeature/ChamferFeature's own `edge_refs` treatment
            # (in practice always exactly one distinct id, since every
            # entry must share the same Body, but computed the identical
            # way regardless).
            depends_on = tuple({base_feature_id(ref.body_id) for ref in feature.face_refs})
        elif isinstance(feature, MoveFaceFeature):
            # Direct Editing family, fifth/last entry, V2: the owning
            # Feature of every `face_refs` entry's own `body_id` (mirrors
            # FilletFeature/ChamferFeature's own `edge_refs` treatment
            # just above - in practice always exactly one distinct id,
            # since every entry must share the same Body, but computed the
            # identical way regardless), plus whatever `direction_ref`
            # itself depends on (`_axis_dependency`, shared by every
            # `AxisRef` field), deduplicated via a `set` in case they coincide.
            deps = {base_feature_id(ref.body_id) for ref in feature.face_refs}
            direction_dep = _axis_dependency(part, feature.direction_ref)
            if direction_dep is not None:
                deps.add(direction_dep)
            depends_on = tuple(deps)
        elif isinstance(feature, SplitFeature):
            depends_on = _split_dependencies(part, feature)
        elif isinstance(feature, PatternFeature):
            depends_on = _pattern_dependencies(part, feature)
        elif isinstance(feature, GearFeature):
            depends_on = _gear_dependencies(feature)
        elif isinstance(feature, RackFeature):
            depends_on = _rack_dependencies(feature)
        elif isinstance(feature, SpringFeature):
            depends_on = _plane_ref_only_dependencies(feature.plane_ref)
        elif isinstance(feature, FabricationFeature):
            depends_on = tuple(_fabrication_dependencies(part, feature))
        elif isinstance(feature, WrapFeature):
            depends_on = tuple({feature.sketch_feature_id, base_feature_id(feature.face_ref.body_id)})
        elif isinstance(feature, BevelGearFeature):
            depends_on = _bevel_gear_dependencies(feature)
        elif isinstance(feature, LoftFeature):
            depends_on = _loft_dependencies(part, feature)
        elif isinstance(feature, GearChainFeature):
            depends_on = _plane_ref_only_dependencies(feature.plane_ref)
        elif isinstance(feature, PlanetaryGearFeature):
            depends_on = _plane_ref_only_dependencies(feature.plane_ref)
        elif isinstance(feature, BevelPairFeature):
            depends_on = _plane_ref_only_dependencies(feature.plane_ref)
        nodes.append(GraphNode(id=feature.id, depends_on=depends_on))
    return nodes


def _fabrication_dependencies(part: Part, feature: FabricationFeature) -> set[str]:
    """The sketches it is taken from, and the Features whose Bodies have the edges it runs along."""
    found: set[str | None] = {source.sketch_feature_id for source in feature.state.sources}
    # The lines of one sketch are looked up once: a frame can name hundreds.
    lines = [source.line for source in feature.state.sources if source.line is not None]
    found.update(sketch_feature_id_for_sketch(part, i) for i in {r.sketch_entity_ref.sketch_id for r in lines if r.sketch_entity_ref is not None})
    found.update(_sketch_or_edge_ref_dependency(part, ref) for ref in lines if ref.sketch_entity_ref is None)
    return found - {None}


def _revolve_dependencies(part: Part, feature: RevolveFeature) -> tuple[str, ...]:
    """Prompt F: `build_feature_graph`'s `RevolveFeature` dependency-edge
    logic, split out to keep `build_feature_graph` itself's per-type
    dispatch readable - the Profile's own SketchFeature, whatever `axis`
    depends on (`_axis_dependency`: a Sketch Line's own SketchFeature, possibly
    a different Sketch - see `RevolveFeature`'s own docstring for why
    cross-Sketch is allowed - an edge's or face's Body, or nothing for an
    Origin axis), and every `target_body_ids`
    entry's owning Feature for Cut mode, deduplicated via a `set`."""
    deps: set[str] = {feature.sketch_feature_id}
    axis_dep = _axis_dependency(part, feature.axis)
    if axis_dep is not None:
        deps.add(axis_dep)
    deps.update(base_feature_id(tid) for tid in feature.target_body_ids)
    return tuple(deps)


def _sweep_dependencies(part: Part, feature: SweepFeature) -> tuple[str, ...]:
    """`build_feature_graph`'s `SweepFeature` dependency-edge logic, split
    out to keep `build_feature_graph` itself's per-type dispatch readable -
    mirrors `_revolve_dependencies` exactly, generalized from one axis_ref
    Sketch to every distinct Sketch named across `path_refs` (each entry
    may name a different Sketch - see `SweepFeature`'s own docstring for
    why cross-Sketch path segments are allowed): the Profile's own
    SketchFeature, every `path_refs` entry's own owning SketchFeature, and
    every `target_body_ids` entry's owning Feature for Cut mode, all
    deduplicated via a `set`."""
    deps: set[str] = {feature.sketch_feature_id}
    for ref in feature.path_refs:
        dep = _sketch_or_edge_ref_dependency(part, ref)
        if dep is not None:
            deps.add(dep)
    deps.update(base_feature_id(tid) for tid in feature.target_body_ids)
    return tuple(deps)


def _surface_dependencies(part: Part, feature: SurfaceFeature) -> tuple[str, ...]:
    """`build_feature_graph`'s `SurfaceFeature` dependency-edge logic -
    depends on `sketch_feature_id` (the same single-Sketch dependency
    `ExtrudeFeature` has, no `target_body_ids` since a Surface never has
    one - see its own docstring) plus whatever `direction_ref` itself
    depends on, via the same `_axis_dependency` helper every `AxisRef`
    field uses. Deleting the Sketch a Surface
    extrudes, or the Feature its `direction_ref` names, must cascade-delete
    the Surface too - identical reasoning to every other reference kind in
    this function."""
    deps: set[str] = {feature.sketch_feature_id}
    direction_dep = _axis_dependency(part, feature.direction_ref)
    if direction_dep is not None:
        deps.add(direction_dep)
    return tuple(deps)


def _revolve_surface_dependencies(part: Part, feature: RevolveSurfaceFeature) -> tuple[str, ...]:
    """Phase 1 surfacing package: `build_feature_graph`'s `RevolveSurface
    Feature` dependency-edge logic - mirrors `_revolve_dependencies`
    exactly, minus the `target_body_ids` line (a standalone-only Feature,
    no Boss/Cut - see its own docstring): the Profile's own SketchFeature
    plus whatever `axis` depends on (`_axis_dependency`, as for
    `RevolveFeature.axis`)."""
    deps: set[str] = {feature.sketch_feature_id}
    axis_dep = _axis_dependency(part, feature.axis)
    if axis_dep is not None:
        deps.add(axis_dep)
    return tuple(deps)


def _swept_surface_dependencies(part: Part, feature: SweptSurfaceFeature) -> tuple[str, ...]:
    """Phase 1 surfacing package: `build_feature_graph`'s `SweptSurface
    Feature` dependency-edge logic - mirrors `_sweep_dependencies` exactly,
    minus the `target_body_ids` line: the Profile's own SketchFeature plus
    every distinct Sketch named across `path_refs`."""
    deps: set[str] = {feature.sketch_feature_id}
    for ref in feature.path_refs:
        dep = _sketch_or_edge_ref_dependency(part, ref)
        if dep is not None:
            deps.add(dep)
    return tuple(deps)


def _loft_surface_dependencies(part: Part, feature: LoftSurfaceFeature) -> tuple[str, ...]:
    """Phase 1 surfacing package: `build_feature_graph`'s `LoftSurface
    Feature` dependency-edge logic - mirrors `_loft_dependencies` exactly,
    minus the `target_body_ids` line: every distinct Sketch named across
    `sections` plus every distinct Sketch named across `guide_curves`."""
    deps: set[str] = set()
    for section in feature.sections:
        sketch_feature_id = section.sketch_feature_id
        if part.get_feature(sketch_feature_id) is not None:
            deps.add(sketch_feature_id)
    for ref in (ref for guide in feature.guide_curves for ref in guide):
        guide_dep = _sketch_or_edge_ref_dependency(part, ref)
        if guide_dep is not None:
            deps.add(guide_dep)
    return tuple(deps)


def _ruled_surface_dependencies(part: Part, feature: RuledSurfaceFeature) -> tuple[str, ...]:
    """Phase 1 surfacing package: `build_feature_graph`'s `RuledSurface
    Feature` dependency-edge logic - the owning SketchFeature of each of the
    (exactly 2, enforced by the router) `sections` entries, same treatment
    `_loft_surface_dependencies` gives `LoftSurfaceFeature.sections`."""
    deps: set[str] = set()
    for section in feature.sections:
        sketch_feature_id = section.sketch_feature_id
        if part.get_feature(sketch_feature_id) is not None:
            deps.add(sketch_feature_id)
    return tuple(deps)


def _offset_surface_dependencies(feature: OffsetSurfaceFeature) -> tuple[str, ...]:
    """Phase 2 surfacing package: `build_feature_graph`'s `OffsetSurface
    Feature` dependency-edge logic - mirrors `_split_dependencies`'s own
    two-way `SplitToolRef` dispatch, just over `OffsetSourceRef`'s two
    fields instead of three: `base_feature_id(source.face_ref.body_id)`
    for a Body-face source, or the bare `source.surface_feature_id`
    Feature id (already a Feature id, no `base_feature_id` mapping needed)
    for a surface-Feature source."""
    source = feature.source
    if source.face_ref is not None:
        return (base_feature_id(source.face_ref.body_id),)
    assert source.surface_feature_id is not None
    return (source.surface_feature_id,)


def _plane_ref_dependency(ref: PlaneRef) -> str | None:
    """C5: the single Feature id `ref` depends on, or `None` if it depends
    on nothing - a `face_ref` depends on the owning ExtrudeFeature of its
    Body (`base_feature_id`), a `plane_feature_id` depends on that Plane
    Feature directly (already a Feature id, no `base_feature_id` mapping
    needed), and a `fixed_plane` depends on nothing at all - one of the
    three fixed reference planes always exists, no Feature produces it."""
    if ref.face_ref is not None:
        return base_feature_id(ref.face_ref.body_id)
    if ref.plane_feature_id is not None:
        return ref.plane_feature_id
    return None


def _split_piece_dependencies(part: Part, feature: DeleteBodyFeature) -> set[str]:
    """W4: the ids of the `SplitFeature`s that made a piece `feature` deletes. A piece is named `<target>#<i>` (see
    `_register_solids`), and `base_feature_id` maps that to the Feature that made the target, not the Split, so on its own a Delete
    Body of a piece would survive the cascade-delete of its Split (and be left naming a Body that no longer exists). A Split before
    `feature` whose target id prefixes a `#`-suffixed id is therefore a dependency too, so deleting the Split deletes the Delete
    Bodies that chose among its pieces, and the topological order keeps the Split first."""
    found: set[str] = set()
    for other in part.features:
        if other.id == feature.id:
            break
        # Exactly `<target>#<digits>`: a deeper id (`<target>#0#1`) is a piece of a later Split of piece 0, which has its own edge.
        if isinstance(other, SplitFeature) and any(
            re.fullmatch(rf"{re.escape(other.target_body_id)}#\d+", bid) for bid in feature.body_ids
        ):
            found.add(other.id)
    return found


def _split_dependencies(part: Part, feature: SplitFeature) -> tuple[str, ...]:
    """Boolean family, fourth/last entry: `build_feature_graph`'s
    `SplitFeature` dependency-edge logic, split out to keep `build_feature_
    graph` itself's per-type dispatch readable - the owning Feature of
    `target_body_id` (`base_feature_id`-mapped), plus whatever `feature.
    tool` itself depends on: `_plane_ref_dependency` for a `plane_ref` tool,
    `surface_feature_id` directly (already a bare Feature id) for a Surface
    tool, or - mirroring `_revolve_dependencies`'s identical `axis_ref`
    treatment - the owning `SketchFeature` of `sketch_line_ref`'s own Sketch
    for a raw-sketch-curve tool (`sketch_feature_id_for_sketch`, `None` if
    unresolvable, same tolerance as every other reference kind here)."""
    deps: set[str] = {base_feature_id(feature.target_body_id)}
    if feature.tool.plane_ref is not None:
        plane_dep = _plane_ref_dependency(feature.tool.plane_ref)
        if plane_dep is not None:
            deps.add(plane_dep)
    elif feature.tool.surface_feature_id is not None:
        deps.add(feature.tool.surface_feature_id)
    elif feature.tool.sketch_line_ref is not None:
        sketch_feature_id = sketch_feature_id_for_sketch(part, feature.tool.sketch_line_ref.sketch_id)
        if sketch_feature_id is not None:
            deps.add(sketch_feature_id)
    return tuple(deps)


def _mirror_dependencies(feature: MirrorFeature) -> tuple[str, ...]:
    """Pattern/Mirror Phase 1: `build_feature_graph`'s `MirrorFeature`
    dependency-edge logic, split out to keep `build_feature_graph` itself's
    per-type dispatch readable - mirrors `FilletFeature`/`ChamferFeature`'s
    own `edge_refs` treatment for `source_body_ids` (deduplicated via a
    `set`, `base_feature_id`-mapped), plus `_plane_ref_dependency` for
    `mirror_plane`. Pattern/Mirror Phase 6: every `source_feature_ids`
    entry is already a bare Feature id (not a Body id), so it's added
    directly, no `base_feature_id` mapping needed - deleting the Feature a
    Mirror names as a Feature-tree source must cascade-delete the Mirror
    too, identical reasoning to every other reference kind here."""
    deps: set[str] = {base_feature_id(bid) for bid in feature.source_body_ids}
    deps.update(feature.source_feature_ids)
    plane_dep = _plane_ref_dependency(feature.mirror_plane)
    if plane_dep is not None:
        deps.add(plane_dep)
    if feature.tool_feature_id is not None:
        deps.add(feature.tool_feature_id)
    deps.update(feature.extra_tool_feature_ids)
    return tuple(deps)


def _gear_dependencies(feature: GearFeature) -> tuple[str, ...]:
    """`docs/gear-design/02-gear-feature.md`: `GearFeature` has no backing
    Sketch, so its only dependencies are `_plane_ref_dependency`'s own
    `plane_ref` (same as `_mirror_dependencies`' `mirror_plane` treatment)
    and `target_body_ids` (same `base_feature_id`-mapped `set` treatment
    `ExtrudeFeature`'s own branch above already uses)."""
    deps: set[str] = {base_feature_id(tid) for tid in feature.target_body_ids}
    plane_dep = _plane_ref_dependency(feature.plane_ref)
    if plane_dep is not None:
        deps.add(plane_dep)
    return tuple(deps)


def _plane_ref_only_dependencies(plane_ref: PlaneRef) -> tuple[str, ...]:
    """`docs/gear-design/05-gear-chain-and-planetary.md`: `GearChainFeature`/
    `PlanetaryGearFeature` have no backing Sketch and no `target_body_ids`
    at all (see each dataclass's own docstring - both always mint brand-new
    Bodies) - their only dependency is whatever `plane_ref` itself depends
    on, via the same `_plane_ref_dependency` helper `_gear_dependencies`/
    `_rack_dependencies` already use."""
    plane_dep = _plane_ref_dependency(plane_ref)
    return (plane_dep,) if plane_dep is not None else ()


def _rack_dependencies(feature: RackFeature) -> tuple[str, ...]:
    """`docs/gear-design/03-rack.md`: identical shape to `_gear_dependencies`
    - `RackFeature` has no backing Sketch either, so the same `plane_ref` +
    `target_body_ids` treatment applies verbatim."""
    deps: set[str] = {base_feature_id(tid) for tid in feature.target_body_ids}
    plane_dep = _plane_ref_dependency(feature.plane_ref)
    if plane_dep is not None:
        deps.add(plane_dep)
    return tuple(deps)


def _bevel_gear_dependencies(feature: BevelGearFeature) -> tuple[str, ...]:
    """`docs/gear-design/10-bevel-gear.md`: identical shape to
    `_gear_dependencies`/`_rack_dependencies` - `BevelGearFeature` has no
    backing Sketch either, so the same `plane_ref` + `target_body_ids`
    treatment applies verbatim."""
    deps: set[str] = {base_feature_id(tid) for tid in feature.target_body_ids}
    plane_dep = _plane_ref_dependency(feature.plane_ref)
    if plane_dep is not None:
        deps.add(plane_dep)
    return tuple(deps)


def _loft_dependencies(part: Part, feature: LoftFeature) -> tuple[str, ...]:
    """`docs/gear-design/04-helical-herringbone-loft.md` (4b):
    `build_feature_graph`'s `LoftFeature` dependency-edge logic - every
    distinct Sketch named across `sections` (each entry may name a
    different Sketch, mirroring `_sweep_dependencies`' identical
    `path_refs` treatment) via its own owning SketchFeature, every distinct
    Sketch named across `guide_curves` the same way (mirrors `_sweep_
    dependencies`' own `path_refs` handling exactly - a guide curve is the
    identical "ordered, possibly cross-Sketch chain" shape), plus every
    `target_body_ids` entry's owning Feature for Cut mode, deduplicated via
    a `set`. `reference_point`/`alignment_point` never add their own
    dependency edge - both are always required to name a Point in that
    same section's own Sketch (enforced by `app.document.loft`), so neither
    ever reaches a Sketch not already covered by that section's `sketch_
    feature_id`."""
    deps: set[str] = set()
    for section in feature.sections:
        sketch_feature_id = section.sketch_feature_id
        if part.get_feature(sketch_feature_id) is not None:
            deps.add(sketch_feature_id)
    for ref in (ref for guide in feature.guide_curves for ref in guide):
        guide_dep = _sketch_or_edge_ref_dependency(part, ref)
        if guide_dep is not None:
            deps.add(guide_dep)
    deps.update(base_feature_id(tid) for tid in feature.target_body_ids)
    return tuple(deps)


def _axis_dependency(part: Part, ref: AxisRef | None) -> str | None:
    """The single Feature id an `AxisRef` depends on, or `None` if it depends on nothing (also `None` when `ref` itself is:
    `direction_2`, a Rectangular Pattern's `axis`, an unset `rotation_axis`). An `edge_ref` / `face_ref` depends on the owning
    Feature of its Body (`base_feature_id`), a `sketch_line_ref` on the SketchFeature wrapping its Sketch
    (`sketch_feature_id_for_sketch`), and a `fixed_axis` on nothing (an Origin axis always exists, as a `fixed_plane` does).
    One helper for every axis field (`docs/origin-scope.md` section 4.3): Pattern directions and axis, Surface and Move Face
    direction, Move Body rotation axis, the Revolve axes."""
    if ref is None:
        return None
    if ref.edge_ref is not None:
        return base_feature_id(ref.edge_ref.body_id)
    if ref.face_ref is not None:
        return base_feature_id(ref.face_ref.body_id)
    if ref.sketch_line_ref is not None:
        return sketch_feature_id_for_sketch(part, ref.sketch_line_ref.sketch_id)
    if ref.sketch_3d_ref is not None:
        return ref.sketch_3d_ref.feature_id
    return None


def sketch_3d_part_dependency(ref: Sketch3DPartRef) -> str | None:
    """The Feature a relation or size of a 3D sketch takes its plane, edge, corner or circle from; None for a reference plane."""
    if ref.plane is not None:
        return _plane_ref_dependency(ref.plane)
    shape = ref.edge or ref.vertex or ref.circle_centre or ref.edge_middle
    return base_feature_id(shape.body_id) if shape is not None else None


def _sketch_3d_dependencies(feature: Sketch3DFeature) -> tuple[str, ...]:
    items = (*feature.state.relations, *feature.state.sizes)
    found = {sketch_3d_part_dependency(item.part) for item in items if item.part is not None}
    return tuple(sorted(dep for dep in found if dep is not None))


def _pattern_dependencies(part: Part, feature: PatternFeature) -> tuple[str, ...]:
    """Pattern/Mirror Phase 2/4/6: `build_feature_graph`'s `PatternFeature`
    dependency-edge logic, split out to keep `build_feature_graph` itself's
    per-type dispatch readable - the owning Feature of every `source_
    body_ids` entry (1+, Phase 6), every `source_feature_ids` entry added
    directly (already a bare Feature id, not a Body id - no `base_feature_
    id` mapping needed, mirrors `_mirror_dependencies`'s own identical
    Phase 6 treatment), plus whatever `direction_1`/`direction_2`/`axis`
    each depend on via `_pattern_direction_dependency`/`_pattern_axis_
    dependency` (at most one of `direction_1`/`direction_2` vs. `axis` is
    ever actually set, per `feature.pattern_type`, but checking all three
    unconditionally costs nothing and needs no `pattern_type` branch here),
    deduplicated via a `set`."""
    deps: set[str] = {base_feature_id(bid) for bid in feature.source_body_ids}
    deps.update(feature.source_feature_ids)
    dep_1 = _axis_dependency(part, feature.direction_1)
    if dep_1 is not None:
        deps.add(dep_1)
    dep_2 = _axis_dependency(part, feature.direction_2)
    if dep_2 is not None:
        deps.add(dep_2)
    axis_dep = _axis_dependency(part, feature.axis)
    if axis_dep is not None:
        deps.add(axis_dep)
    if feature.tool_feature_id is not None:
        deps.add(feature.tool_feature_id)
    deps.update(feature.extra_tool_feature_ids)
    return tuple(deps)


def _create_plane_dependencies(part: Part, feature: CreatePlaneFeature) -> tuple[str, ...]:
    """C2/C3/C4/C5: `build_feature_graph`'s per-`plane_type` dependency-edge
    logic for a `CreatePlaneFeature`, split out since C4 added three more
    types (each with their own reference shape) to C2/C3's original two:
    - `OFFSET_FACE`/`MIDPLANE`: whatever each `face_refs` entry depends on
      (see `_plane_ref_dependency` - a Body's owning ExtrudeFeature, an
      existing Plane's own Feature id, or nothing for a fixed reference
      plane), one entry for `OFFSET_FACE`, two for `MIDPLANE`.
    - `NORMAL_TO_EDGE_THROUGH_VERTEX`: the owning ExtrudeFeature(s) of
      `edge_ref`'s and `vertex_ref`'s `body_id`s (deduplicated - normally
      the same Body, but not required to be).
    - `PARALLEL_TO_FACE_THROUGH_VERTEX`: whatever `face_refs[0]` depends on
      (see `_plane_ref_dependency`) plus the owning ExtrudeFeature of
      `vertex_ref`'s `body_id` (same dedup).
    - `THREE_POINTS`: for each of `point_refs`' three entries, either the
      owning ExtrudeFeature of its `vertex_ref`'s `body_id`, or the
      SketchFeature wrapping its `sketch_point_ref`'s `sketch_id`.
    - `NORMAL_TO_LINE_AT_POINT`: the SketchFeature wrapping `line_ref`'s
      `sketch_id` (`line_ref`/`point_ref` always share one Sketch by
      construction - see `app.document.router._validate_create_plane_payload`), or the Sketch3DFeature of `sketch_3d_line_ref`.
    - `SQUARE_TO_LINE`: what makes `along`, and what makes `through` when there is one.
    """
    if feature.plane_type in (PlaneType.OFFSET_FACE, PlaneType.MIDPLANE) and feature.face_refs:
        deps = {_plane_ref_dependency(ref) for ref in feature.face_refs}
        return tuple(dep for dep in deps if dep is not None)
    if feature.plane_type == PlaneType.NORMAL_TO_EDGE_THROUGH_VERTEX:
        if feature.edge_ref is None or feature.vertex_ref is None:
            return ()
        return tuple({base_feature_id(feature.edge_ref.body_id), base_feature_id(feature.vertex_ref.body_id)})
    if feature.plane_type == PlaneType.PARALLEL_TO_FACE_THROUGH_VERTEX:
        if not feature.face_refs or feature.vertex_ref is None:
            return ()
        deps = {_plane_ref_dependency(feature.face_refs[0]), base_feature_id(feature.vertex_ref.body_id)}
        return tuple(dep for dep in deps if dep is not None)
    if feature.plane_type == PlaneType.THREE_POINTS:
        deps: set[str] = set()
        for point_ref in feature.point_refs:
            if point_ref.vertex_ref is not None:
                deps.add(base_feature_id(point_ref.vertex_ref.body_id))
            elif point_ref.sketch_point_ref is not None:
                sketch_feature_id = sketch_feature_id_for_sketch(
                    part, point_ref.sketch_point_ref.sketch_id
                )
                if sketch_feature_id is not None:
                    deps.add(sketch_feature_id)
            elif point_ref.sketch_3d_ref is not None:
                deps.add(point_ref.sketch_3d_ref.feature_id)
        return tuple(deps)
    if feature.plane_type == PlaneType.SQUARE_TO_LINE:
        found = [_sketch_or_edge_ref_dependency(part, feature.along)] if feature.along is not None else []
        through = feature.through
        if through is not None:
            if through.vertex_ref is not None:
                found.append(base_feature_id(through.vertex_ref.body_id))
            elif through.sketch_point_ref is not None:
                found.append(sketch_feature_id_for_sketch(part, through.sketch_point_ref.sketch_id))
            elif through.sketch_3d_ref is not None:
                found.append(through.sketch_3d_ref.feature_id)
        return tuple({dep for dep in found if dep is not None})
    if feature.plane_type == PlaneType.NORMAL_TO_CURVE_FEATURE_AT_PARAMETER:
        return (feature.curve_feature_id,) if feature.curve_feature_id is not None else ()
    if feature.sketch_3d_line_ref is not None and feature.sketch_3d_point_ref is not None:
        return tuple({feature.sketch_3d_line_ref.feature_id, feature.sketch_3d_point_ref.feature_id})
    if feature.line_ref is not None:
        sketch_feature_id = sketch_feature_id_for_sketch(part, feature.line_ref.sketch_id)
        return (sketch_feature_id,) if sketch_feature_id is not None else ()
    return ()


def _curve_dependencies(part: Part, feature: CurveFeature) -> tuple[str, ...]:
    """`build_feature_graph`'s `CurveFeature` dependency-edge logic:
    - `HELIX`: whatever `axis_ref` depends on (`_plane_ref_dependency` -
      already shared with `CreatePlaneFeature`'s own `face_refs`).
    - `INTERSECTION`: the two SketchFeatures named directly by `sketch_
      feature_id_a`/`_b` (already Feature ids, no further lookup needed -
      same directness `SweepFeature.sketch_feature_id` has)."""
    if feature.curve_type == CurveType.HELIX:
        if feature.axis_ref is None:
            return ()
        dep = _plane_ref_dependency(feature.axis_ref)
        return (dep,) if dep is not None else ()
    deps = {feature.sketch_feature_id_a, feature.sketch_feature_id_b}
    return tuple(dep for dep in deps if dep is not None)


def _fill_surface_dependencies(part: Part, feature: FillSurfaceFeature) -> tuple[str, ...]:
    """`build_feature_graph`'s `FillSurfaceFeature` dependency-edge logic -
    whatever each `boundary_refs` entry depends on (`_sketch_or_edge_ref_
    dependency`, already widened to cover the Curve-feature case), same
    "one shared per-entry helper, deduplicated via a set" shape `_sweep_
    dependencies`/`_swept_surface_dependencies` already use for `path_refs`."""
    deps: set[str] = set()
    for ref in feature.boundary_refs:
        dep = _sketch_or_edge_ref_dependency(part, ref)
        if dep is not None:
            deps.add(dep)
    return tuple(deps)


def used_up_sketch_ids(part: Part, excluded: frozenset[str] = frozenset()) -> frozenset[str]:
    """The sketches, 2D and 3D, that a Feature of `part` (not one of `excluded`: rolled back, or nothing came of it) is made from: its profile, a section, a path, a guide or
    a boundary. An app takes them out of sight, as what was made from them stands there now. A line that only gives an axis or a direction,
    and what a plane or another sketch stands on, does not count; nor does a Curve, which no app but the flat one shows."""
    used: set[str | None] = set()
    for feature in part.features:
        if feature.id in excluded:
            continue
        used.add(getattr(feature, "sketch_feature_id", None))
        used.update(section.sketch_feature_id for section in getattr(feature, "sections", ()))
        guides = (ref for guide in getattr(feature, "guide_curves", ()) for ref in guide)
        for ref in (*getattr(feature, "path_refs", ()), *getattr(feature, "boundary_refs", ()), *guides):
            used.add(_sketch_or_edge_ref_dependency(part, ref))
        if isinstance(feature, FabricationFeature):
            used |= _fabrication_dependencies(part, feature)
    return frozenset(f.id for f in part.features if f.id in used and isinstance(f, (SketchFeature, Sketch3DFeature)))


def deleted_with(part: Part, feature_id: str) -> set[str]:
    """What goes when `feature_id` is deleted: it and its `transitive_dependents`, but for a fabrication that also has lines of something that
    stays. That one keeps its other members, their joints and all that was chosen for them, and reports what it has lost, as when a line is
    deleted; there is no Undo for a deleted Feature. What only depends on it through such a fabrication stays, too."""
    nodes = build_feature_graph(part)
    known = {node.id for node in nodes}
    frames = {feature.id for feature in part.features if isinstance(feature, FabricationFeature)}
    gone = {feature_id} & known
    while more := {node.id for node in nodes if node.id not in gone and _goes_with(known.intersection(node.depends_on), gone, node.id in frames)}:
        gone |= more
    return gone


def _goes_with(needs: set[str], gone: set[str], is_frame: bool) -> bool:
    return bool(needs) and needs <= gone if is_frame else not needs.isdisjoint(gone)


def transitive_dependents(nodes: list[GraphNode], feature_id: str) -> set[str]:
    """B2: every node that transitively depends on `feature_id` - directly,
    or via a chain of `depends_on` edges - plus `feature_id` itself. This is
    the graph-aware cascade-delete set: deleting `feature_id` must also
    delete everything that would be left dangling by its absence, and
    nothing else (not "everything after it in the list", which is what
    cascade delete did before B2 and which only happened to look correct
    for every pre-A1 single-body scenario, where list order and dependency
    order coincide).

    Walks the *reverse* of the `depends_on` edges `topological_order` itself
    walks forward - built once as a `dependents` adjacency map, then a
    plain worklist traversal from `feature_id`. A Sketch feeding two
    independent Extrudes: deleting one Extrude only ever reaches that
    Extrude (it has no dependents of its own) - the Sketch and the sibling
    Extrude are never visited, since nothing depends on the deleted
    Extrude. Deleting the Sketch itself reaches both Extrudes (each has the
    Sketch in its own `depends_on`) and, transitively, anything depending on
    either of them.

    `feature_id` not corresponding to any node returns an empty set - there
    is nothing to cascade from a node that isn't there, mirroring
    `topological_order`'s existing tolerance of unknown ids elsewhere in
    this module."""
    dependents: dict[str, list[str]] = {node.id: [] for node in nodes}
    known_ids = set(dependents)
    for node in nodes:
        for dep in node.depends_on:
            if dep in known_ids:
                dependents[dep].append(node.id)

    if feature_id not in known_ids:
        return set()

    to_delete: set[str] = set()
    worklist = [feature_id]
    while worklist:
        current = worklist.pop()
        if current in to_delete:
            continue
        to_delete.add(current)
        worklist.extend(dependents[current])

    return to_delete
