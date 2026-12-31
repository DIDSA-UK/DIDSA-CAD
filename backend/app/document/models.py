import uuid
from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from enum import Enum
from typing import TYPE_CHECKING, Mapping

from app.document.appearance import Appearance
from app.document.part_bodies import PartBodies
from app.sketch.models import Plane, SketchEntityRef
from app.sketch.reference_signature import LineageOrigin, ShapeSignature
from app.sketch3d.models import PlaneAt, Sketch3D

if TYPE_CHECKING:  # it needs the kernel, which this module does without
    from app.fabrication.state import FabricationState


class Produces(str, Enum):
    """B1: what a Feature contributes to the Part, for the client's feature-
    tree categorization (B3) - independent of `produces_solid_geometry`
    below, which only drives whether `get_part_mesh` returns real geometry
    or its placeholder box. A Feature that doesn't fit any group (nothing
    exists yet that would) reports NONE rather than a client having to infer
    grouping from `type` strings."""

    BODY = "body"
    PLANE = "plane"
    SURFACE = "surface"
    SKETCH = "sketch"
    CURVE = "curve"
    NONE = "none"


class Feature(ABC):
    """Base type for anything that can live in a Part's ordered Feature
    list.

    SketchFeature is the only concrete type today; ExtrudeFeature/
    RevolveFeature subclass this later without requiring changes to Part
    or the locking rule below - mirrors the SketchEntity/Constraint ABC
    pattern in app.sketch.
    """

    id: str

    @property
    @abstractmethod
    def type(self) -> str:
        ...

    @property
    def produces_solid_geometry(self) -> bool:
        """Whether this Feature contributes real solid geometry to its
        Part's actual modeled shape - false by default. A future
        ExtrudeFeature/RevolveFeature overrides this to True, which is the
        only change needed for `get_part_mesh` (see document/router.py) to
        stop returning its placeholder box once a Part has one."""
        return False

    @property
    def produces(self) -> Produces:
        """B1: the client-tree-categorization tag (see `Produces` above) -
        defaults to NONE, overridden by SketchFeature (SKETCH) and
        ExtrudeFeature (BODY). Create Plane/Fillet/Chamfer will set their
        own PLANE/BODY/SURFACE value once they exist (C/D/E) rather than
        this prompt inventing a placeholder for them."""
        return Produces.NONE


@dataclass
class SketchFeature(Feature):
    """Wraps an existing Sketch (by id) as a step in a Part's Feature
    history. Does not own or duplicate the Sketch's geometry - app.sketch
    remains the sole owner of Sketch data, this is just a reference plus
    its position in the Feature list. A Sketch alone never produces solid
    geometry - it's only ever an input to a future Extrude/Revolve.

    C3: `plane_feature_id` anchors this Sketch to a `CreatePlaneFeature`
    instead of one of the three fixed reference planes - mutually exclusive
    with the wrapped Sketch's own `plane` (exactly one is set; enforced by
    `app.document.router._validate_sketch_feature_payload`, same "payload
    shape validated by the API layer" split every other mutually-exclusive
    Feature field already uses). None (the common case) means this Sketch
    lives on its own fixed `plane`, unchanged from before C3."""

    id: str
    sketch_id: str
    plane_feature_id: str | None = None
    # Sketch origin (docs/view-override-edit-alone-sketch-origin-plan.md Item 3): where the Sketch's local (0, 0) sits in its anchor plane. None (every
    # existing Sketch and file) = the anchor plane's own origin. See `SketchOrigin` and `app.document.create_plane.basis_for_sketch`.
    origin: "SketchOrigin | None" = None
    # Sketch alignment (Flutter-testing feedback 2026-11-11, item 2): a STRAIGHT edge or Sketch Line whose direction (projected into the anchor plane) is the
    # Sketch's local +X axis, applied BEFORE flip / rotation (those then act relative to the edge: one turn puts Y on the edge, flip reverses X). A live reference:
    # it follows the edge as the model changes. None (every existing Sketch and file) = the anchor plane's own axes. A Sketch Line must be of an EARLIER Sketch;
    # a lost, not-upstream, curved or degenerate (parallel to the plane normal) reference falls back to the unaligned frame and is reported as a lost reference
    # (`x_axis_ref.edge_ref` / `x_axis_ref.sketch_entity_ref`). See `app.document.create_plane.aligned_anchor_basis`.
    x_axis_ref: "SketchOrEdgeRef | None" = None

    @property
    def type(self) -> str:
        return "sketch"

    @property
    def produces(self) -> Produces:
        """A SketchFeature is already a node in `build_feature_graph` (A1) -
        it just has no dependencies of its own - so it is a real
        Feature-graph node in its own right, not merely an upstream
        reference from Extrude. Reports SKETCH accordingly (see B1's status
        doc for the reasoning B3 needs to match this)."""
        return Produces.SKETCH


class ExtrudeType(str, Enum):
    """Boss adds material to a Part's accumulated solid; Cut removes it -
    both are the same ExtrudeFeature shape (see below), differing only in
    this field. Mirrors app.sketch.models.Plane's str-Enum pattern, so it
    round-trips through pydantic/FastAPI the same way."""

    BOSS = "boss"
    CUT = "cut"


class ExtrudeEnd(str, Enum):
    """Where an Extrude stops (docs/extrude-scope.md): at `end_distance`, past everything it cuts, or at `end_ref`."""

    DISTANCE = "distance"
    THROUGH_ALL = "through_all"
    UP_TO_FACE = "up_to_face"


class ExtrudeSide(str, Enum):
    """Which way an Extrude that is not a typed distance goes, along the normal or the direction. `BOTH` only through all."""

    POSITIVE = "positive"
    NEGATIVE = "negative"
    BOTH = "both"


class ThicknessDirection(str, Enum):
    """On-device feedback ("add option to thicken in, out or from the
    middle"): which side of the profile's own sketched wire a thin
    extrude's wall material grows on - previously only reachable by typing
    a positive or negative `ExtrudeFeature.thickness` and discovering by
    trial which sign did which, an unlabeled and easily-reversed UX.
    Mirrors `ExtrudeType`'s str-Enum pattern.

    `OUTWARD` (the default - see `ExtrudeFeature.thickness_direction`
    below) passes `thickness` through completely unchanged, so a Part
    saved before this field existed keeps producing the exact same solid
    it always has. `INWARD` negates `thickness`'s own magnitude
    (`app.document.extrude._thicken_shell_for_direction`) -
    `MakeThickSolidBySimple`'s documented behavior offsets along each
    face's own outward normal for a positive offset, and the wire-prism
    shell `_prism_for_profile` builds has its side faces already facing
    outward from the sketched wire, so a negative offset is assumed to
    grow the wall inward (not yet independently re-confirmed against a
    real OCCT kernel in this sandbox - flagged the same way every other
    not-yet-on-device-verified OCCT sign assumption in this codebase is).
    `SYMMETRIC` grows the wall evenly on both sides of the sketched wire
    (see `_thicken_shell_for_direction`'s own doc comment for how) - the
    "from the middle" option the brief asked for, with no sign-convention
    question of its own since it isn't one-sided."""

    OUTWARD = "outward"
    INWARD = "inward"
    SYMMETRIC = "symmetric"


@dataclass
class ExtrudeFeature(Feature):
    """Extrudes the closed Profile of the SketchFeature referenced by
    `sketch_feature_id` into a real OCCT solid, then combines it with an
    explicit set of target Bodies - Boss fuses the new solid into each Body
    named by `target_body_ids` (or starts a brand-new Body if that list is
    empty), Cut subtracts it from each named Body (`target_body_ids` must be
    non-empty for a Cut - see app.document.router._validate_target_body_ids).
    `start_distance`/`end_distance` are both signed distances from the
    sketch plane along its normal (positive = in front of the plane, in the
    normal direction; negative = behind it) - the extrude spans from
    `start_distance` to `end_distance`, so the sketch plane can sit anywhere
    within (or outside) the extruded depth. Only `end_distance >
    start_distance` is enforced (see
    app.document.router._validate_extrude_distances) - there would
    otherwise be no volume. The actual OCCT geometry construction lives in
    app.document.extrude, not here - this is just the Feature-tree record of
    the operation, same separation SketchFeature keeps from app.sketch.

    A Body's id (A1) is derived from the id of the ExtrudeFeature that
    first created it (a Boss with empty `target_body_ids`) - deterministic
    and stable across recomputes, since Feature ids never change once
    assigned. When a later Boss fuses two or more existing Bodies together
    via `target_body_ids`, the merge keeps whichever of those ids belongs
    to the Feature that appears earliest in `Part.features` (see
    app.document.graph.base_feature_id) - a single, deterministic,
    documented tie-break rather than an ad-hoc one.

    Amendment: a Body is always exactly one maximally-connected solid, not
    "whatever one ExtrudeFeature produced" - a Boss over a multi-profile
    Sketch with disjoint outer loops, or a Cut that severs a Body into
    disconnected pieces, produces multiple Bodies from that one operation.
    The extra Bodies get a `#N` split-index suffix appended to the base id
    above (see app.document.extrude._register_solids) - a plain,
    unsuffixed id is used whenever an operation produces exactly one
    connected solid, which is the common case and keeps every
    single-solid Body's id unchanged from before this amendment."""

    id: str
    sketch_feature_id: str
    extrude_type: ExtrudeType
    start_distance: float
    end_distance: float
    target_body_ids: list[str] = field(default_factory=list)

    # Prompt G: which outer profile(s) of the backing Sketch to extrude -
    # each entry anchors one desired profile via any Line/Circle entity
    # known to belong to it (see app.document.extrude.select_profiles).
    # Empty (the default) means "every outer profile currently detected",
    # exactly the pre-Prompt-G behaviour (a MultiProfile Sketch extrudes
    # all of its disjoint outer loops) - this field only ever narrows that
    # set, never widens it beyond what app.sketch.profile.detect_profile
    # itself reports as usable.
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    # Thin extrude: `None` (default) is the original solid-face-prism path,
    # unchanged. Set, this instead prisms the profile's own wire into an
    # open shell and thickens it by this signed value (which side of the
    # wall gets material) via `app.document.shell_ops.thicken_shell_to_
    # solid` - the exact same signed-thickness convention `LoftFeature.
    # thickness` already established, reusing the identical OCCT idiom (see
    # `app.document.extrude._prism_for_profile`'s own thin branch).
    thickness: float | None = None

    # Meaningful only when `thickness` is set - see `ThicknessDirection`'s
    # own doc comment. Defaults to `OUTWARD`, matching this feature's
    # pre-existing behavior for a positive `thickness` (so a Part saved
    # before this field existed keeps its current wall side unchanged).
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD

    # The direction the distances run along (docs/extrude-scope.md): `None` is the Sketch's normal. Turned round when it points against
    # the normal (P4); a wall's thickness is then measured in the Sketch (P5). Not with draft (P3).
    direction_ref: "AxisRef | None" = None

    # Where it stops. `end_distance` is kept but not used unless `end_type` is `DISTANCE`; `start_distance` is, except through all both ways.
    # `end_ref` (a face, flat or curved, or a plane) is set exactly when `end_type` is `UP_TO_FACE`. See `extrude.refuse_impossible_end`.
    end_type: ExtrudeEnd = ExtrudeEnd.DISTANCE
    end_side: ExtrudeSide = ExtrudeSide.POSITIVE
    end_ref: "PlaneRef | None" = None

    # Extrude draft: `None` (default) is the ordinary straight-walled prism,
    # completely unchanged. Set (degrees, strictly inside (0, 90) - see
    # `app.document.router._validate_draft_payload`), every lateral face of
    # the prism is tapered by this angle via `BRepOffsetAPI_DraftAngle`
    # (see `app.document.extrude._apply_draft`). The neutral plane - the
    # one cross-section that stays exactly true to the sketched profile -
    # is always the Sketch plane itself, never a separately picked face
    # (standard CAD behavior for a draft built into the extrude itself).
    # v1: mutually exclusive with `thickness` and restricted to a
    # single-profile selection (both enforced by the router, the latter
    # re-checked at resolve time for Sketch drift).
    draft_angle: float | None = None

    # Meaningful only when `draft_angle` is set: True (default) tapers the
    # walls outward, so the solid gets wider moving away from the Sketch
    # plane; False tapers them inward (narrower away from the plane).
    draft_outward: bool = True

    @property
    def type(self) -> str:
        return "extrude"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class SubShapeType(str, Enum):
    """Which kind of sub-shape a `SubShapeRef` (below) points at. Mirrors
    `ExtrudeType`'s str-Enum pattern so it round-trips through pydantic the
    same way once a future Feature (Fillet's `edge_refs`, Create Plane's
    `face_ref`) embeds one in its own payload schema.

    C4: `VERTEX` added for `NORMAL_TO_EDGE_THROUGH_VERTEX`/
    `PARALLEL_TO_FACE_THROUGH_VERTEX`/`THREE_POINTS`'s Body-vertex
    references - resolves the same way EDGE/FACE already do (see
    `app.document.extrude._TOPABS_FOR_SUBSHAPE_TYPE`), against the same
    0-based `topexp.MapShapes(body, TopAbs_VERTEX, ...)` index scheme the
    client's `topology_vertex_ids` (see `app.document.mesh.
    _extract_topology_vertices`) already assigns."""

    EDGE = "edge"
    FACE = "face"
    VERTEX = "vertex"
    # Measure tool (whole-Body volume/mass): a body-scoped reference with no
    # sub-shape at all - `SubShapeRef.index` is meaningless here and always
    # `0`, mirroring `SelectionEntityKind.body`'s own "id always 0" client-
    # side convention. Resolves directly to the Body's own shape (see
    # `resolve_subshape_from_bodies`'s early BODY branch) rather than
    # through `topexp.MapShapes`, since there is no sub-shape to enumerate.
    BODY = "body"


@dataclass(frozen=True)
class SubShapeRef:
    """B1: a body-scoped reference to one specific edge or face, so a future
    Feature can persist "this specific edge/face" across recomputes the same
    way Boss/Cut already persists "this specific body" (`target_body_ids`,
    A1). Not a Feature itself - a value type meant to be embedded inside a
    future Feature's own parameter payload (Fillet's `edge_refs: list[
    SubShapeRef]`, Create Plane's `face_ref: SubShapeRef`); no such consumer
    exists yet (that's C/D/E), so this prompt builds and tests the type and
    its resolver (`app.document.extrude.resolve_subshape`) in isolation.

    `body_id` is required (unlike a bare shape reference) because bodies are
    plural since A1/A3 - a sub-shape reference without a body would be
    ambiguous as to which Body's tessellation `index` counts into. `index`
    is an enumeration index captured at creation time via OCCT
    `topexp.MapShapes` over that body's current (single-solid, see the
    Body-splitting amendment) shape - deterministic given identical upstream
    topology, but not guaranteed stable if the body's own face/edge topology
    changes shape (fewer/more sub-shapes, or the same count in a different
    order) - see `resolve_subshape`'s fail-closed behaviour for that case.
    Frozen/hashable like `app.document.graph.GraphNode`, since this is a
    plain value type, not a Feature with its own identity."""

    body_id: str
    shape_type: SubShapeType
    index: int
    # Reference-identity overhaul (docs/reference-identity-design.md): the geometric signature of the sub-shape this reference named when it was made (or last
    # confirmed healthy). `compare=False` / `repr=False` so equality, hashing and the body-cache fingerprint of a Feature are unchanged by it; None for a
    # reference made before it existed (or in a bare test), which then behaves exactly as before until its first refresh adopts one. Set by
    # `app.document.subshape_identity.refresh_feature_subshape_refs`, honoured by `app.document.extrude.resolve_subshape_from_bodies`.
    signature: ShapeSignature | None = field(default=None, compare=False, repr=False)
    # Where OCCT history says the sub-shape came from (the first Feature whose output created it, and its signature there); `repr=False` like `signature`. Lets a
    # refresh carry the reference through every operation since (Fillet / Chamfer / Cut / Fuse / unify report Modified / Generated per edge and face as they do
    # per vertex) and say "consumed by <feature>" when one removed it. None when the Part was too large to trace, or the reference predates it.
    lineage: LineageOrigin | None = field(default=None, compare=False, repr=False)
    # Set by a refresh when OCCT history says the sub-shape was CONSUMED by an upstream Feature (`consumed_by_<feature id>`), so replay fails closed on it even if
    # a look-alike exists that the signature search alone would have bound. In `repr` on purpose: flagging a reference must invalidate the body cache. Cleared
    # by the next refresh that finds the sub-shape again. `compare=False`: equality and hashing are unchanged.
    lost_reason: str | None = field(default=None, compare=False)


@dataclass(frozen=True)
class MeasureEntityRef:
    """Measure tool: one already-picked entity for `POST /parts/{part_id}/
    measure` - `occurrence_id` (mirroring `MateEntityRef`'s own convention:
    `""` means the currently-open Part's own root content, non-empty names a
    top-level Occurrence's placed geometry) plus the `SubShapeRef` itself.

    Assembly-testing bug fix: `measure` previously took bare `SubShapeRef`s
    only, always resolved against the URL's own `part_id` - a face picked on
    a placed Occurrence (a *different* Part's own body cache, at a
    different world placement) could never resolve, always a
    `missing_reference` 422 regardless of which face was actually picked.

    O3a (`docs/origin-scope.md` section 7): exactly one of `subshape_ref` and `origin_item` (one of `ORIGIN_ITEM_IDS`: the Origin's
    point, an axis or a plane of the occurrence's Part, placed by its transform). The router checks it."""

    occurrence_id: str
    subshape_ref: SubShapeRef | None = None
    origin_item: str | None = None


class PlaneType(str, Enum):
    """Which plane-construction method a `CreatePlaneFeature` uses - mirrors
    `ExtrudeType`/`SubShapeType`'s str-Enum pattern.

    C3 added `MIDPLANE` (equidistant between two parallel plane-like
    references) to C2's original `OFFSET_FACE`/`NORMAL_TO_LINE_AT_POINT`
    pair. C4 adds three more, all using Body edges/vertices (or, for
    `THREE_POINTS`, optionally Sketch Points too) rather than Sketch
    entities:
    - `NORMAL_TO_EDGE_THROUGH_VERTEX`: a plane normal to a straight Body
      edge's direction, through a given Body vertex.
    - `PARALLEL_TO_FACE_THROUGH_VERTEX`: a plane parallel to a plane-like
      reference, through a given Body vertex (an offset-through-a-point
      instead of `OFFSET_FACE`'s offset-by-a-distance).
    - `THREE_POINTS`: the plane through three points, each independently
      either a Body vertex or a Sketch Point (see `PointRef`).
    All six share the same `CreatePlaneFeature` shape (see its own
    docstring). C5: `OFFSET_FACE`/`MIDPLANE`/`PARALLEL_TO_FACE_THROUGH_VERTEX`'s
    "plane-like reference" is a `PlaneRef` - a Body face, a fixed reference
    plane, or an existing Plane, not just a Body face as before.

    On-device feedback ("allow 'point and curve' as a valid combination to
    create a plane, on point and normal to arc"): `NORMAL_TO_CURVE_AT_POINT`
    adds a seventh method, `NORMAL_TO_LINE_AT_POINT`'s Arc-shaped sibling - a
    Sketch Arc's tangent direction at one of its own endpoints, through that
    same Point. Reuses `line_ref`/`point_ref` verbatim (an Arc reference
    fits the same "one Sketch entity + one of its own Points" shape a Line
    reference already does) rather than adding a parallel pair of fields."""

    OFFSET_FACE = "offset_face"
    NORMAL_TO_LINE_AT_POINT = "normal_to_line_at_point"
    MIDPLANE = "midplane"
    NORMAL_TO_EDGE_THROUGH_VERTEX = "normal_to_edge_through_vertex"
    PARALLEL_TO_FACE_THROUGH_VERTEX = "parallel_to_face_through_vertex"
    THREE_POINTS = "three_points"
    NORMAL_TO_CURVE_AT_POINT = "normal_to_curve_at_point"
    # Curve features: an eighth method, `NORMAL_TO_CURVE_AT_POINT`'s
    # CurveFeature-shaped sibling - normal to a Helix/Intersection curve's
    # tangent at a point along it, given as an arc-length fraction rather
    # than a Sketch Point (a Helix/Intersection curve has no 2D point of its
    # own to reuse `point_ref` for). Kept as a new member rather than
    # overloading `NORMAL_TO_CURVE_AT_POINT` because that case is pure-Python
    # Sketch-Arc math (`app.document.plane_geometry.resolve_normal_to_arc_
    # at_point`) with no OCCT curve involved, while this one always resolves
    # a real OCCT `TopoDS_Edge` (`app.document.curve.resolve_curve_from_
    # bodies`) - different fields (`curve_feature_id`/`curve_parameter`
    # below), different resolver, same "plane normal to a curve at a point
    # on it" idea.
    NORMAL_TO_CURVE_FEATURE_AT_PARAMETER = "normal_to_curve_feature_at_parameter"
    # Square to a line, through a point or at a place along it (docs/fabrications-worker-briefs.md, brief P).
    SQUARE_TO_LINE = "square_to_line"


@dataclass(frozen=True)
class ResolvedPlane:
    """C2/C3: the world-space geometry a `CreatePlaneFeature` (or a fixed
    reference plane, via `app.document.plane_geometry.sketch_basis_for_
    plane`) resolves to - an origin point, a unit normal, and a full
    right-handed in-plane basis (`x_axis`/`y_axis`), everything a client
    needs to render the plane (a bounded quad centered at `origin`, oriented
    by `normal`) and everything a Sketch anchored to it (C3) needs to embed
    its own local (x, y) coordinates into world space (`origin + x * x_axis
    + y * y_axis`). Not persisted - recomputed on every read/use the same
    way `/mesh` recomputes Bodies, so it always reflects the Part's
    *current* state rather than whatever it was at creation time (consistent
    with `resolve_subshape`'s own "re-derive, don't cache" philosophy).

    C3: `x_axis`/`y_axis` are new (C2 shipped with only `origin`/`normal`,
    since nothing yet consumed a plane's in-plane orientation) - added
    rather than left to be derived ad hoc by each consumer, since a Sketch's
    embedding must use the *exact same* basis its Extrude later re-derives
    (see `app.document.extrude._solid_for_extrude_feature`), and because a
    generic `normal`-only cross-product derivation does not reproduce this
    project's existing fixed-plane conventions (see `app.document.plane_
    geometry`'s explicit per-plane lookup table, kept instead of such a
    formula for exactly this reason)."""

    origin: tuple[float, float, float]
    normal: tuple[float, float, float]
    x_axis: tuple[float, float, float]
    y_axis: tuple[float, float, float]


class Sketch3DEntityType(str, Enum):
    LINE = "line"
    POINT = "point"


@dataclass(frozen=True)
class Sketch3DEntityRef:
    """A line or a point of a 3D sketch of this Part (`Sketch3DFeature`), by the id its maker gave it. Which of the two is wanted
    depends on where it is used: a point in a `PointRef`, a line in an `AxisRef` and a `SketchOrEdgeRef`."""

    feature_id: str
    entity_type: Sketch3DEntityType
    entity_id: str


@dataclass(frozen=True)
class PointRef:
    """C4: a reference to one point usable in a `THREE_POINTS`
    `CreatePlaneFeature` (and a Sketch origin, and a mate) - a Body vertex
    (`vertex_ref`), a Sketch Point (`sketch_point_ref`) or the part origin
    (`fixed_point`), exactly one of the three. Mirrors
    `CreatePlaneFeature`'s own "exactly one of two optional fields, payload
    shape validated by the router" convention, just at the single-point
    granularity rather than the whole Feature's - lets `THREE_POINTS` accept
    any mix of Body vertices and Sketch Points (e.g. two Sketch Points and
    one Body vertex) without needing a separate `CreatePlaneFeature` field
    per source kind."""

    vertex_ref: SubShapeRef | None = None
    sketch_point_ref: SketchEntityRef | None = None
    # The Origin's point (`docs/origin-scope.md` section 3): the part origin, (0, 0, 0) in the Part's own frame. Exactly one of
    # the fields is set (`app.document.router._validate_point_ref`).
    fixed_point: "FixedPoint | None" = None
    # A point of a 3D sketch.
    sketch_3d_ref: Sketch3DEntityRef | None = None


class FixedPoint(str, Enum):
    """The Origin's point (`docs/origin-scope.md` section 3): `PointRef.fixed_point`."""

    ORIGIN = "origin"


class FixedAxis(str, Enum):
    """The Origin's three axes (`docs/origin-scope.md` section 3): `AxisRef.fixed_axis`, each through the part origin along
    +X / +Y / +Z of the Part's own frame. First added for a Rectangular Pattern's direction (`docs/pattern-mirror-scope.md`
    section 2.2); since the origin work every axis reference may name one."""

    X = "x"
    Y = "y"
    Z = "z"


@dataclass(frozen=True)
class AxisRef:
    """An axis (a line in space) or, for the direction-only uses, just its direction (`docs/origin-scope.md` section 4.1).
    Exactly one of five (router-validated: `app.document.router._validate_axis_ref`):
    - `fixed_axis`: an Origin axis, through (0, 0, 0) along +X / +Y / +Z;
    - `edge_ref`: a straight Body edge (its line) or, for a full axis, a circular one (its axis through its centre);
    - `face_ref`: a cylindrical Body face (its axis);
    - `sketch_line_ref`: a Sketch Line (`SketchEntityType.LINE`), start to end, in any Sketch of the Part;
    - `sketch_3d_ref`: a line of a 3D sketch, from its `a` to its `b`.
    Resolved by `app.document.origin_refs` (`resolve_axis_ref` for an axis, `axis_ref_direction` for a direction). Replaces the
    old `PatternDirectionRef` (Pattern directions, Surface and Move Face direction) and `PatternAxisRef` (Circular Pattern
    axis, Move Body rotation axis), and the Sketch-Line-only Revolve axis."""

    fixed_axis: FixedAxis | None = None
    edge_ref: SubShapeRef | None = None
    face_ref: SubShapeRef | None = None
    sketch_line_ref: SketchEntityRef | None = None
    sketch_3d_ref: Sketch3DEntityRef | None = None


# The Origin's items (`docs/origin-scope.md` section 3), the same in every Part: the point, the three axes, the three planes.
ORIGIN_POINT_ID = "origin"
ORIGIN_AXIS_IDS = ("x", "y", "z")
# The three default reference planes, by the `apiValue` the clients use.
REFERENCE_PLANE_IDS = ("XY", "XZ", "YZ")
ORIGIN_ITEM_IDS = (ORIGIN_POINT_ID, *ORIGIN_AXIS_IDS, *REFERENCE_PLANE_IDS)


@dataclass(frozen=True)
class SketchOrigin:
    """Where a Sketch's local (0, 0) sits: at most one field is set (router-validated, the usual pattern).
    - `point_ref`: a Body vertex or a Sketch Point (a line / curve endpoint or a circle centre is a Sketch Point). A Sketch Point must belong to an EARLIER Sketch.
    - `circle_centre_ref`: the centre of a circular Body edge (a hole's or boss's rim, a disc face's rim).
    The point is projected onto the anchor plane; the plane's axes and normal do not change. Only geometry that exists before the Sketch in the Feature history
    can resolve, so there are no cycles. A reference that no longer resolves falls back to the anchor plane's own origin and is reported as a lost reference
    (`origin.point_ref.vertex_ref`, `origin.circle_centre_ref`); the Sketch never fails because of it."""

    point_ref: PointRef | None = None
    circle_centre_ref: SubShapeRef | None = None


@dataclass(frozen=True)
class SketchOrEdgeRef:
    """On-device feedback ("surface tools should support edges, curves, as
    well as sketch lines as inputs - e.g. sweep along an edge, loft between
    two edges or edge and sketch line, ruled surface along an edge"): a
    curve-like reference usable wherever a surface tool's path/guide-curve/
    section previously only accepted a `SketchEntityRef` - either a Sketch
    Line/Arc/Circle/Ellipse/Spline (`sketch_entity_ref`) or an existing
    Body edge (`edge_ref`), never both at once. Mirrors `PointRef`'s own
    two-way "never both, payload shape validated by the router" convention
    exactly, just for a curve instead of a point.

    `edge_ref` resolves via the same `SubShapeRef`/`resolve_subshape[_from_
    bodies]` machinery `FilletFeature.edge_refs`/`PointRef.vertex_ref`
    already use - no new resolution primitive, just a new place one is
    accepted from. `sketch_entity_ref` is unchanged from every existing
    caller's own prior plain-`SketchEntityRef` behaviour.

    `curve_feature_id` (Curve features): names a `CurveFeature` in this Part
    instead of a Sketch entity or a Body edge - exactly one of the three
    fields is ever set now, same "never more than one, payload shape
    validated by the router" convention widened rather than replaced. Lets
    a Helix or Intersection curve be used as a whole path/boundary segment
    anywhere this type was already accepted (Sweep/Swept-Surface `path_
    refs`, Fill Surface `boundary_refs`) with no change to those features'
    own resolution beyond the new dispatch case.

    `sketch_3d_ref`: a line of a 3D sketch, the fourth of the kinds. In a path (`path_refs`, a guide), two of them that meet at a corner
    with a bend are joined by its arc (`app.document.sketch_3d.path_segments`)."""

    sketch_entity_ref: SketchEntityRef | None = None
    edge_ref: SubShapeRef | None = None
    curve_feature_id: str | None = None
    sketch_3d_ref: Sketch3DEntityRef | None = None


@dataclass(frozen=True)
class PlaneRef:
    """C5: a face-like reference usable in `OFFSET_FACE`/`MIDPLANE`/
    `PARALLEL_TO_FACE_THROUGH_VERTEX`'s `face_refs` - exactly one of the
    three fields is ever set (payload shape validated by the router, same
    convention `PointRef` (C4) already established for its own two-way
    version of this same idea):
    - `face_ref`: a Body face (the only option before C5).
    - `fixed_plane`: one of the three fixed reference planes (XY/XZ/YZ) -
      e.g. an `OFFSET_FACE` offset from the XY plane instead of a Body face.
    - `plane_feature_id`: an existing `CreatePlaneFeature` in this Part -
      e.g. a `MIDPLANE` between an already-created Plane and a Body face.

    Named `face_refs`' element type (not renamed to e.g. `PlaneOrFaceRef`)
    because the field itself keeps its pre-C5 name - `CreatePlaneFeature`'s
    own docstring already explains why `face_refs` is the shared name for
    every plane-construction method that needs "a face-like thing", and C5
    only widens what "face-like" can mean, not which Feature fields use it."""

    face_ref: SubShapeRef | None = None
    fixed_plane: Plane | None = None
    plane_feature_id: str | None = None


@dataclass(frozen=True)
class Sketch3DPartRef:
    """What a relation or a size of a 3D sketch takes from the part ("part" in docs/3d-sketch-worker-briefs.md, "Agreed between
    sessions"): exactly one field is set, and which one depends on the kind (`app.sketch3d.validate`). It lives here, not in
    `app.sketch3d.models`, because a Feature in this file holds that model: `app.sketch3d` imports nothing from `app.document`."""

    plane: PlaneRef | None = None
    edge: SubShapeRef | None = None
    vertex: SubShapeRef | None = None
    circle_centre: SubShapeRef | None = None
    edge_middle: SubShapeRef | None = None

    def is_well_formed(self) -> bool:
        """Each sub-shape is of the kind its field takes, and a plane is one thing. How many fields are set, `app.sketch3d.validate` checks."""
        kinds = ((self.edge, "edge"), (self.vertex, "vertex"), (self.circle_centre, "edge"), (self.edge_middle, "edge"))
        if any(ref is not None and ref.shape_type != kind for ref, kind in kinds):
            return False
        plane = self.plane
        if plane is None:
            return True
        if plane.face_ref is not None and plane.face_ref.shape_type != SubShapeType.FACE:
            return False
        return sum(x is not None for x in (plane.face_ref, plane.fixed_plane, plane.plane_feature_id)) == 1


@dataclass
class CreatePlaneFeature(Feature):
    """C2/C3/C4/C5: a reference-only Plane, fully determined by one of six
    construction methods, never more than one at once:
    - `OFFSET_FACE`: an offset from an existing planar Body face, a fixed
      reference plane, or an existing Plane (`face_refs` has exactly one
      `PlaneRef` entry, `offset` is set).
    - `MIDPLANE` (C3): equidistant between two parallel plane-like
      references - any mix of Body faces, fixed reference planes, and
      existing Planes (`face_refs` has exactly two `PlaneRef` entries,
      `offset` is unset).
    - `NORMAL_TO_LINE_AT_POINT`: a Sketch Line's direction through one of
      its own endpoints (`line_ref`/`point_ref` set, `face_refs` empty).
    - `NORMAL_TO_CURVE_AT_POINT`: a Sketch Arc's tangent direction at one of
      its own endpoints, through that same Point (`line_ref`/`point_ref`
      set, same shape as `NORMAL_TO_LINE_AT_POINT` - `line_ref` names the
      Arc despite the field's name, see `PlaneType`'s own doc comment).
    - `NORMAL_TO_EDGE_THROUGH_VERTEX` (C4): a straight Body edge's direction
      through a given Body vertex (`edge_ref`/`vertex_ref` set).
    - `PARALLEL_TO_FACE_THROUGH_VERTEX` (C4): parallel to a plane-like
      reference, through a given Body vertex instead of a numeric offset
      (`face_refs` has exactly one `PlaneRef` entry, `vertex_ref` set,
      `offset` unset).
    - `THREE_POINTS` (C4): the plane through three points, each a Body
      vertex or a Sketch Point (`point_refs` has exactly three entries -
      see `PointRef`).
    - `NORMAL_TO_CURVE_FEATURE_AT_PARAMETER`: a Helix/Intersection curve's
      tangent at a point along it, given as a 0-1 arc-length fraction
      (`curve_feature_id`/`curve_parameter` set, `face_refs` empty).
    - `SQUARE_TO_LINE`: square to `along`, a line, arc or spline of a 2D sketch, a line of a 3D sketch, a Body edge or a Curve feature,
      at exactly one of `through` (a point), `at_fraction` (0-1 of its length) or `at_distance` (mm); `from_end` counts from its other end
      (`app.document.square_to_line`).
    Produces no mesh/solid of its own, but (C3) can anchor a Sketch via
    `SketchFeature.plane_feature_id` - this is a pure reference object other
    Features (a Sketch, so far) can target.

    Which combination of fields is populated, matching `plane_type`, is
    enforced by the router at construction time
    (`app.document.router._validate_create_plane_payload`), not by this
    dataclass itself, the same "payload shape validated by the API layer,
    not encoded in the domain type" split `ExtrudeFeature`'s Boss-vs-Cut
    `target_body_ids` rules already use. All fields are optional here
    (rather than six mutually-exclusive dataclasses) so one concrete type
    can flow through `Part.features`/`Feature.get_feature` uniformly, same
    reason `ExtrudeFeature` doesn't split into `BossFeature`/`CutFeature`.

    `face_ref` (C2, singular) became `face_refs` (C3, a list) so `MIDPLANE`
    can reuse the same field as `OFFSET_FACE` instead of adding a second,
    near-identical pair of fields - `OFFSET_FACE` and
    `PARALLEL_TO_FACE_THROUGH_VERTEX` (C4) always have exactly one entry,
    `MIDPLANE` always exactly two. C5 widened each entry from a plain
    `SubShapeRef` (a Body face only) to a `PlaneRef` (a Body face, a fixed
    reference plane, or an existing Plane), on user feedback that a Plane
    ought to be a valid reference too - e.g. "offset from XY plane",
    "midplane between an existing Plane and a Face" - without needing a
    parallel set of fields per reference kind. `vertex_ref` (C4) is likewise
    shared between `NORMAL_TO_EDGE_THROUGH_VERTEX` and
    `PARALLEL_TO_FACE_THROUGH_VERTEX`.

    The actual OCCT/plane-geometry resolution lives in
    `app.document.create_plane` (every type except `NORMAL_TO_LINE_AT_POINT`
    needs OCCT - planarity/parallelism/line-type checks have no OCCT-free
    equivalent) and `app.document.plane_geometry` (`NORMAL_TO_LINE_AT_POINT`'s
    own dispatch, plus `THREE_POINTS`'s pure cross-product math once each
    `PointRef` is already resolved to a world position - no OCCT needed at
    all as long as every Sketch involved sits on a fixed plane; C3's
    custom-plane case still needs OCCT to resolve a Sketch's own anchor
    plane first, see `app.document.create_plane.resolve_sketch_basis`),
    mirroring the existing app.document.extrude / app.sketch.store split by
    OCCT dependency."""

    id: str
    plane_type: PlaneType
    face_refs: list[PlaneRef] = field(default_factory=list)
    offset: float | None = None
    line_ref: SketchEntityRef | None = None
    point_ref: SketchEntityRef | None = None
    edge_ref: SubShapeRef | None = None
    vertex_ref: SubShapeRef | None = None
    point_refs: list[PointRef] = field(default_factory=list)
    # NORMAL_TO_CURVE_FEATURE_AT_PARAMETER: a CurveFeature (Helix/
    # Intersection curve) plus a 0-1 arc-length fraction along it - see
    # `PlaneType.NORMAL_TO_CURVE_FEATURE_AT_PARAMETER`'s own doc comment.
    curve_feature_id: str | None = None
    curve_parameter: float | None = None
    # NORMAL_TO_LINE_AT_POINT only: a line of a 3D sketch and one of its ends, instead of `line_ref` and `point_ref`. Both or neither.
    sketch_3d_line_ref: Sketch3DEntityRef | None = None
    sketch_3d_point_ref: Sketch3DEntityRef | None = None
    # SQUARE_TO_LINE only.
    along: SketchOrEdgeRef | None = None
    through: PointRef | None = None
    at_fraction: float | None = None
    at_distance: float | None = None
    from_end: bool = False
    # How large the plane is drawn and picked, never where it ends: (min_x, min_y, max_x, max_y) in mm along its own axes, from its origin
    # (`app.document.plane_extent`). None: from an older file, and not answered yet. Not in the `repr`, which is the fingerprint that later
    # Features are rebuilt by (`body_cache.feature_fingerprint`): a resize changes no Body.
    extent: tuple[float, float, float, float] | None = field(default=None, repr=False, compare=False)

    @property
    def type(self) -> str:
        return "create_plane"

    @property
    def produces(self) -> Produces:
        return Produces.PLANE


class CurveType(str, Enum):
    """Which curve-construction method a `CurveFeature` uses - mirrors
    `PlaneType`'s own "one Feature class, many construction methods" str-Enum
    pattern:
    - `HELIX`: a helix (optionally tapered, with pitch segments) around `axis_ref` (a `PlaneRef` - its
      origin is the helix's start point, its normal the axis direction).
    - `INTERSECTION`: the 3D curve where two Sketches' profiles, each
      extruded along its own sketch plane's normal, intersect - the standard
      "curve from two sketches" tool other CAD tools offer, useful whenever
      neither sketch's plane already contains the curve you want (e.g. a
      part-line between two non-coplanar profiles)."""

    HELIX = "helix"
    INTERSECTION = "intersection"


@dataclass(frozen=True)
class HelixSegment:
    """One stretch of a helix: `turns` revolutions at `pitch` (axis advance per revolution; its sign is
    the direction along the axis, and every segment of a helix has the same sign). A helix is a list
    of these, so the pitch can change along it (a spring with tight end coils). Its total height is
    the sum of pitch x turns."""

    pitch: float
    turns: float


@dataclass
class HelixPitchPoint:
    """A variable-pitch helix's pitch `pitch` at axial distance `at` from its start (bug report:
    "state pitch at different lengths and pitch varies smoothly between values"). A helix lists
    them from `at = 0` up to its height (the last `at`); between them the pitch changes smoothly
    (`app.document.helix_profile.pchip`), never beyond the values given. Every pitch has the same
    sign: its sign is the direction along the axis, as for `HelixSegment`."""

    at: float
    pitch: float


@dataclass
class CurveFeature(Feature):
    """A 3D curve, fully determined by one of two construction methods,
    never more than one at once - mirrors `CreatePlaneFeature`'s "one
    dataclass, `router`-validated field combination per type" convention
    rather than splitting into `HelixFeature`/`IntersectionCurveFeature`:
    - `HELIX`: `axis_ref`/`radius`/`right_handed` set, `end_radius` optionally, and the pitch as
      exactly one of `segments` (constant-pitch stretches) or `pitch_points` (a pitch that varies
      smoothly with the distance along the axis).
    - `INTERSECTION`: `sketch_feature_id_a`/`profile_refs_a`/
      `sketch_feature_id_b`/`profile_refs_b` set - `profile_refs_a`/`_b`
      pick which entities of each Sketch form the profile to extrude and
      intersect, the same convention `SurfaceFeature.profile_refs`/
      `SweptSurfaceFeature.profile_refs` already use.

    Which combination of fields is populated, matching `curve_type`, is
    enforced by the router at construction time
    (`app.document.router._validate_curve_payload`), not by this dataclass
    itself - same split `CreatePlaneFeature`/`ExtrudeFeature` already use.

    Produces no solid/surface of its own, but is a valid reference wherever
    a `SketchOrEdgeRef.curve_feature_id` is accepted (a Sweep/Swept-Surface
    path, a Fill Surface boundary) and as the curve source for
    `CreatePlaneFeature.plane_type == NORMAL_TO_CURVE_FEATURE_AT_PARAMETER`.
    A helix starts at `radius` and, when `end_radius` is set, tapers linearly with height to it
    (`None`: constant radius). The API also accepts a taper angle in place of `end_radius`
    (`end_radius = radius + height * tan(angle)`) and returns both; only `end_radius` is stored.
    The actual OCCT resolution lives in `app.document.curve` (this module
    stays OCCT-free, mirroring `ResolvedPlane`'s own "coordinates only"
    convention - the resolved curve geometry itself, `ResolvedCurve`, lives
    alongside its resolver in `app.document.curve` rather than here, since
    it holds a real `TopoDS_Wire`, not plain tuples)."""

    id: str
    curve_type: CurveType
    axis_ref: PlaneRef | None = None
    radius: float | None = None
    end_radius: float | None = None
    segments: list["HelixSegment"] = field(default_factory=list)
    pitch_points: list[HelixPitchPoint] = field(default_factory=list)
    right_handed: bool = True
    sketch_feature_id_a: str | None = None
    profile_refs_a: list[SketchEntityRef] = field(default_factory=list)
    sketch_feature_id_b: str | None = None
    profile_refs_b: list[SketchEntityRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "curve"

    @property
    def produces(self) -> Produces:
        return Produces.CURVE


@dataclass
class Sketch3DFeature(Feature):
    """A 3D sketch: points and straight lines in space, bends, relations and sizes (`app.sketch3d`, docs/3d-sketch-scope.md). Unlike a
    `SketchFeature` it holds its own data. It makes no Body.

    `state` is the sketch as it was last saved. When what it follows in the Part has changed since, it is solved again on a copy, every
    time it is read (`app.document.sketch_3d.resolved_sketch_3d`): nothing but an edit, Undo or Cancel changes the saved positions.
    `planes`: for each `to_plane` size, by id, where its plane was when the state was saved. The positions alone cannot say which side
    of the plane the point is on once the plane has moved past it."""

    id: str
    state: Sketch3D = field(default_factory=Sketch3D)
    planes: dict[str, PlaneAt] = field(default_factory=dict)

    @property
    def type(self) -> str:
        return "sketch_3d"

    @property
    def produces(self) -> Produces:
        return Produces.SKETCH


@dataclass
class FabricationFeature(Feature):
    """A steel frame (docs/fabrications-scope.md): sections along lines of sketches and straight edges, joined where they meet. It makes one
    Body for each member, `<id>#<member id>`. `state` is replaced, never changed in place, but for the signature of an edge it follows."""

    id: str
    state: "FabricationState"

    @property
    def type(self) -> str:
        return "fabrication"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class SpringEnd(str, Enum):
    """How one end of a `SpringFeature` is finished (owner's feature request: "flat ends for springs
    ... ground flat"): `OPEN` - the coils run at the working pitch right to the end; `CLOSED` - the
    last coil is closed down onto its neighbour (a dead coil at the wire's own pitch) and the pitch
    then rises smoothly to the working pitch; `CLOSED_GROUND` - closed, then ground flat square to
    the axis so the spring stands on it."""

    OPEN = "open"
    CLOSED = "closed"
    CLOSED_GROUND = "closed_ground"


@dataclass
class SpringFeature(Feature):
    """A helical compression spring, made from its numbers as one solid Body (owner's request: a
    dedicated Spring feature rather than a helix and a sweep). It stands on `plane_ref`: the plane's
    normal is the spring's axis, its origin the centre of the spring's base (the spring rises from
    the plane by `free_length`), its x axis the direction the wire starts at.

    `mean_diameter` is through the wire centre (outside diameter = mean + wire); `active_coils`
    counts the coils that work, the dead end coils of a closed end are extra. Each end is a
    `SpringEnd`; `right_handed` is the winding (counterclockwise viewed down the axis as it rises).
    The geometry (`app.document.spring`) works out the working pitch that gives `free_length`."""

    id: str
    plane_ref: PlaneRef
    mean_diameter: float
    wire_diameter: float
    free_length: float
    active_coils: float
    start_end: SpringEnd = SpringEnd.CLOSED_GROUND
    finish_end: SpringEnd = SpringEnd.CLOSED_GROUND
    right_handed: bool = True

    @property
    def type(self) -> str:
        return "spring"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class FilletFeature(Feature):
    """Prompt D: rounds every edge named in `edge_refs` (all of which must
    belong to the same Body - see `app.document.fillet._mixed_body_
    selection`) with one shared `radius`, via OCCT `BRepFilletAPI_
    MakeFillet`. No per-edge radii, no variable/setback fillets - v1 scope,
    matching this project's established conservative-scoping convention
    (mirrors `CreatePlaneFeature`'s own "narrowest correct slice first"
    precedent).

    Unlike Boss/Cut, a Fillet *modifies* a Body's shape rather than
    creating a new one - it therefore keeps the target Body's existing
    `body_id` (an in-place shape replacement in `app.document.extrude.
    compute_part_bodies`'s `bodies` accumulator), rather than minting a new
    one the way a fresh Boss with no `target_body_ids` does. This preserves
    A1's body-identity guarantee: any later Boss/Cut `target_body_ids`
    entry, or `SubShapeRef`/Fillet `edge_refs` entry, that already named
    this Body keeps resolving to it after a Fillet is applied, instead of
    silently dangling."""

    id: str
    edge_refs: list[SubShapeRef] = field(default_factory=list)
    radius: float = 0.0

    @property
    def type(self) -> str:
        return "fillet"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass(frozen=True)
class ChamferEdgeOptions:
    """Feature 3 (Chamfer angle + flip): optional per-edge overrides for one
    `ChamferFeature.edge_refs` entry, keyed by that entry's index in
    `ChamferFeature.edge_options`. An edge with no entry (or an entry whose
    `angle` is None) keeps the original symmetric distance-only chamfer.

    With `angle` set the edge is chamfered via OCCT `BRepFilletAPI_
    MakeChamfer.AddDA(distance, angle, edge, face)` - `distance` is measured
    along the *reference face* and `angle` (degrees here; converted to
    radians for OCCT, confirmed on-device) is measured from it. The
    reference face is `face_ref` if given, else the lower-indexed of the
    edge's two adjacent faces; `flip` swaps to the *other* adjacent face
    (the standard CAD "flip chamfer direction")."""

    face_ref: SubShapeRef | None = None
    angle: float | None = None
    flip: bool = False


@dataclass
class ChamferFeature(Feature):
    """Prompt E: bevels every edge named in `edge_refs` (all of which must
    belong to the same Body - see `app.document.chamfer._mixed_body_
    selection`) with one shared `distance`, via OCCT `BRepFilletAPI_
    MakeChamfer`. Same narrow v1 scope as `FilletFeature`: no per-edge
    distances (Feature 3 later added an optional per-edge distance-angle
    variant via `edge_options` - see `ChamferEdgeOptions`) - this prompt follows
    Prompt D's design decisions exactly rather than re-deriving them (see
    that Feature's own docstring for the reasoning in full).

    Same body-identity decision as `FilletFeature`, for the same reason:
    keeps the target Body's existing `body_id` (an in-place shape
    replacement in `app.document.extrude.compute_part_bodies`'s `bodies`
    accumulator) rather than minting a new one - matters doubly here since
    a Fillet and a Chamfer can both apply to the same Body, in either
    order, in a real feature tree, and both need to preserve A1's
    body-identity guarantee identically for that to work."""

    id: str
    edge_refs: list[SubShapeRef] = field(default_factory=list)
    distance: float = 0.0
    # Feature 3: sparse per-edge angle/flip overrides - key = index into
    # `edge_refs`. Empty (the default, and every pre-Feature-3 document) =
    # every edge gets the symmetric distance-only chamfer, unchanged.
    edge_options: dict[int, ChamferEdgeOptions] = field(default_factory=dict)

    @property
    def type(self) -> str:
        return "chamfer"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class RevolveMode(str, Enum):
    """Boss/Cut parity with `ExtrudeType` (Prompt F) - a `RevolveFeature`
    combines its revolved solid with `target_body_ids` exactly the same way
    an `ExtrudeFeature` does (see that type's own docstring), just built by
    revolving a Profile around an axis instead of prismatically extruding
    it. A separate enum (not a reuse of `ExtrudeType`) since a Revolve's
    "mode" is conceptually its own field, even though the two enums share
    identical values - matches this codebase's established "each Feature
    type owns its own enum" convention (`ExtrudeType`/`SubShapeType`/
    `PlaneType` are none of them reused across Feature types either)."""

    BOSS = "boss"
    CUT = "cut"


@dataclass
class RevolveFeature(Feature):
    """Prompt F: revolves the closed Profile of the SketchFeature referenced
    by `sketch_feature_id` around `axis` (an `AxisRef`: an Origin axis, a
    straight or circular Body edge, a cylindrical Body face or a Sketch Line;
    `docs/origin-scope.md` section 4. Before the origin work it was `axis_ref`,
    a Sketch Line only. The axis must lie in the Sketch's plane, otherwise
    `invalid_axis_ref` with reason `axis_not_in_sketch_plane`, see
    `app.document.origin_refs.revolve_axis`) by `angle` degrees, an
    arbitrary value in `(0, 360]` (360 itself is valid - a full revolve),
    then combines the resulting solid with `target_body_ids` exactly like
    `ExtrudeFeature` does: Boss fuses into each named Body (or starts a new
    one if empty), Cut subtracts from each named Body (non-empty required -
    see `app.document.router._validate_target_body_ids`, generalized to
    accept a Body originating from either an ExtrudeFeature or a
    RevolveFeature).

    A Sketch Line `axis`'s Sketch is *not* required to be the same Sketch as the
    Profile being revolved (confirmed explicitly, not the prompt's own
    "same-Sketch" default recommendation) - the axis Line can live in any
    Sketch in the Part, resolved independently via its own owning
    SketchFeature's basis (`app.document.create_plane.resolve_sketch_basis`)
    the same way the Profile's own Sketch is. The axis Line is also allowed
    to be one of the Profile's own entities (confirmed explicitly) - no
    special-case rejection for a self-referencing axis.

    The actual OCCT geometry construction (`BRepPrimAPI_MakeRevol`) lives in
    `app.document.revolve`, not here - same separation `ExtrudeFeature`
    keeps from `app.document.extrude`."""

    id: str
    sketch_feature_id: str
    axis: AxisRef
    angle: float
    mode: RevolveMode
    target_body_ids: list[str] = field(default_factory=list)

    # Prompt G: mirrors ExtrudeFeature.profile_refs exactly - which outer
    # profile(s) of the backing Sketch to revolve, empty meaning every one
    # currently detected.
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    # Thin revolve (Flutter-testing feedback 2026-11-11, item 5): `None` (default) is the ordinary solid revolve, unchanged. Set
    # (> 0 after `abs`, like Extrude's), the profile's wire is offset in its own plane (`app.document.thin_profile`) and the ring
    # between the offsets is revolved, so the result is a wall of this thickness. `thickness_direction` reads against the profile's
    # material for a closed profile, and against the AXIS for an open chain (outward = away from the axis, inward = toward it).
    # A Sketch with no closed profile but one open chain can only be revolved thin.
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD

    @property
    def type(self) -> str:
        return "revolve"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class WrapOutput(str, Enum):
    RAISE = "raise"  # fused onto the face's own body
    ENGRAVE = "engrave"  # cut into it
    BODY = "body"  # a new solid standing on the face
    SURFACE = "surface"


@dataclass
class WrapFeature(Feature):
    """A sketch laid on a round face (cylinder, cone, sphere, ring) with its sizes kept (docs/wrap-worker-briefs.md, "Agreed between
    sessions"). `raise` and `engrave` act on the body `face_ref` is on. `height` is up for `raise` and `body`, down for `engrave`, and not
    used for `surface`; up is away from the material. `turn_degrees` is round the axis, right-handed about the sketch's upward direction;
    `mirrored` swaps left and right in the sketch before it is laid down. The geometry is `app.document.wrap`'s, where it lands
    `app.document.wrap_layout`'s."""

    id: str
    sketch_feature_id: str
    face_ref: SubShapeRef
    output: WrapOutput
    height: float
    profile_refs: list[SketchEntityRef] = field(default_factory=list)
    other_side: bool = False
    turn_degrees: float = 0.0
    mirrored: bool = False

    @property
    def type(self) -> str:
        return "wrap"

    @property
    def produces_solid_geometry(self) -> bool:
        return self.output != WrapOutput.SURFACE

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE if self.output == WrapOutput.SURFACE else Produces.BODY


class SweepMode(str, Enum):
    """Boss/Cut parity with `ExtrudeType`/`RevolveMode` (the Sweep module) -
    a `SweepFeature` combines its swept solid with `target_body_ids` exactly
    the same way an `ExtrudeFeature`/`RevolveFeature` does. Its own separate
    enum, matching this codebase's established "each Feature type owns its
    own enum" convention."""

    BOSS = "boss"
    CUT = "cut"


@dataclass
class SweepFeature(Feature):
    """Sweeps the closed Profile of the SketchFeature referenced by
    `sketch_feature_id` along `path_refs` - an *ordered* list of Sketch Line
    references (see `app.sketch.models.SketchEntityRef`, each restricted to
    `SketchEntityType.LINE`; a Point/Circle entry is invalid and rejected as
    `invalid_path_ref`, see `app.document.sweep`) forming one connected
    chain, then combines the resulting solid with `target_body_ids` exactly
    like `ExtrudeFeature`/`RevolveFeature` do: Boss fuses into each named
    Body (or starts a new one if empty), Cut subtracts from each named Body
    (non-empty required - see `app.document.router._validate_target_body_
    ids`, generalized to accept a Body originating from any of Extrude/
    Revolve/Sweep).

    `path_refs` entries are explicit, user-ordered picks (confirmed
    explicitly, not "the whole open chain of one Sketch") and may each name
    a Line in a *different* Sketch (confirmed explicitly, not restricted to
    one Sketch) - resolved independently via each entry's own owning
    SketchFeature's basis (`app.document.create_plane.resolve_sketch_basis`),
    then chained by matching 3D world-space endpoint position (not a shared
    Point id, which cross-Sketch entries never have) within a small
    tolerance - see `app.document.sweep.resolve_path_wire`. Consecutive
    entries in list order must share a coincident endpoint (`disconnected_
    path` otherwise); the first and last entries' endpoints may also
    coincide, producing a closed (looping) path - both open and closed paths
    are valid, confirmed explicitly, distinguished structurally rather than
    by a separate flag.

    The actual OCCT geometry construction (`BRepOffsetAPI_MakePipe`) lives
    in `app.document.sweep`, not here - same separation `ExtrudeFeature`/
    `RevolveFeature` keep from their own modules."""

    id: str
    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRef]
    mode: SweepMode
    target_body_ids: list[str] = field(default_factory=list)

    # Mirrors ExtrudeFeature.profile_refs/RevolveFeature.profile_refs
    # exactly - which outer profile(s) of the backing Sketch to sweep,
    # empty meaning every one currently detected.
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    # Thin sweep (docs/extrude-scope.md): `None` is solid. Set (> 0), the wall along the profile's outer wire is swept, or along the
    # Sketch's single open chain when it has no closed profile. The side is `ExtrudeFeature.thickness_direction`'s.
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD

    @property
    def type(self) -> str:
        return "sweep"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class MergeMode(str, Enum):
    """Pattern/Mirror scoping's Phase 5 (`docs/pattern-mirror-scope.md`
    §2.10/§4): whether a `MirrorFeature`/`PatternFeature`'s realized
    instances register as independent Bodies or get fused together into
    one, on both Feature types. Mirrors `ExtrudeType`/`SweepMode`'s
    str-Enum pattern. `KEEP_SEPARATE` (the default, matching every
    mainstream CAD tool's own default) is every Phase 1-4 Feature's
    existing behaviour, unchanged - each realized instance registers as
    its own Body via the established `#N`-suffix convention. `FUSE_INTO_
    ONE` fuses every realized instance plus the original source Body/
    Bodies together via repeated `BRepAlgoAPI_Fuse` (see `app.document.
    extrude._fuse_realized_instances`, sharing `_apply_boss_or_cut`'s own
    multi-target fuse/survivor-tie-break/`_register_solids` convention),
    registered as a single Body under whichever source's own Feature
    index sorts lowest - not a brand-new id, the same "the fused result
    inherits an existing target's identity" convention `_apply_boss_or_
    cut`'s own Boss-into-target case already uses."""

    KEEP_SEPARATE = "keep_separate"
    FUSE_INTO_ONE = "fuse_into_one"


@dataclass
class MirrorFeature(Feature):
    """Pattern/Mirror scoping's Phase 1 (see `docs/pattern-mirror-scope.md`
    §2.1/§4): reflects every Body named in `source_body_ids` across
    `mirror_plane`, producing one brand-new, independent Body per source via
    OCCT `gp_Trsf.SetMirror` (a `gp_Ax2` plane-mirror, not the `gp_Ax1`
    line-mirror overload) - see `app.document.mirror.resolve_mirror_from_
    bodies`.

    `mirror_plane: PlaneRef` is reused verbatim from Create Plane/`OFFSET_
    FACE` (see `PlaneRef`'s own docstring) rather than inventing a new
    reference type - this is what lets `MirrorFeature` support "mirror
    about a fixed plane", "mirror about a Body face", and "mirror about an
    existing Plane feature" as the exact same field, matching every
    mainstream CAD tool's own unified "pick a plane-like thing" mirror UX.

    `source_body_ids` accepts one or more entries - on-device feedback on
    the guided "New > Mirror" flow ("select body/bodies (multiple bodies
    should be supported)") pulled multi-body seeding forward from its
    original Phase 6 scoping into Phase 1 directly (see `docs/pattern-
    mirror-scope.md`'s updated Phase 1/6 entries). Defaults to `KEEP_
    SEPARATE` (see `MergeMode`) - a single source mints a brand-new Body
    identified by its own Feature id directly; 2+ sources each get their
    own `#N`-suffixed id (see `app.document.extrude.compute_part_bodies`'s
    own `MirrorFeature` branch), like a Boss with no `target_body_ids`.
    `merge=FUSE_INTO_ONE` (Phase 5) instead fuses every mirrored copy plus
    every source Body together into a single Body (see `app.document.
    extrude._fuse_realized_instances`). `source_feature_ids` (Phase 6,
    §2.8) names Feature-tree entries as additional sources, resolved to
    their current output Body/Bodies via the one-line `base_feature_id`
    lookup (`{bid for bid in bodies if base_feature_id(bid) == fid}`),
    combined with `source_body_ids` and deduplicated - see `app.document.
    mirror.resolve_mirror_from_bodies`.

    `tool_feature_id` (Pattern/Mirror Phase 8, `docs/pattern-mirror-scope.md`
    §2.11) is a third, mutually-exclusive seed-picking mode - names an
    upstream Extrude/Revolve/Sweep Feature in Cut mode, or Boss mode with a
    non-empty `target_body_ids` (a targetless Boss has no shared-target
    problem - the ordinary `source_body_ids`/`source_feature_ids` path
    above already copies it correctly as an independent Body). Its presence
    *is* the mode switch, mirroring `PlaneRef`'s own "which optional field
    is set selects the behaviour" convention - no separate mode enum. In
    this mode, `source_body_ids`/`source_feature_ids` must both be empty
    (validated by `app.document.router._validate_tool_feature_id`) and
    `merge` is meaningless (there is exactly one target by construction -
    `KEEP_SEPARATE` has no referent, so the router rejects it outright).
    Rather than producing a brand-new Body, this mode mirrors the
    referenced Feature's own pre-boolean tool shape once and applies a
    single `BRepAlgoAPI_Cut`/`BRepAlgoAPI_Fuse` (matching that Feature's own
    Cut/Boss mode) against its own single target Body - see
    `app.document.mirror.resolve_mirror_tool_feature_from_bodies`, the
    actual fix for "mirror an asymmetric hole pattern into the same part"
    (§2.11's own "why FUSE_INTO_ONE doesn't cover this" reasoning)."""

    id: str
    source_body_ids: list[str]
    mirror_plane: PlaneRef
    # Phase 6 (§2.8/§4): Feature-tree entries as additional sources - see
    # this class's own docstring.
    source_feature_ids: list[str] = field(default_factory=list)
    # Phase 5 (§2.10): KEEP_SEPARATE (default) vs. FUSE_INTO_ONE.
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    # Phase 8 (§2.11): a third, mutually-exclusive seed-picking mode - see
    # this class's own docstring.
    tool_feature_id: str | None = None
    # Several tool Features mirrored together (bug report 2026-11-17 item M.1; the same shape as `PatternFeature.extra_tool_feature_ids`):
    # `tool_feature_id` stays the first and this holds the rest (an older file has none). All of them must act on the same target Body.
    # Read the whole list through `all_tool_feature_ids`.
    extra_tool_feature_ids: list[str] = field(default_factory=list)

    @property
    def all_tool_feature_ids(self) -> list[str]:
        """Every tool Feature this Mirror mirrors, in order (empty outside `tool_feature_id` mode)."""
        if self.tool_feature_id is None:
            return []
        return [self.tool_feature_id, *[f for f in self.extra_tool_feature_ids if f != self.tool_feature_id]]

    @property
    def type(self) -> str:
        return "mirror"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class MergeFeature(Feature):
    """The first of the Boolean family (Subtract/Common/Split follow in
    later work): fuses every Body named in `body_ids` (2+ required - see
    `app.document.router._validate_merge_body_ids`) into a single Body via
    repeated `BRepAlgoAPI_Fuse` - symmetric, no target/tool distinction, no
    options. Every input Body is always consumed into the result, unlike
    `MirrorFeature`/`PatternFeature`'s optional `MergeMode.FUSE_INTO_ONE` -
    Merge only ever fuses, so it needs none of that enum.

    Reuses `app.document.extrude._fuse_realized_instances` verbatim (an
    empty `realized_shapes` list, `body_ids` as `base_ids`) rather than
    reimplementing the fuse/survivor-tie-break/`_register_solids` logic a
    second time - see that function's own docstring. The surviving Body id
    is whichever `body_ids` entry's owning Feature sorts lowest in
    `feature_index` (`base_feature_id`-resolved, so a `#N`-suffixed id still
    resolves to its real owning Feature), matching `_apply_boss_or_cut`'s/
    `_fuse_realized_instances`'s own tie-break exactly."""

    id: str
    body_ids: list[str]

    @property
    def type(self) -> str:
        return "merge"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class BooleanOperation(str, Enum):
    """Boolean family, second/third entries: SUBTRACT removes every Body
    named by `tool_body_ids` from every Body named by `target_body_ids`
    (`BRepAlgoAPI_Cut`); COMMON keeps only their shared volume
    (`BRepAlgoAPI_Common`) - both are the same `BooleanFeature` shape (see
    below), differing only in this field, mirroring `ExtrudeType`'s own
    Boss/Cut str-Enum pattern."""

    SUBTRACT = "subtract"
    COMMON = "common"


@dataclass
class BooleanFeature(Feature):
    """The second/third entries of the Boolean family (Merge above was the
    first; Split follows in later work): unlike `MergeFeature`'s symmetric
    fuse-everything-together, this has a real target/tool distinction -
    `target_body_ids` (1+ required) are the Bodies operated *on*,
    `tool_body_ids` (1+ required, disjoint from `target_body_ids` - see
    `app.document.router._validate_boolean_body_ids`) are the Bodies
    operated *with*. For each target Body, every tool Body's current shape
    is folded in via repeated `BRepAlgoAPI_Cut` (SUBTRACT) or
    `BRepAlgoAPI_Common` (COMMON) - see `app.document.boolean`.

    Both sides are already-existing, already-registered Bodies - unlike
    `ExtrudeFeature`/`RevolveFeature`/etc.'s own Boss/Cut, which combines a
    freshly-computed transient solid into/from `target_body_ids`, this
    combines two sets of Bodies that both already have their own identity
    and history. That's what makes `consume_tool_bodies` a real, novel
    choice here (default `True`, matching `GearFeature.is_internal`'s
    plain-bool convention rather than a new enum): today's Cut always
    implicitly discards its transient solid (it was never a registered Body
    to begin with), but a Subtract/Common's tool Bodies are real Bodies a
    user might still want to keep around afterward - `False` leaves every
    `tool_body_ids` entry registered and untouched."""

    id: str
    operation: BooleanOperation
    target_body_ids: list[str]
    tool_body_ids: list[str]
    consume_tool_bodies: bool = True

    @property
    def type(self) -> str:
        return "boolean"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass(frozen=True)
class SplitToolRef:
    """Boolean family, fourth/last entry (`SplitFeature`): the cutting tool
    a Split divides its `target_body_id` against - exactly one of the three
    fields is ever set (payload shape validated by the router, same
    "exactly one of N fields" convention `PointRef`/`PlaneRef` already
    establish - see either's own docstring):
    - `plane_ref`: any `PlaneRef` (a Body face, a fixed reference plane, or
      an existing Plane feature) - reused verbatim rather than inventing a
      narrower "just the fixed/existing-Plane cases" type, since a Body
      face is just as valid a cutting plane for a Split as it is for a
      Mirror.
    - `surface_feature_id`: an existing, already-created `SurfaceFeature` in
      this Part (built ahead of time via New > Feature > Surfacing > Extrude
      Surface, with a real closed profile) - the reason `SurfaceFeature`
      exists as a real, reusable Feature rather than a throwaway internal
      helper (see its own docstring's explicit "A Split feature ... is the
      reason this exists"). Lets a Split cut along a Sketch-derived,
      potentially non-planar cutting tool, not just a flat plane.
    - `sketch_line_ref`: a single connectable-curve Sketch entity (Line,
      Arc, EllipseArc, or Spline - see `app.document.split.
      CONNECTABLE_CURVE_ENTITY_TYPES`), used directly with no backing
      SurfaceFeature ever created - an "infinite" cutting surface extruded
      normal to the entity's own host Sketch plane, assumed automatically
      (no direction override: there is no persisted Feature for one to
      attach to). This is the guided flow's own replacement for what used
      to be an inline "New Surface" mini-step that silently persisted a
      real SurfaceFeature as a side effect of picking a Sketch as a Split
      tool - picking a raw sketch curve now resolves immediately instead.

    Resolved to an oversized half-space solid "block" by `app.document.
    split._split_tool_block` - see that module's own top-level docstring
    for why a manually-built block (rather than `BRepAlgoAPI_Splitter`/
    `BOPAlgo`) is what actually performs the split."""

    plane_ref: PlaneRef | None = None
    surface_feature_id: str | None = None
    sketch_line_ref: SketchEntityRef | None = None


@dataclass
class SplitFeature(Feature):
    """Boolean family, fourth/last entry (Merge/Subtract/Common came
    first): divides `target_body_id`'s current shape into two independent,
    surviving Bodies along `tool` (a Plane or an existing Surface - see
    `SplitToolRef`'s own docstring), via `app.document.split.resolve_split_
    pieces`. Unlike Merge/Boolean (which combine 2+ already-existing
    Bodies), Split takes exactly one target and produces exactly two
    outputs from it - both pieces are registered back under `target_body_
    id` itself via `_register_solids` (see `app.document.extrude.compute_
    part_bodies`'s own `SplitFeature` branch), yielding `target_body_id#0`/
    `target_body_id#1` the same way any other multi-solid-producing
    operation in this codebase does (Boss over a multi-profile Sketch, a
    Cut that severs a Body in two, ...) - there is no third "consume vs
    keep" choice the way `BooleanFeature.consume_tool_bodies` has, since
    both halves of a Split always survive.

    Deliberately does not build on `BRepAlgoAPI_Splitter`/`BOPAlgo` (not
    confirmed available in this project's pinned pythonocc-core build) -
    see `app.document.split`'s own top-level docstring for the oversized-
    half-space-block technique this uses instead, built from `target_body_
    id`'s own `Bnd_Box` so it stays robust for a cutting Plane/Surface at
    any orientation relative to the target Body, not just one aligned with
    its bounding-box axes."""

    id: str
    target_body_id: str
    tool: SplitToolRef

    @property
    def type(self) -> str:
        return "split"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class SurfaceFeature(Feature):
    """Extrudes the Sketch wire referenced by `sketch_feature_id` - open or
    closed - into a non-solid `TopoDS_Shell` via OCCT `BRepPrimAPI_
    MakePrism` applied directly to the wire rather than to a face (see
    `app.document.surface.resolve_surface_from_bodies`) - "Extrude but a
    shell instead of a solid": no Boss/Cut, no `target_body_ids`, this
    Feature only ever mints a brand-new, standalone Surface of its own. A
    Split feature (separate, upcoming work) is the reason this exists as a
    real, reusable Feature rather than a throwaway internal helper.

    `start_distance`/`end_distance` share `ExtrudeFeature`'s own signed-
    distance-from-the-sketch-plane convention exactly (see that class's own
    docstring) - the surface spans from `start_distance` to `end_distance`
    along `direction_ref`.

    `direction_ref` reuses `AxisRef` (direction only) (an edge, a
    Sketch Line, or a fixed world axis - see that type's own docstring)
    rather than inventing a new reference type; `None` (the default)
    extrudes normal to the backing Sketch's own host plane, matching
    `ExtrudeFeature`'s implicit direction.

    `profile_refs` mirrors `ExtrudeFeature.profile_refs` exactly - narrows
    a MultiProfile Sketch down to specific outer profile(s) via
    `app.document.extrude.select_profiles`; empty (the default) uses every
    detected outer profile. Only meaningful when the backing Sketch's
    detected geometry is a closed profile (or MultiProfile) - a single open
    chain has no profile-selection concept of its own (mirrors
    `app.document.loft`'s identical, more conservative open-chain scoping),
    so this field is simply inert whenever the Sketch resolves to an open
    wire instead."""

    id: str
    sketch_feature_id: str
    start_distance: float
    end_distance: float
    direction_ref: AxisRef | None = None
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class PlanarSurfaceFeature(Feature):
    """Phase 1 surfacing package: the simplest of five new surface-producing
    tools (Revolve/Swept/Loft/Ruled Surface are the other four) - a flat
    face straight from the closed Profile of the SketchFeature referenced by
    `sketch_feature_id`, via `app.document.extrude.face_for_profile`
    verbatim (already handles inner-loop holes) - no prism/revolve/sweep
    transform of any kind, unlike every other geometry-producing Feature in
    this codebase.

    Unlike `SurfaceFeature`, there is no open-chain fallback - a genuinely
    closed profile is required at create time (see `app.document.router.
    _require_closed_sketch_feature`, the same strict gate Extrude/Revolve/
    Sweep already use) - `BRepBuilderAPI_MakeFace` needs a real closed wire
    to build a face from. `profile_refs` mirrors `ExtrudeFeature.profile_
    refs` exactly - a MultiProfile Sketch produces one face per selected
    outer profile, combined into a `TopoDS_Compound` when more than one is
    selected.

    Unlike `SurfaceFeature` (which resolves lazily), this Feature - like the
    other four in this package - resolves eagerly at create/update time (see
    `app.document.planar_surface.resolve_planar_surface`), matching this
    codebase's dominant fail-closed convention (Revolve/Loft/Sweep/Fillet/
    Chamfer/Mirror/Pattern/Merge/Boolean/Split all do this already)."""

    id: str
    sketch_feature_id: str
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "planar_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class RevolveSurfaceFeature(Feature):
    """Phase 1 surfacing package: the Revolve-Surface counterpart of
    `SurfaceFeature` - revolves the Sketch wire referenced by `sketch_
    feature_id` (closed profile or, mirroring `SurfaceFeature`'s own
    tolerance, a single open chain) around `axis` (an `AxisRef`, the same
    rules as `RevolveFeature.axis`) by
    `angle` degrees, via OCCT `BRepPrimAPI_MakeRevol` applied directly to
    the wire rather than to a face (see `app.document.revolve_surface.
    resolve_revolve_surface_from_bodies`) - revolve-of-a-wire produces a
    `TopoDS_Shell`, revolve-of-a-face (`RevolveFeature`'s own construction)
    produces a `TopoDS_Solid`. No Boss/Cut, no `target_body_ids` - always a
    brand-new, standalone Surface, same as `SurfaceFeature`.

    `profile_refs` mirrors `RevolveFeature.profile_refs` exactly - only
    meaningful on the closed-profile path, inert (ignored) when the backing
    Sketch resolves to a single open wire instead, same as `SurfaceFeature.
    profile_refs`'s identical scoping.

    Resolves eagerly at create/update time (see `app.document.revolve_
    surface.resolve_revolve_surface`) - see `PlanarSurfaceFeature`'s own
    docstring for why this differs from `SurfaceFeature`'s own lazy-only
    convention."""

    id: str
    sketch_feature_id: str
    axis: AxisRef
    angle: float
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "revolve_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class SweptSurfaceFeature(Feature):
    """Phase 1 surfacing package: the Swept-Surface counterpart of
    `SweepFeature` - sweeps the closed Profile of the SketchFeature
    referenced by `sketch_feature_id` along `path_refs` (an ordered,
    possibly cross-Sketch chain of Line/Arc/Circle/Ellipse/Spline
    references, identical shape to `SweepFeature.path_refs`) via OCCT
    `BRepOffsetAPI_MakePipeShell`, deliberately never calling `.MakeSolid()`
    (the step that caps a pipe's ends into a solid - see `app.document.
    swept_surface.resolve_swept_surface_from_bodies`) so the result is an
    open `TopoDS_Shell` instead of a solid. No Boss/Cut, no `target_body_
    ids` - always a brand-new, standalone Surface, same as `SurfaceFeature`.

    Unlike `RevolveSurfaceFeature`, there is no open-chain fallback here - a
    genuinely closed profile is required at create time (same strict
    `_require_closed_sketch_feature` gate `PlanarSurfaceFeature` uses) -
    `BRepOffsetAPI_MakePipeShell.Add` needs a real wire to sweep, and an
    "open profile swept into an open shell" has no established meaning.

    v1 scope: a profile with inner loops (holes) is rejected outright
    (`swept_surface_holes_unsupported`, mirroring `app.document.loft`'s own
    "profile with holes is not supported (v1 scope)" guard) -
    `SweepFeature`'s own hollow-profile handling boolean-cuts two
    independently swept *solids* together, which has no shell equivalent.

    Resolves eagerly at create/update time (see `app.document.swept_surface.
    resolve_swept_surface`) - see `PlanarSurfaceFeature`'s own docstring for
    why this differs from `SurfaceFeature`'s own lazy-only convention."""

    id: str
    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRef]
    profile_refs: list[SketchEntityRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "swept_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class FillSurfaceFeature(Feature):
    """A single surface filling the closed loop formed by `boundary_refs`
    (2-4 entries, each independently a Sketch entity, a Body edge, or a
    Curve feature - see `SketchOrEdgeRef`) via OCCT `BRepOffsetAPI_
    MakeFilling`. This is the "curve as a surface boundary" tool: unlike
    `LoftSurfaceFeature` (which has no guide-curve concept and shapes a
    surface between whole cross-section profiles), Fill Surface's inputs are
    the boundary curves themselves, in any mix of sketch geometry, existing
    Body edges, and Helix/Intersection curves - e.g. filling a surface
    bounded by two intersection curves and two sketch lines.

    Boundary entries must chain end-to-end into a single closed loop (same
    endpoint-coincidence chaining `app.document.sweep.resolve_path_wire`
    already does for Sweep/Swept-Surface paths - reused here, not
    reimplemented) - a disconnected or open set of boundaries is rejected
    at create/update time. No Boss/Cut, no `target_body_ids` - always a
    brand-new, standalone Surface, same as `SurfaceFeature`.

    Resolves eagerly at create/update time (see `app.document.fill_surface.
    resolve_fill_surface`), same reasoning `PlanarSurfaceFeature`'s own
    docstring gives for every other zero-history surface feature."""

    id: str
    boundary_refs: list[SketchOrEdgeRef] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "fill_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


class PatternType(str, Enum):
    """Pattern/Mirror scoping's Phase 4 (`docs/pattern-mirror-scope.md`
    §2.3/§4): which construction method a `PatternFeature` uses - mirrors
    `PlaneType`'s "one dataclass, many construction methods" precedent
    rather than splitting Rectangular/Circular into two Feature types (see
    `docs/didsa-longterm-vision-and-model.md` §6's explicit decision
    against giving patterns their own family of semantic sub-types).
    Defaults to `RECTANGULAR` so every Phase-2-created `PatternFeature`
    (persisted before this field existed) round-trips unchanged - see
    `app.document.native_format`'s own `.get("pattern_type", ...)`
    fallback."""

    RECTANGULAR = "rectangular"
    CIRCULAR = "circular"


class PatternOrientationMode(str, Enum):
    """How each Circular Pattern instance is oriented as it orbits the
    axis - mirrors `ThicknessDirection`'s str-Enum pattern. Ignored for
    Rectangular patterns (a pure translation never re-orients anything).

    - `ROTATE_WITH_PATTERN` (the default - so every Pattern persisted
      before this field existed round-trips unchanged): the whole seed is
      rigidly rotated about the axis per instance
      (`gp_Trsf.SetRotation`), position *and* local orientation together.
    - `MAINTAIN_ORIENTATION`: only the seed's centroid orbits the axis;
      each copy is a pure translation of the seed, so its local rotation
      stays identical to the seed's (no spin).
    - `RADIAL_TO_AXIS`: each copy keeps the same attitude relative to the
      axis that the seed has (a body-local direction that points at the
      axis on the seed points at the axis on every copy). This is
      geometrically identical to `ROTATE_WITH_PATTERN` - see
      `app.document.pattern._circular_instances` for why - and is kept as
      its own value purely as a user-facing label."""

    ROTATE_WITH_PATTERN = "rotate_with_pattern"
    MAINTAIN_ORIENTATION = "maintain_orientation"
    RADIAL_TO_AXIS = "radial_to_axis"


@dataclass
class PatternFeature(Feature):
    """Pattern/Mirror scoping's Phase 2/4 (`docs/pattern-mirror-scope.md`
    §2.2/§2.3/§4): one `PatternFeature` type covers both Rectangular and
    Circular patterns via `pattern_type` (mirrors `CreatePlaneFeature`'s own
    "one dataclass, many construction methods" precedent) - repeats the
    Body named in `source_body_ids` either:
    - **Rectangular** (`pattern_type=RECTANGULAR`, the default - Phase 2):
      along `direction_1` (`count_1` instances, `spacing_1` apart) and, if
      `direction_2` is set, crossed with `direction_2` (`count_2` instances,
      `spacing_2` apart) for a 2D grid, via OCCT `gp_Trsf.SetTranslation`
      per instance. `reverse_1`/`reverse_2` flip their respective direction
      before use. The flattened linear index for instance `(i, j)` is
      `i * count_2 + j` (row-major).
    - **Circular** (`pattern_type=CIRCULAR` - Phase 4): `count_angular`
      instances spaced evenly across `angle_total` degrees (default 360 -
      a full revolution) around `axis` (an `AxisRef`), via OCCT
      `gp_Trsf.SetRotation(gp_Ax1, angle)` per instance - the per-instance
      angular step is `angle_total / count_angular` (so a full-360 pattern
      distributes evenly around the circle with no overlapping duplicate at
      both 0° and 360°). `reverse_angular` flips the rotation direction.
      The linear index is simply `count_angular`'s own iteration index `i`
      (no second dimension - `count_2`/`direction_2` are meaningless here).

    Both construction methods share the identical "index 0 is the untouched
    seed Body itself" convention (see `app.document.pattern.
    resolve_pattern_from_bodies`/`resolve_pattern_circular_from_bodies`):
    already registered under its own id by whichever earlier Feature
    produced it, this Feature registers only the *other* instances as
    brand-new Bodies (see `app.document.extrude.compute_part_bodies`'s own
    `PatternFeature` branch), matching every mainstream CAD tool's own
    "count includes the original" convention rather than adding a redundant
    zero-offset copy on top of the seed.

    `source_body_ids` accepts one or more entries (Phase 6 - widened from
    Phase 2/4's original exactly-one, mirroring `MirrorFeature.source_
    body_ids`'s own Phase 1 revision exactly - see `app.document.router.
    _validate_pattern_source_body_ids`). Every source shares the identical
    instance-transform grid (the same `direction_1`/`direction_2`/`axis`,
    `count_1`/`count_2`/`count_angular`, `spacing_1`/`spacing_2`,
    `reverse_1`/`reverse_2`/`reverse_angular`) - each source's own index 0
    is that source's own already-existing Body, untouched, exactly like
    the single-source case (see `app.document.pattern.resolve_pattern_
    from_bodies`, now keyed per-source). `source_feature_ids` (also Phase
    6) names Feature-tree entries as additional sources - resolved to
    their current output Body/Bodies via the same one-line `base_feature_
    id` lookup `MirrorFeature.source_feature_ids` uses (see `docs/pattern-
    mirror-scope.md` §2.8), combined with `source_body_ids` and
    deduplicated (a Body named both directly and via its own owning
    Feature is only ever patterned once).

    `tool_feature_id` (Pattern/Mirror Phase 8, `docs/pattern-mirror-scope.md`
    §2.11) is a third, mutually-exclusive seed-picking mode, mirroring
    `MirrorFeature.tool_feature_id`'s own identical shape exactly - names
    an upstream Extrude/Revolve/Sweep Feature in Cut mode, or Boss mode
    with a non-empty `target_body_ids`, mutually exclusive with `source_
    body_ids`/`source_feature_ids` and with `merge` forced away from
    `KEEP_SEPARATE` (meaningless once there's exactly one target). Index 0
    is already baked into the target (the seed Cut/Boss already ran once,
    earlier in feature order) - this mode only computes the *other*
    `count-1` transformed tool copies (same instance loop, `skip_indices`
    applies unchanged), unions them into one combined tool, and applies a
    single `BRepAlgoAPI_Cut`/`BRepAlgoAPI_Fuse` against the target - not
    `count-1` separate booleans. v1 scope: exactly one target (`target_
    body_ids[0]` of the referenced Feature) - see `app.document.pattern.
    resolve_pattern_tool_feature_from_bodies`.

    Every Rectangular-only and Circular-only field is optional/defaulted
    (not just the ones Phase 2 already had before Circular existed) -
    which fields are actually required for a given `pattern_type` is
    enforced by the router at construction time
    (`app.document.router._validate_pattern_payload`), not by this
    dataclass itself, the same "payload shape validated by the API layer,
    not encoded in the domain type" split `CreatePlaneFeature`/
    `ExtrudeFeature` already use.

    Defaults to `KEEP_SEPARATE` (see `MergeMode`) - every realized
    instance registers as its own Body. `merge=FUSE_INTO_ONE` (Phase 5)
    instead fuses every realized (non-skipped) instance plus the untouched
    seed Body together into a single Body (see `app.document.extrude.
    _fuse_realized_instances`), registered under the seed Body's own
    existing id rather than a brand-new one (mirrors `_apply_boss_or_cut`'s
    own "the fused result inherits an existing target's identity"
    convention). `skip_indices` (Phase 3) suppresses individual instances by
    their own linear index (the same `i * count_2 + j` row-major index for
    Rectangular, or the plain angular-step index for Circular, that
    `count_1`/`count_2`/`count_angular` themselves use) - a skipped index
    is filtered out before `app.document.pattern._rectangular_instances`/
    `_circular_instances` ever build a `BRepBuilderAPI_Transform` for it,
    so a skipped instance never even briefly exists as a shape (and is
    therefore never part of a `FUSE_INTO_ONE` merge either). Index `0`
    (the untouched seed Body) can never usefully appear in `skip_indices` -
    it was never going to be (re)created in the first place - so the
    router rejects it explicitly (`app.document.router.
    _validate_pattern_skip_indices`) rather than silently no-op-ing it."""

    id: str
    source_body_ids: list[str]
    # Phase 6 (§2.8/§4): Feature-tree entries as additional sources,
    # resolved to their current output Body/Bodies - see this class's own
    # docstring.
    source_feature_ids: list[str] = field(default_factory=list)
    pattern_type: PatternType = PatternType.RECTANGULAR
    # Rectangular:
    direction_1: AxisRef | None = None
    count_1: int = 1
    spacing_1: float = 0.0
    reverse_1: bool = False
    direction_2: AxisRef | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False
    # Circular:
    axis: AxisRef | None = None
    count_angular: int = 1
    angle_total: float = 360.0
    reverse_angular: bool = False
    # Per-instance orientation - see `PatternOrientationMode`'s docstring.
    orientation_mode: PatternOrientationMode = PatternOrientationMode.ROTATE_WITH_PATTERN
    # Phase 3 (both construction methods):
    skip_indices: list[int] = field(default_factory=list)
    # Phase 5 (§2.10): KEEP_SEPARATE (default) vs. FUSE_INTO_ONE.
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    # Phase 8 (§2.11): a third, mutually-exclusive seed-picking mode - see
    # this class's own docstring.
    tool_feature_id: str | None = None
    # More than one upstream Cut / Boss-into-target Feature patterned together (SOLIDWORKS "Features to Pattern" takes a list): `tool_feature_id` stays the
    # first and `extra_tool_feature_ids` holds the rest (an older file has none), so everything that only knows the single id keeps working. All of them must
    # act on the same target Body. Read the whole list through `all_tool_feature_ids`.
    extra_tool_feature_ids: list[str] = field(default_factory=list)

    @property
    def all_tool_feature_ids(self) -> list[str]:
        """Every tool Feature this Pattern repeats, in order (empty outside `tool_feature_id` mode)."""
        if self.tool_feature_id is None:
            return []
        return [self.tool_feature_id, *[f for f in self.extra_tool_feature_ids if f != self.tool_feature_id]]

    @property
    def type(self) -> str:
        return "pattern"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class ImportSourceFormat(str, Enum):
    """Which interchange format an `ImportFeature`'s own `source_data` bytes
    are - mirrors `ExtrudeType`/`SweepMode`'s str-Enum pattern. `STEP` and
    `IGES` read real B-rep geometry (`STEPControl_Reader` /
    `IGESControl_Reader`); `STL`/`OBJ`/`GLTF` are all
    triangle-soup mesh formats, decoded by `app.document.mesh_import` into
    the same `MeshData` shape `app.document.mesh_export`'s encoders produce
    on the way out, then rebuilt into a single surface-less, triangulation-
    only `TopoDS_Face` (the same convention OCCT's own STL import uses) -
    see `app.document.import_geometry` for both paths."""

    STEP = "step"
    IGES = "iges"  # F-3: a B-rep like STEP (IGESControl_Reader); often surfaces / trimmed faces rather than solids
    STL = "stl"
    OBJ = "obj"
    GLTF = "gltf"


@dataclass
class ImportFeature(Feature):
    """Brings an external file's geometry into the Part as a fixed,
    non-parametric Body (locked-in scope, AskUserQuestion round: "import as
    a dumb body, future features will be able to edit existing bodies
    (scale, move face, delete face, move body)" - this Feature itself has
    no editable parameters of its own beyond which file it wraps).

    `source_data` is the actual uploaded file's raw bytes - the true source
    of truth (there is no simpler parametric representation to derive from,
    unlike every other Feature type here), re-parsed via `app.document.
    import_geometry.resolve_import` on every recompute, matching this
    codebase's "re-derive, don't cache" philosophy. Persisted as-is (base64
    inside JSON) by both the native file format and this Feature's own
    create payload.

    Unlike Extrude/Revolve/Sweep, there is no Boss/Cut `mode` and no
    `target_body_ids` here - importing a file always starts a brand-new
    Body (mirroring a fresh Boss with an empty `target_body_ids`), never
    fuses/cuts into an existing one on its own. The imported Body can still
    be *targeted* by a later Extrude/Revolve/Sweep's own `target_body_ids`
    exactly like any other Body (see `app.document.router._validate_target_
    body_ids`, widened to accept `ImportFeature`-originated ids too) - e.g.
    "Cut my extruded solid using the imported STEP body" is a normal,
    supported combination, just expressed via the *other* Feature's own
    Cut, not this one.

    A STEP import is a real B-rep solid (whatever `STEPControl_Reader`
    transferred), usable everywhere a Body already is (Boss/Cut target,
    Fillet/Chamfer edge source, Create Plane face reference) exactly like
    an Extrude/Revolve/Sweep result - no compromise there. A mesh import
    (STL/OBJ/glTF) is a surface-less, triangulation-only shape instead (the
    same shape OCCT itself builds for a bare STL file) - sufficient for the
    requested "view, measure, model around" use case (it renders, and its
    own vertices/edges are real topology other Features can already
    reference the same way any Body's are), but not guaranteed to survive a
    Boolean operation the way a genuine B-rep solid does; no attempt is made
    here to sew/heal it into a watertight solid - that remains a real,
    separate limitation flagged for whoever needs true CSG on an ingested
    mesh next.

    Always registers as exactly one Body, keyed by this Feature's own id -
    unlike Extrude/Revolve/Sweep's Boss path, `compute_part_bodies` never
    splits an ImportFeature's result by its `TopAbs_SOLID` count (see
    `app.document.extrude`'s own ImportFeature branch): the multi-solid
    split exists for a multi-profile Sketch boss, a scenario that doesn't
    apply here, and a mesh import's own shape has no `TopoDS_Solid` at all
    to split by in the first place - splitting is skipped unconditionally
    for both source kinds instead of only when it would find nothing."""

    id: str
    source_format: ImportSourceFormat
    source_data: bytes

    @property
    def type(self) -> str:
        return "import"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class GearType(str, Enum):
    """Boss/Cut parity with `ExtrudeType` (`docs/gear-design/00-conventions.md`
    - every Feature type owns its own enum, not a shared one, matching this
    codebase's established convention even though the values are
    identical). A gear is normally Bossed as a fresh Body, but Cut is
    supported for symmetry with every other primitive-producing Feature
    (Extrude/Revolve/Sweep) - e.g. cutting a gear-shaped pocket."""

    BOSS = "boss"
    CUT = "cut"


@dataclass
class GearFeature(Feature):
    """`docs/gear-design/02-gear-feature.md`: an external or internal
    involute spur gear, built straight from parameters - no backing
    SketchFeature at all (`docs/gear-design/00-conventions.md`'s "gear
    teeth are not Sketch entities" decision), so unlike `ExtrudeFeature`
    this owns its own `plane_ref: PlaneRef` directly rather than getting a
    plane for free via an upstream Sketch. Defaults to the fixed XY plane
    at the router layer, per that same conventions doc.

    `app.document.gear_math.spur_gear_geometry` resolves `module`/
    `tooth_count`/`pressure_angle_degrees`/`profile_shift`/`backlash` into
    real dimensions; `app.document.gear` (the OCCT-dependent half) turns
    those into a solid, each tooth flank a real `Geom_BSplineCurve` (see
    conventions - the only choice that keeps STEP export genuinely
    smooth), extruded `face_width` deep along the plane's normal.

    `is_internal=True` builds an annulus (outer `outer_diameter` rim +
    inward-facing tooth boundary) as one Boss, not a separate Cut step -
    `outer_diameter` is required when `is_internal` is True, meaningless
    (and ignored) otherwise.

    Boss/Cut + `target_body_ids` follow `ExtrudeFeature`'s exact
    convention: Boss fuses into each named Body (or starts a new Body if
    empty), Cut subtracts from each named Body (non-empty required - see
    `app.document.router._validate_target_body_ids`, widened to accept a
    `GearFeature`-originated Body).

    `docs/gear-design/04-helical-herringbone-loft.md` (Workstream 4a):
    `helix_angle_degrees` (default `0.0`) adds helical teeth - the tooth
    profile twists by `app.document.gear_math.helical_twist_angle`'s own
    angle between the bottom face and the top face, built as a
    `BRepOffsetAPI_ThruSections` loft between two rotated copies of the
    ordinary straight-tooth outline (`app.document.gear._gear_outline_
    wire`, reused completely unchanged - see `app.document.gear.
    _twisted_basis`) rather than a new tooth-generation path, per that
    doc's own 2026-08-04 spike findings (loft-between-rotated-copies is
    the *primary* technique, not sweep-along-helix, which distorts the
    cross-section and was dropped). `0.0` (the default) is a plain
    straight-tooth gear, built by the exact original `BRepPrimAPI_
    MakePrism` path unchanged - `helix_angle_degrees == 0.0` is
    byte-identical to this field not existing at all, so every GearFeature
    persisted before this field existed keeps producing the exact same
    geometry.

    `herringbone` (default `False`, meaningless unless `helix_angle_
    degrees != 0.0`) replaces the single loft above with two - a helical
    half from the bottom face to the gear's own mid-plane, and a *mirrored*
    (opposite-handed) helical half from the mid-plane to the top face -
    fused into one solid, per the doc's own "mirrored, not simply twice as
    tall" definition: each half spans `face_width / 2` and only half of
    the full-face-width twist angle, meeting at zero relative twist at
    both the very top and very bottom.

    Root fillet (`root_fillet_radius`) is supported for a helical/
    herringbone tooth too (`app.document.gear._apply_root_fillet_to_loft`)
    - `BRepOffsetAPI_ThruSections`, like `BRepPrimAPI_MakePrism`, is a real
    shape-history producer, so the same "map an original wire vertex to
    its generated lateral edge, fillet that edge" idiom
    `_apply_root_fillet` already uses for a straight tooth applies here too
    (via `ThruSections.Generated()` instead of `MakePrism.Generated()`),
    just on a genuinely curved/twisted lateral edge rather than a straight
    vertical one. Same best-effort convention either way: a non-converging
    fillet at a given radius falls back to an unfilleted gear with a
    warning rather than failing the whole Feature.

    `profile_shift` is `float | None` - `None` (the default) means "auto",
    same sentinel convention `RackFeature.backing_height`/`BevelPairMember
    Spec.profile_shift` already use; an explicit value always wins.
    `gear_math.minimum_tooth_count_without_undercut`'s own predictive check
    decides whether this gear's `tooth_count` would be undercut at `0.0`
    shift; if so, `app.document.gear.resolve_gear_profile_shift` applies
    `gear_math.minimum_profile_shift_to_avoid_undercut`'s closed-form value
    instead (verified against a real `spur_gear_geometry` call first,
    falling back to `0.0` if that shift would itself yield invalid
    geometry) - so a low-tooth-count external gear no longer silently
    undercuts by default the way it did before this field could auto-
    resolve. Internal gears are exempt (their tooth points inward, not
    outward - the cutter-undercut formula doesn't apply), same as the
    `is_internal` exemption `/gear/preview`'s own undercut warning already
    carries; auto always resolves to `0.0` for one. Same "can't null a real
    value back out via Update" limitation every other Optional field here
    already has (`RackFeatureUpdate.backing_height`) - `GearFeatureUpdate`
    is a flat field, not a nested replaceable object the way `BevelPair
    MemberSpecSchema.profile_shift` is, so there is no way to distinguish
    an omitted Update field from an explicit `null` one."""

    id: str
    plane_ref: PlaneRef
    gear_type: GearType
    is_internal: bool
    module: float
    tooth_count: int
    face_width: float
    pressure_angle_degrees: float = 20.0
    profile_shift: float | None = None
    backlash: float = 0.0
    root_fillet_radius: float = 0.0
    outer_diameter: float | None = None
    target_body_ids: list[str] = field(default_factory=list)
    helix_angle_degrees: float = 0.0
    herringbone: bool = False
    # Gears-and-motion plan M1 (D3): a through bore (mm) on the gear's own
    # axis, so the gear has a round face to mate concentric to a shaft. `0.0`
    # (the default) is no bore: the original code path, untouched, and the
    # native format writes the key only when it is above zero.
    bore_diameter: float = 0.0

    # On-device feedback (herringbone/complex-gear timeout investigation):
    # how many points `app.document.gear` samples per tooth flank when
    # fitting each one's `Geom_BSplineCurve` - previously a fixed module
    # constant there, matching `01-gear-math-core.md`'s "~10-20 sampled
    # points per flank" target - lower trades tooth-flank smoothness for a
    # cheaper OCCT build, which matters most for a helical/herringbone gear
    # (two twisted `ThruSections` lofts, each
    # wire carrying `4 * tooth_count` edges, then fused) on modest
    # hardware. `12` (the default) reproduces every GearFeature persisted
    # before this field existed byte-identically.
    points_per_flank: int = 12

    @property
    def type(self) -> str:
        return "gear"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class RackType(str, Enum):
    """Boss/Cut parity with `GearType`/`ExtrudeType` - kept as its own enum
    despite identical values, matching this codebase's established
    "each Feature type owns its own enum" convention rather than reusing
    another Feature type's mode enum (`docs/gear-design/00-conventions.md`)."""

    BOSS = "boss"
    CUT = "cut"


@dataclass
class RackFeature(Feature):
    """`docs/gear-design/03-rack.md`: a standalone rack - a straight-sided
    trapezoidal-tooth profile (genuinely different math from an involute
    spur gear's curved flank, not a variant of it - see
    `app.document.gear_math`'s own OCCT-free split between
    `spur_gear_geometry`/`rack_tooth_geometry`) over a derived length,
    extruded `face_width` deep along `plane_ref`'s normal, same
    positioning convention every other gear-producing Feature here uses.

    Kept as its own Feature type rather than a `GearFeature` variant flag -
    a rack has no pitch/base/addendum/dedendum radii, no `is_internal`
    concept, and needs its own `backing_height` field a round gear has no
    use for; folding it into `GearFeature` would mean either type carrying
    fields meaningless to the other, the exact shape this project's
    "each Feature type owns its own fields" convention exists to avoid.

    `tooth_count` is the free input; overall rack length is *derived*
    (`app.document.gear_math.rack_length`), not entered - the same
    "derived, not entered" treatment `GearChainFeature`'s centre distance
    and `PlanetaryGearFeature`'s planet tooth count already get.
    `backing_height` is the solid material thickness below the tooth
    root/dedendum line, closing the toothed profile into a real closed 2D
    region before extrusion - a rack has no natural "far side" the way a
    round gear's own axis provides one, so this needs its own explicit
    field. `None` (the default) resolves to `2 * module`
    (`app.document.gear_math.default_rack_backing_height`) at build time -
    a *positive* default is required here, unlike `plane_ref`'s XY
    default: a literal `0.0` backing height would close the profile into
    a zero-area rectangle (a degenerate, invalid solid), not a valid "no
    backing" rack, so `None`-as-sentinel is used rather than a plain
    `0.0` default, which would look like a normal float but silently
    produce unbuildable geometry. Boss/Cut + `target_body_ids` follow
    `GearFeature`'s exact convention."""

    id: str
    plane_ref: PlaneRef
    rack_type: RackType
    module: float
    tooth_count: int
    face_width: float
    pressure_angle_degrees: float = 20.0
    backlash: float = 0.0
    backing_height: float | None = None
    target_body_ids: list[str] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "rack"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class LoftMode(str, Enum):
    """Boss/Cut parity with `ExtrudeType`/`SweepMode` - kept as its own enum
    despite identical values, matching this codebase's established "each
    Feature type owns its own enum" convention (`00-conventions.md`)."""

    BOSS = "boss"
    CUT = "cut"


@dataclass(frozen=True)
class LoftSection:
    """`docs/gear-design/04-helical-herringbone-loft.md` (4b): one cross-
    section of a `LoftFeature` - an existing SketchFeature's closed Profile
    (`sketch_feature_id`/`profile_refs`, exactly the same reference shape
    `SweepFeature` already uses for its own Profile, narrowed here to
    select exactly one profile per section - a Loft section is a single
    2D cross-section, not a MultiProfile). Each section may live in a
    *different* Sketch (confirmed pattern, mirrors `SweepFeature.path_refs`
    each possibly naming a different Sketch) - a Loft between two Sketches
    at different heights/planes is exactly what makes a tapered or twisted
    3D transition possible at all.

    `reference_point` (optional, a `SketchEntityRef` restricted to
    `SketchEntityType.POINT` in this section's *own* Sketch) resolves the
    still-open question the 04 doc's own 2026-08-04 spike flagged and left
    unanswered: how a user aligns/twists one section relative to another
    when `BRepOffsetAPI_ThruSections`'s own vertex correspondence
    (confirmed by that spike to ignore wire order entirely) can't be
    steered by reordering. This is resolved here as an *explicit pre-
    alignment transform*, one of the two candidates the spike itself named
    as worth investigating instead of `AddVertex`/`ParType`: if the first
    section and this section both have a `reference_point` set, this
    section's whole profile is rotated (about its own Sketch's local
    origin, in its own local (x, y) plane, before being embedded into
    world space) so its own reference point's local angle-from-origin
    matches the first section's - see `app.document.loft._resolve_section`/
    `_rotate_wire`. A section with no `reference_point` (the default) is
    never rotated - this only ever changes behaviour for a section that
    opts in, so a plain two-section Loft with no alignment picked at all
    behaves exactly as `ThruSections`' own default correspondence would
    produce unmodified.

    `alignment_point` (optional, same `SketchEntityRef`-restricted-to-
    `POINT`-in-this-section's-own-Sketch shape as `reference_point`, but a
    genuinely separate field - never conflated with it) is a second,
    independent alignment mechanism: a *translation*, not a rotation,
    applied after `reference_point`'s rotation (if any) - see
    `app.document.loft`'s own `_apply_alignment_point_translation` for the
    rule: every section's chosen point is slid, within its own plane, onto
    the first section's. It is only for that unguided "line the sections
    up" use; guide curves (`LoftFeature.guide_curves`) never move a section
    and need no alignment point. Deliberately its own field rather than
    reusing `reference_point` for this too: `reference_point`'s
    rotation-only behaviour is load-bearing for helical/herringbone gear
    teeth (`app.document.gear`'s loft-between-two-rotated-copies technique
    - a *translation* there would slide a tooth off its own gear axis,
    silently wrong), so it must never change meaning under it - the two
    fields compose (both may be set on the same section) rather than one
    superseding the other.

    `edge_ref` (on-device feedback: "loft between two edges or edge and
    sketch line"): a section may instead be a single existing Body edge
    directly - no Sketch involved at all - in which case `sketch_feature_
    id` is `None` and `profile_refs`/`reference_point`/`alignment_point`
    must all be left unset (enforced by the router). Deliberately narrow:
    an edge has no Sketch basis of its own for `reference_point`'s
    rotation or `alignment_point`'s translation to work against, so this
    doesn't attempt to extend either - a mixed Loft (one edge-only
    section, one ordinary Sketch-profile section) simply can't use them
    on the edge-only side, same restriction `RuledSurfaceFeature.sections`
    already accepts (its own router-level payload schema never exposes
    `reference_point`/`alignment_point` either - see its own docstring).
    Exactly one of `sketch_feature_id` or `edge_ref` is set, mirroring
    every other "Sketch entity or Body edge" reference this app now has
    (`SketchOrEdgeRef`) - checked by the router, not here."""

    sketch_feature_id: str | None = None
    profile_refs: list[SketchEntityRef] = field(default_factory=list)
    reference_point: SketchEntityRef | None = None
    alignment_point: SketchEntityRef | None = None
    edge_ref: SubShapeRef | None = None
    # Where this section's closed profile starts and which way it runs, so the user
    # picks the loft's connection point instead of sketching a reference point.
    # `seam_param` is a fraction (0..1) of the wire's arc length from its default
    # start; None leaves the start to the automatic alignment. `reverse` flips the
    # winding direction.
    seam_param: float | None = None
    reverse: bool = False


@dataclass
class LoftFeature(Feature):
    """`docs/gear-design/04-helical-herringbone-loft.md` (4b): a genuinely
    standalone Feature (useful on its own, not gear-specific - same
    "useful on its own" status `SweepFeature` already has), lofting a
    solid through 2+ ordered `sections` as a Gordon surface network
    (`app.document.loft_gordon`: the sections plus `guide_curves`) - the
    OCCT-dependent construction lives in `app.document.loft`, not here,
    same module split every other Feature type here already keeps.

    `ruled` selects ruled-vs-smooth spans (straight-line-interpolated
    between consecutive sections vs. a smooth spline blend) - per the 04 doc's own spike, this makes no measurable
    difference for exactly 2 sections (a spline fit through 2 points
    degenerates to the same result as a straight line), only relevant once
    3+ sections are involved.

    Boss/Cut + `target_body_ids` follow `SweepFeature`'s exact convention:
    Boss fuses into each named Body (or starts a new Body if empty), Cut
    subtracts from each named Body (non-empty required - see
    `app.document.router._validate_target_body_ids`, widened to accept a
    `LoftFeature`-originated Body).

    v1 scope, matching this project's established conservative-scoping
    convention (`FilletFeature`/`ChamferFeature`'s own docstrings): each
    section's profile must have no inner loops (holes) - lofting a
    profile-with-holes needs its own per-hole correspondence between
    sections (the exact same open "reference point per profile" problem,
    once per hole), rejected outright (`invalid_loft_section`) rather than
    silently only lofting the outer boundary and dropping the holes.

    `thickness`, when set, switches every `sections` entry away from a
    directly-solid closed-Profile loft into a thin/sheet Loft, thickened by
    this signed value (`app.document.loft.resolve_loft_from_bodies`) -
    `None` (the default) is the original closed-profile-into-solid
    behaviour, completely unchanged. `thin_from_closed_profile` picks which
    of the two thin-wall sources `thickness` applies to: `False` (default,
    the original thin-loft addition) switches every section to a single
    open chain (`app.sketch.profile.detect_open_chain`), lofted as an open
    shell and thickened into a solid; `True` keeps every section as a
    closed Profile (the same resolution the solid path uses,
    `_resolve_closed_section`), lofted as a closed *shell* (no end caps -
    `BRepOffsetAPI_ThruSections(isSolid=False, ...)` on closed wires
    produces a hollow tube) and then thickened the same way - i.e. a
    uniform-wall-thickness hollow tube between the given closed sections,
    open at both ends. `thin_from_closed_profile` is meaningless (ignored)
    when `thickness` is `None`. A `LoftFeature` never mixes open and closed
    sections, nor mixes thin-wall sources - whichever mode applies, it
    applies to every section at once, not per-section.

    `guide_curves` (optional, empty by default): any number of guide curves
    that *shape* the loft. Each guide is itself an ordered, possibly
    cross-Sketch chain of Line/Arc/Ellipse/Spline references - the shape and
    the resolution machinery (`app.document.sweep.resolve_path_wire`) of
    `SweepFeature.path_refs` - and should touch every section: the surface
    is built through the network of sections and guides
    (`app.document.loft_gordon`). A guide that misses a section by a little
    is bent to meet it and reported as a warning; one that misses by a lot,
    or stays on different edges of different sections, is a 422. Guides
    cannot be combined with `ruled`. No section needs an `alignment_point`.
    """

    id: str
    sections: list[LoftSection]
    mode: LoftMode
    ruled: bool = False
    target_body_ids: list[str] = field(default_factory=list)
    thickness: float | None = None
    thin_from_closed_profile: bool = False
    guide_curves: list[list[SketchOrEdgeRef]] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "loft"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class LoftSurfaceFeature(Feature):
    """Phase 1 surfacing package: the Loft-Surface counterpart of
    `LoftFeature` - lofts between 2+ ordered `sections` (reusing `LoftSection`
    verbatim, see that dataclass's own docstring) as a Gordon network
    (`app.document.loft_gordon`), always into an open `TopoDS_Shell` -
    unlike `LoftFeature`, there is no `thickness` field to switch between a
    closed-profile and an open-chain path (`app.document.loft_surface`'s own
    dispatcher instead *probes*: try every section as a closed Profile
    first, fall back to every section as a single open chain only if that
    fails - see that module's own docstring), and no thicken-into-a-solid
    step at all - a user wanting a solid chains the Thicken tool (Phase 2)
    onto this Feature's own output afterward. No Boss/Cut, no `target_body_
    ids` - always a brand-new, standalone Surface, same as `SurfaceFeature`.

    `ruled`/`guide_curves` mirror `LoftFeature`'s own fields exactly -
    see that dataclass's own docstring for what each does.

    Resolves eagerly at create/update time (see `app.document.loft_surface.
    resolve_loft_surface`), following `LoftFeature`'s own "always raise,
    never return None" contract rather than `SurfaceFeature`'s lazy-tolerant
    one - see `PlanarSurfaceFeature`'s own docstring for the general "why
    this differs from SurfaceFeature" reasoning."""

    id: str
    sections: list[LoftSection]
    ruled: bool = False
    guide_curves: list[list[SketchOrEdgeRef]] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "loft_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class RuledSurfaceFeature(Feature):
    """Phase 1 surfacing package: a standalone tool (its own tree entry/
    icon, exactly 2 curves, no reference-point/alignment/guide-curve UI) that
    shares `LoftSurfaceFeature`'s construction underneath - at exactly 2
    sections, `ruled=True` vs `False` produces an identical result (per
    `LoftFeature`'s own docstring: a spline fit through 2 points degenerates
    to a straight line), so the value this tool adds is purely UX: an
    exactly-2-pick tree entry with none of Loft Surface's other knobs.

    `sections` reuses `LoftSection` verbatim, but the router always
    constructs each entry with `reference_point`/`alignment_point` both
    `None` (the create/update payload schema doesn't even expose those two
    fields for a Ruled Surface's own section shape - see `schemas.
    RuledSurfaceSectionSchema`). `app.document.ruled_surface.resolve_ruled_
    surface_from_bodies` is a thin delegating wrapper, not a reimplementation
    - it builds a scratch `LoftSurfaceFeature(sections=feature.sections,
    ruled=True, guide_curves=[])` sharing this Feature's own id and calls
    `app.document.loft_surface.resolve_loft_surface_from_bodies` directly,
    discarding its own non-blocking self-intersection warnings (not
    meaningful for a 2-section ruled surface).

    Resolves eagerly at create/update time (see `app.document.ruled_surface.
    resolve_ruled_surface`) - see `PlanarSurfaceFeature`'s own docstring for
    the general "why this differs from SurfaceFeature" reasoning."""

    id: str
    sections: list[LoftSection]

    @property
    def type(self) -> str:
        return "ruled_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class ThickenFeature(Feature):
    """Phase 2 surfacing package (surface-consuming tools: Thicken/Knit
    Surfaces/Solid from Surfaces/Offset Surface follow the five surface-
    producing tools above): thickens the shell produced by the upstream
    surface-producing Feature `surface_feature_id` (any Feature whose own
    `produces == Produces.SURFACE` - `SurfaceFeature`, or any of the five
    Phase 1 tools) by `thickness` via `app.document.loft.thicken_shell_to_
    solid` (the Phase-0-extracted function `LoftFeature`'s own thin/open-
    chain path already uses - see that function's own docstring for the
    volume-sign fixup it applies) - not reimplemented here.

    `surface_feature_id` reuses the bare-Feature-id pattern `SplitFeature.
    tool.surface_feature_id` already establishes for "reference an existing
    upstream surface Feature" (see that field's own docstring) - no new
    reference type needed.

    Always mints a brand-new, standalone Body (confirmed scope decision -
    see this work package's own top-level plan) - no Boss/Cut, no `target_
    body_ids`; a user wanting to merge it into an existing Body chains the
    existing Merge/Boolean tool afterward.

    Resolves eagerly at create/update time (see `app.document.thicken.
    resolve_thicken`), following `LoftFeature`'s own "always raise, never
    return None" contract - a Thicken has exactly one required input, no
    legitimate "temporarily nothing to build" state to tolerate."""

    id: str
    surface_feature_id: str
    thickness: float

    @property
    def type(self) -> str:
        return "thicken"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class KnitSurfaceFeature(Feature):
    """Phase 2 surfacing package: sews 2+ existing upstream surface
    Features (`surface_feature_ids`, each a bare Feature id - same
    reference convention `ThickenFeature.surface_feature_id` establishes,
    just plural) into one shape via `app.document.surface_ops.sew_surfaces`
    - stops there, no `ShapeFix_Shell`/`MakeSolid` step (unlike
    `SolidFromSurfacesFeature` below, which continues that same sewn result
    on to a solid). Always produces a brand-new, standalone Surface - no
    Boss/Cut, no `target_body_ids`.

    Note for anyone extending this: `BRepBuilderAPI_Sewing.Perform()` has
    no hard failure mode the way `ThruSections`/`MakeRevol` do - it always
    produces *something*, possibly several disjoint pieces, never raising
    on its own - so this Feature's eager resolve mainly catches a stale/
    invalid `surface_feature_ids` reference (an id that no longer resolves
    to a `Produces.SURFACE` Feature), not a genuine geometric failure; a
    realistic `knit_failed` 422 is not expected to actually fire in
    practice, but the structured-error plumbing exists anyway for
    consistency with every other tool in this codebase.

    Resolves eagerly at create/update time (see `app.document.knit_surface.
    resolve_knit_surface`) - see `ThickenFeature`'s own docstring for the
    general "always raise, never return None" reasoning."""

    id: str
    surface_feature_ids: list[str] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "knit_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass
class SolidFromSurfacesFeature(Feature):
    """Phase 2 surfacing package: sews 2+ existing upstream surface
    Features (`surface_feature_ids`, same bare-Feature-id convention as
    `KnitSurfaceFeature.surface_feature_ids`) into a single watertight
    solid, generalizing `app.document.bevel`'s own proven gear-tooth-
    assembly pipeline (cited as precedent, reimplemented fresh rather than
    importing gear-specific internals - see that module's own top
    docstring): `app.document.surface_ops.sew_surfaces` -> require exactly
    one resulting `TopAbs_SHELL` -> `ShapeFix_Shell` -> `BRepBuilderAPI_
    MakeSolid` -> `BRepLib.OrientClosedSolid` -> a post-hoc `BRepCheck_
    Analyzer`/positive-volume sanity check (mirrors `app.document.move_
    face`'s own post-boolean validity-check pattern).

    A structurally-valid set of surfaces that doesn't actually sew into one
    closed shell (missing a face, a gap, ...) is the single most important
    failure path in this whole Feature - a structured 422 (`not_
    watertight`), never a silently-broken solid.

    Always mints a brand-new, standalone Body (confirmed scope decision,
    same as `ThickenFeature`) - no Boss/Cut, no `target_body_ids`.

    Resolves eagerly at create/update time (see `app.document.solid_from_
    surfaces.resolve_solid_from_surfaces`) - see `ThickenFeature`'s own
    docstring for the general "always raise, never return None"
    reasoning."""

    id: str
    surface_feature_ids: list[str] = field(default_factory=list)

    @property
    def type(self) -> str:
        return "solid_from_surfaces"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass(frozen=True)
class OffsetSourceRef:
    """Phase 2 surfacing package (`OffsetSurfaceFeature.source`): exactly
    one of two fields is ever set (payload shape validated by the router,
    same "exactly one of N fields" convention `PlaneRef`/`SplitToolRef`
    already establish - see either's own docstring):
    - `face_ref`: a Body face (`SubShapeRef`), resolved from `bodies_so_
      far` the same way `app.document.move_face`/`app.document.fillet`
      already resolve a `SubShapeRef` into a `TopoDS_Face` - offsets that
      one face into an independent new Surface, leaving the source Body
      untouched (genuinely different from `MoveFaceFeature.offset_
      distance`'s own "mutate a named subset of an existing Body's faces
      in place" - see `app.document.offset_surface`'s own module docstring
      for why that function's technique is duplicated as a literal here,
      not imported).
    - `surface_feature_id`: an existing upstream surface Feature (bare
      Feature id, same convention `ThickenFeature.surface_feature_id`
      already establishes) - must resolve to a single `TopAbs_SHELL` (a
      Compound-of-shells source, e.g. a MultiProfile `PlanarSurfaceFeature`
      result, is rejected outright - v1 scope, "offset the whole thing" is
      ambiguous per-shell for such a source)."""

    face_ref: SubShapeRef | None = None
    surface_feature_id: str | None = None


@dataclass
class OffsetSurfaceFeature(Feature):
    """Phase 2 surfacing package: offsets `source` (a Body face or an
    existing single-shell surface Feature - see `OffsetSourceRef`'s own
    docstring) by `distance` along its own outward normal, into a brand-
    new, independent Surface - via `BRepOffset_MakeOffset`, the same OCCT
    engine `MoveFaceFeature.offset_distance` mode already proved (see
    `app.document.offset_surface`'s own module docstring for why this is a
    fresh, smaller implementation rather than a generalization of that
    function - "offset a subset of faces of an existing whole Body in
    place" is a genuinely different shape from "offset one Face/Shell into
    an independent new copy").

    Always produces a brand-new, standalone Surface - no Boss/Cut, no
    `target_body_ids`.

    Resolves eagerly at create/update time (see `app.document.offset_
    surface.resolve_offset_surface`) - see `ThickenFeature`'s own docstring
    for the general "always raise, never return None" reasoning."""

    id: str
    source: OffsetSourceRef
    distance: float

    @property
    def type(self) -> str:
        return "offset_surface"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.SURFACE


@dataclass(frozen=True)
class GearGroup:
    """`docs/gear-design/05-gear-chain-and-planetary.md`: a small named
    record - `module`/`pressure_angle_degrees`/`display_color` - referenced
    by id from every `GearChainMemberSpec.group_id` rather than inlined per-
    stage. Two members can only mesh if they share a group, which is what
    makes a mismatched-module meshing pair structurally impossible to
    construct. Not a Feature (no Feature-tree entry of its own, no separate
    CRUD endpoint) - owned directly by the one `GearChainFeature` it
    belongs to (`GearChainFeature.groups`), the same "embedded record, not
    a standalone Feature" treatment `LoftSection` already gets from
    `LoftFeature`. v1 UI creates exactly one implicit group per chain
    (`00-conventions.md`), but the schema already supports 2+ groups
    without a later breaking migration - a chain with a compound join
    genuinely needs (at least) 2."""

    id: str
    module: float
    pressure_angle_degrees: float = 20.0
    display_color: str | None = None


class GearChainMemberType(str, Enum):
    """Boss/Cut-enum parity with `GearType`/`RackType` in spirit (its own
    enum, not shared - `00-conventions.md`), but this one selects a
    member's *kind* rather than Boss-vs-Cut - a `GearChainFeature` has no
    Boss/Cut concept at all (see that Feature's own docstring)."""

    EXTERNAL = "external"
    INTERNAL = "internal"
    RACK = "rack"


@dataclass(frozen=True)
class GearChainMemberSpec:
    """One physical gear/rack member - a single-gear/rack stage's own
    `GearChainStage.member`, or one of a compound stage's `compound_
    member_a`/`compound_member_b`. `group_id` resolves to one entry of the
    owning `GearChainFeature.groups` for `module`/`pressure_angle_degrees`
    - see `GearGroup`'s own docstring for why this indirection exists.
    `outer_diameter` is required when `member_type == INTERNAL`,
    meaningless (and rejected) otherwise - mirrors `GearFeature.
    outer_diameter`'s identical convention. A compound member's own
    `member_type` is restricted to `EXTERNAL`/`INTERNAL` (never `RACK` -
    a rack has no coaxial-stacking concept at all) by the router, not by
    this dataclass itself, same "payload shape validated by the API layer"
    split every other mutually-exclusive Feature field already uses."""

    member_type: GearChainMemberType
    group_id: str
    tooth_count: int
    face_width: float
    outer_diameter: float | None = None


@dataclass
class GearChainStage:
    """One stage of `GearChainFeature.stages` - a single-gear/rack stage
    (`member` set, every `compound_*` field unset) or a compound stage
    (`compound_member_a`/`compound_member_b` set, `member` unset),
    discriminated by which fields are populated - mirrors `PlaneRef`'s own
    "exactly one of N, payload shape validated by the router" convention
    rather than a redundant separate `is_compound` flag.

    `turn_angle_degrees` steers the chain segment *leaving* this stage
    (turtle-graphics style, CCW-positive, relative to the previous
    segment's own direction - see `app.document.gear_chain_math.
    resolve_chain_positions`) - geometrically inert on the chain's last
    stage (no segment leaves it); `app.document.gear_chain` rejects a
    nonzero value there rather than silently accepting a no-op, per Spike
    1's own flagged loose end (`05-gear-chain-and-planetary.md`).

    `compound_member_a` is the incoming-facing member (meshes with the
    previous stage), `compound_member_b` the outgoing-facing one (meshes
    with the next) - see `app.document.gear_chain_math.ChainStageSpec`'s
    own docstring for why this a/b assignment was picked (the doc itself
    only says the two members face opposite directions, not which field is
    which). `compound_axial_offset` is member_b's own z-start (its local
    frame's origin) measured from member_a's z=0 origin, along the shared
    shaft axis (member_a spans `[0, compound_member_a.face_width]`).
    `compound_merge` reuses `MergeMode`'s existing two values verbatim -
    Spike 2's own confirmed-sufficient finding, no new field needed -
    defaulting to `FUSE_INTO_ONE` (matches what a compound gear physically
    usually is when printed/machined, per this doc's own compound
    section), overridable to `KEEP_SEPARATE`."""

    turn_angle_degrees: float = 0.0
    member: GearChainMemberSpec | None = None
    compound_member_a: GearChainMemberSpec | None = None
    compound_member_b: GearChainMemberSpec | None = None
    compound_axial_offset: float = 0.0
    compound_merge: MergeMode = MergeMode.FUSE_INTO_ONE

    @property
    def is_compound(self) -> bool:
        return self.compound_member_a is not None


@dataclass
class GearChainFeature(Feature):
    """`docs/gear-design/05-gear-chain-and-planetary.md`: an ordered list
    of N>=2 meshing `stages` (external/internal/rack/compound), resolved in
    one pass into N (or more, for a compound stage kept separate via
    `GearChainStage.compound_merge=KEEP_SEPARATE`) positioned Bodies - the
    same `#N`-suffix convention Pattern/Mirror/Extrude already use (see
    `app.document.gear_chain.resolve_gear_chain_from_bodies`, which reuses
    `app.document.extrude._register_solids` directly rather than inventing
    a new suffix scheme), so a later Feature can still target one specific
    stage's Body individually (`00-conventions.md`).

    No backing SketchFeature (`00-conventions.md`'s "gear teeth are not
    Sketch entities" decision) - owns its own `plane_ref: PlaneRef`
    directly, same convention `GearFeature`/`RackFeature` already use; the
    turn-angle chain lives within that plane. An `internal` stage/member is
    rejected anywhere but the final stage - `05-gear-chain-and-planetary.
    md`'s own deliberate restriction (nothing meaningfully continues past a
    ring without turning into a branching, `PlanetaryGearFeature` topology)
    - enforced at the router (`app.document.router._validate_gear_chain_
    stages`), not by this dataclass.

    `groups` are this Feature's own embedded `GearGroup` records (not a
    standalone Feature type - see `GearGroup`'s own docstring); every
    stage/member's `group_id` must resolve to one of them.

    Always mints brand-new Bodies - no Boss/Cut `target_body_ids` concept
    at all (a chain is a fresh multi-body assembly, not a modification of
    an existing Body), unlike `GearFeature`/`RackFeature`/`LoftFeature`.

    `print_clearance_margin` (default 0.2mm) feeds `app.document.
    gear_chain_math.check_chain_interference`'s own non-blocking overlap/
    clearance findings (`00-conventions.md`'s validation-banner convention
    - never blocks creation)."""

    id: str
    plane_ref: PlaneRef
    groups: list[GearGroup]
    stages: list[GearChainStage]
    start_direction_degrees: float = 0.0
    print_clearance_margin: float = 0.2

    @property
    def type(self) -> str:
        return "gear_chain"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class PlanetaryGearFeature(Feature):
    """`docs/gear-design/05-gear-chain-and-planetary.md`: a branching (not
    sequential) gear topology - sun meshes every planet, every planet
    meshes the ring - kept as its own Feature type rather than folded into
    `GearChainFeature` (see that doc's own "genuinely different topology"
    reasoning). Sun/ring tooth counts are the free inputs; planet tooth
    count is *derived* (`app.document.gear_math.planetary_planet_tooth_
    count`, `N_planet = (N_ring - N_sun) / 2`), not entered - an odd or
    non-positive result means there is no valid planet gear to draw at all,
    which BLOCKS creation outright (`00-conventions.md`'s validation-banner
    exception), not a soft warning. `planet_count` is validated against
    `gear_math.validate_planetary_assembly`'s own assembly condition
    (`(sun_tooth_count + ring_tooth_count) mod planet_count == 0`) and
    interference check, both at creation/update time.

    One shared `module`/`pressure_angle_degrees`/`face_width` across
    sun/ring/planets - real planetary sets mesh across one common axial
    band and structurally require one shared module (no place for a module
    change to happen the way a chain has a compound join), so unlike
    `GearChainFeature` there is no `GearGroup` concept here at all.
    `ring_outer_diameter` is the ring's own rim diameter - required the
    same way `GearFeature.outer_diameter` is for any internal gear.

    No turn-angle/path concept - planets auto-space evenly around the sun
    at the correct radius (see `app.document.planetary_gear`). Resolves
    into N+2 positioned Bodies (sun, ring, N planets) in one pass, static/
    positioned only - no kinematics/rotation. Same "no Boss/Cut, always
    mints brand-new Bodies" shape as `GearChainFeature`."""

    id: str
    plane_ref: PlaneRef
    module: float
    sun_tooth_count: int
    ring_tooth_count: int
    planet_count: int
    face_width: float
    ring_outer_diameter: float
    pressure_angle_degrees: float = 20.0

    @property
    def type(self) -> str:
        return "planetary_gear"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


class BevelGearType(str, Enum):
    """Boss/Cut parity with `GearType`/`RackType`/`LoftMode` - kept as its
    own enum despite identical values, matching this codebase's
    established "each Feature type owns its own enum" convention
    (`00-conventions.md`)."""

    BOSS = "boss"
    CUT = "cut"


class SpiralBevelHand(str, Enum):
    """`docs/gear-design/12-spiral-bevel-gear.md`: `BevelGearFeature.
    spiral_hand`'s own type - which way a spiral bevel tooth's trace leans
    as radius decreases from the outer (back) cone toward the inner cone.
    Same two values as `app.document.bevel_math.SpiralHand` (the math
    module's own formula-level enum, `spiral_curve_offset_angle`'s `hand`
    parameter) but kept as its own separate definition here rather than an
    import - matching `BevelGearType`'s own identical-values-but-separate-
    definition precedent just above ("each Feature type owns its own enum",
    `00-conventions.md`) and keeping `models.py` free of any dependency on
    another `app.document` module, same as every other Feature dataclass
    here. `app.document.bevel` (which already imports both modules for
    other reasons) converts between the two explicitly at its own
    boundary. Meaningless unless `spiral_angle_degrees != 0.0`, mirroring
    `GearFeature.herringbone`'s own "meaningless unless helix_angle_degrees
    != 0.0" convention."""

    LEFT = "left"
    RIGHT = "right"


@dataclass
class BevelGearFeature(Feature):
    """`docs/gear-design/10-bevel-gear.md`: a standalone straight bevel
    gear - the highest-risk workstream in this project (genuinely new BRep
    shell/solid construction, no shell-from-curved-surfaces precedent
    anywhere else in this codebase - see `app.document.bevel`'s own module
    docstring). No backing SketchFeature, same "gear teeth are not Sketch
    entities" decision every other gear-family Feature type already makes
    (`00-conventions.md`) - `app.document.bevel_math.bevel_gear_geometry`
    resolves the pitch cone's own dimensions, `app.document.bevel` (the
    OCCT-dependent half) assembles the real solid.

    `pitch_cone_angle_degrees` is a **direct field**, not derived from a
    mate's tooth count - unlike `bevel_math.bevel_gear_geometry`'s own
    `mate_tooth_count`/`shaft_angle_degrees`-derived spike convenience
    (that function's own docstring), a standalone `BevelGearFeature` has
    no meshing partner to derive its own cone angle from; `11-bevel-
    pair.md`'s own future pairing system computes and sets this
    automatically when generating a mating pair together, out of scope
    here. `module`/`face_width` are both measured at the outer (large,
    back-cone) end, matching how bevel gear module is conventionally
    specified (`bevel_math.BevelGearGeometry`'s own docstring).

    Anchored via `plane_ref: PlaneRef` - the plane's origin is the cone
    apex, its normal is the gear's own primary shaft axis (`00-
    conventions.md`'s positioning convention), defaulting to the fixed XY
    plane at the router layer like every other gear-family Feature.

    Boss/Cut + `target_body_ids` follow `GearFeature`/`RackFeature`'s
    exact convention, for symmetry with every other primitive-producing
    Feature type in this codebase (`GearType`'s own docstring) - a bevel
    gear is normally Bossed as a fresh Body, but Cut (e.g. a bevel-shaped
    pocket) is supported too.

    There is no `root_fillet_radius` field at all - a bevel tooth's root
    fillet is not supported (no `BRepPrimAPI_MakePrism.Generated()`-
    equivalent vertex-tracking exists for a `ThruSections`/`Sewing`-built
    solid, the same reason `GearFeature`'s own helical/herringbone teeth
    don't support one either - see that dataclass's own docstring).

    `docs/gear-design/12-spiral-bevel-gear.md`: `spiral_angle_degrees`
    (default `0.0`, mirroring `GearFeature.helix_angle_degrees`'s own
    default) turns on the layered-constant-spiral-angle construction
    (`app.document.bevel_math.bevel_tooth_flank_sections`) once non-zero -
    `0.0` is a **literal no-op**, producing the exact same straight-bevel
    Tredgold construction this Feature always has (`app.document.bevel.
    _assemble_gear_solid`'s own `spiral_angle_degrees == 0.0` branch, byte-
    for-byte the pre-spiral code path). `spiral_hand` (default `RIGHT`,
    meaningless unless `spiral_angle_degrees != 0.0` - same "meaningless
    unless" convention as `herringbone`) picks which way the tooth trace
    leans - see `SpiralBevelHand`'s own docstring. Zerol bevel (curved
    trace, zero *net* spiral) falls out of this same family for free at
    `spiral_angle_degrees != 0.0` evaluated only at the mean radius -
    no separate field or scope line, per that doc's own "Proposed v1
    scope". Spiral bevel *pairing* is out of scope for this Feature type
    entirely (Workstream 13, `BevelPairFeature`'s own separate, later
    concern) - a standalone `BevelGearFeature` never runs the meshing-phase
    search that workstream will need."""

    id: str
    plane_ref: PlaneRef
    bevel_type: BevelGearType
    module: float
    tooth_count: int
    face_width: float
    pitch_cone_angle_degrees: float
    pressure_angle_degrees: float = 20.0
    backlash: float = 0.0
    profile_shift: float = 0.0
    target_body_ids: list[str] = field(default_factory=list)
    # Mirrors `GearFeature.points_per_flank` - a bevel tooth's spherical-
    # involute flank is at least as expensive to build as a helical one
    # (`app.document.bevel._assemble_gear_solid`'s own `4*tooth_count + 2`
    # face sew/solid/flatten pipeline), so the same accuracy/build-cost
    # tradeoff control applies here.
    points_per_flank: int = 12
    spiral_angle_degrees: float = 0.0
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT
    # See `GearFeature.bore_diameter`: a through bore on the cone axis, `0.0`
    # (the default) is no bore.
    bore_diameter: float = 0.0

    @property
    def type(self) -> str:
        return "bevel_gear"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass(frozen=True)
class BevelPairMemberSpec:
    """One physical member of a `BevelPairFeature` - the *legitimately-
    differing* per-member fields only (`docs/gear-design/11-bevel-pair.md`):
    `tooth_count` and `profile_shift` (used to balance strength between a
    small pinion and a large gear). Every other dimension (module, pressure
    angle, shaft angle, backlash, face width) is shared pair-level, flat on
    `BevelPairFeature` itself, not here - both gears physically share one
    axial band/mesh, so those can't legitimately differ between the two
    members (see that dataclass's own docstring).

    `profile_shift` is `float | None`, `None` (the default) meaning "auto" -
    same sentinel convention `RackFeature.backing_height` already
    established (`app.document.rack.rack_outline_points`'s own `backing_
    height if backing_height is not None else default_rack_backing_height
    (module)`), extended here to a genuinely pair-level auto-value instead
    of a per-feature one: `app.document.bevel_pair.resolve_bevel_pair_
    from_bodies` resolves `None` to whichever value (0.0, or a computed
    negative shift) keeps this member's own tooth tip clear of the *other*
    member's material - see `app.document.bevel_math.bevel_pair_mesh_
    interference_warning`'s own docstring for the on-device-verified
    finding this is built on (a real bevel pair's default settings can
    have genuine, measurable tooth interference that raising `pressure_
    angle_degrees` isn't the only fix for - a negative `profile_shift` on
    whichever member's tooth tip is the intruder works too, without
    touching pressure angle at all). An explicit (non-`None`) value always
    wins over the auto computation, same override-sticks convention
    `backing_height` already uses."""

    tooth_count: int
    profile_shift: float | None = None
    # `docs/gear-design/13-spiral-bevel-pair.md`: per-member, unlike `Bevel
    # PairFeature.spiral_angle_degrees` (shared - both members physically
    # mesh at one spiral angle magnitude, the same "arguably must share it"
    # reasoning `module`/`pressure_angle_degrees` already get). Hand is kept
    # per-member specifically so a real hand-of-spiral *mismatch* is
    # representable at all - the design call that doc's own "Proposed
    # auto-resolution field(s)" section left open: if hand were instead
    # derived/auto-opposite, there would be nothing left to mismatch, and
    # `bevel_math.spiral_hand_mismatch_warning`'s own compatibility check
    # would have no real input to compare. Defaults to `RIGHT` on this
    # dataclass (mirroring `BevelGearFeature.spiral_hand`'s own default) -
    # the router/client default member_1 to `RIGHT` and member_2 to `LEFT`
    # so a freshly-created pair meshes correctly out of the box, but
    # nothing stops a user from setting both the same to see (and be
    # warned about) a mismatch. Meaningless unless `BevelPairFeature.
    # spiral_angle_degrees != 0.0`, same "meaningless unless" convention
    # `SpiralBevelHand`'s own docstring already uses.
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT


@dataclass
class BevelPairFeature(Feature):
    """`docs/gear-design/11-bevel-pair.md`: automated live bevel pairing -
    exactly 2 members (`member_1`/`member_2`), deliberately narrower than
    `GearChainFeature`'s own N-stage generality (a bevel train longer than
    two gears is a rarer, geometrically unrelated case per that doc's own
    scoping reasoning) - not a generalized N-stage bevel chain.

    **Shared pair-level fields, flat on this Feature** (not a `GearGroup`
    reference - a pair always has exactly 2 members that always mesh, no
    third station for a module change to happen, unlike `GearChainFeature`):
    `module`, `pressure_angle_degrees`, `shaft_angle_degrees` (default
    90.0, pre-filled and editable, arbitrary - not restricted to 90),
    `backlash`, `face_width`.

    **Cone angles are auto-derived, not entered** - the whole point of
    automated live bevel pairing vs. `BevelGearFeature`'s own standalone
    `pitch_cone_angle_degrees` direct field (which exists specifically
    because a standalone gear has no partner to derive from). `app.
    document.bevel_pair.resolve_bevel_pair_from_bodies` calls `bevel_math.
    pitch_cone_half_angles(shaft_angle_degrees, member_1.tooth_count,
    member_2.tooth_count)` directly, then feeds each member's own resolved
    gamma into `bevel_math.bevel_gear_geometry` via its `pitch_cone_angle_
    degrees` direct-field path (not the `mate_tooth_count`-derived path -
    that one exists for `bevel_gear_geometry`'s own original spike-era
    convenience, not what a live pair needs, since this Feature already
    resolved both gammas itself in one call).

    **Positioning - apex-aligned**: both members' cone apexes coincide at
    `plane_ref`'s own origin. Member 1's axis is `plane_ref`'s own normal
    directly (identical basis to a standalone `BevelGearFeature`). Member
    2's axis is member 1's axis rotated by `shaft_angle_degrees` about
    `plane_ref`'s own `x_axis` (CCW-positive, matching `RevolveFeature.
    angle`'s own right-hand-rule convention - `00-conventions.md`) - see
    `app.document.bevel_pair._tilted_basis`.

    **No interference checking at all** - explicit simplification per the
    doc: with exactly two members that are always the intended meshing
    pair, there's no "non-adjacent stage" case for `GearChainFeature`'s own
    interference machinery to apply to.

    No backing SketchFeature (`00-conventions.md`'s "gear teeth are not
    Sketch entities" decision) - owns its own `plane_ref: PlaneRef`
    directly, defaulting to the fixed XY plane at the router layer like
    every other gear-family Feature. Always mints two brand-new Bodies (the
    same `#N`-suffix convention `GearChainFeature`/`PlanetaryGearFeature`
    already use via `_register_solids`) - no Boss/Cut `target_body_ids`
    concept at all, same shape as `GearChainFeature`/`PlanetaryGearFeature`.

    Kept fully separate from `GearChainFeature` - no bevel stage kind was
    added to the planar chain's own stage union, and `app.document.gear_
    chain`/`app.document.gear_chain_math` are untouched by this Feature.

    DXF flat-pattern export (a bevel gear's cone "unrolled" flat) is
    explicitly out of scope here - `11-bevel-pair.md` flags it as new
    geometry work belonging to `06-dxf-export.md`, not this Feature.

    `docs/gear-design/13-spiral-bevel-pair.md`: `spiral_angle_degrees`
    (default `0.0`, a literal no-op producing the exact same straight-bevel
    pair this Feature always has - `app.document.bevel_pair.resolve_bevel_
    pair_from_bodies` passes it straight through to `app.document.bevel.
    _assemble_gear_solid`'s own already-verified no-op branch, unchanged)
    is **pair-level shared**, not per-member - the design call that doc's
    own "Proposed fields" section left open, made explicitly here: both
    members physically mesh along one shared spiral trace, so this is the
    same "arguably must share it" reasoning already applied to `module`/
    `pressure_angle_degrees`/`shaft_angle_degrees`/`backlash`/`face_width`
    above, not a new precedent. Hand of spiral, by contrast, is per-member
    (`BevelPairMemberSpec.spiral_hand` - see that dataclass's own docstring
    for why) - a real hand-of-spiral *mismatch* has to be representable for
    `bevel_math.spiral_hand_mismatch_warning` to have anything to compare.
    A non-zero `spiral_angle_degrees` also turns on a real per-build
    meshing-phase search (`app.document.bevel_pair._search_meshing_phase`,
    `docs/gear-design/12-spiral-bevel-gear.md`'s own Spike C) in place of
    the fixed `+-pi/2`/`-pi/2 + pi/tooth_count_2` phase convention - see
    that module's own top-level docstring for the full algorithm and cost
    reasoning."""

    id: str
    plane_ref: PlaneRef
    module: float
    member_1: BevelPairMemberSpec
    member_2: BevelPairMemberSpec
    face_width: float
    pressure_angle_degrees: float = 20.0
    shaft_angle_degrees: float = 90.0
    backlash: float = 0.0
    # Mirrors `BevelGearFeature.points_per_flank` - applies to both
    # members' own tooth flanks (`app.document.bevel_pair.resolve_bevel_
    # pair_from_bodies` builds two full bevel solids per recompute, so this
    # matters even more here than for a standalone bevel gear).
    points_per_flank: int = 12
    spiral_angle_degrees: float = 0.0

    @property
    def type(self) -> str:
        return "bevel_pair"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class DeleteBodyFeature(Feature):
    """Direct Editing family (first entry - see `docs/direct-editing-scope.md`):
    removes every Body named in `body_ids` (1+ required - see
    `app.document.router._validate_delete_body_ids`) from the Part's Bodies
    entirely. Unlike Merge/Boolean, which combine Bodies into a new or
    existing one, this simply discards them - closest existing ancestor is
    `BooleanFeature.consume_tool_bodies`'s plain `bodies.pop(...)` removal
    (`app.document.boolean.apply_boolean_to_bodies`), generalized here to be
    the Feature's *entire* effect rather than a side option of a fold. No
    OCCT geometry of its own to construct or fail (see `app.document.
    delete_body.apply_delete_body_to_bodies`), so `produces` is NONE and
    `produces_solid_geometry` is False - a DeleteBodyFeature never
    contributes shape to the Part, only removes it. There is deliberately no
    "keep" mode: selecting the Bodies to delete IS the interaction (a
    client-side "select inverse" convenience is a UI affordance, not a
    second Feature type - see the scope doc's own reasoning)."""

    id: str
    body_ids: list[str]

    @property
    def type(self) -> str:
        return "delete_body"

    @property
    def produces_solid_geometry(self) -> bool:
        return False

    @property
    def produces(self) -> Produces:
        return Produces.NONE


@dataclass
class ScaleBodyFeature(Feature):
    """Direct Editing family, second entry (see `docs/direct-editing-
    scope.md`): uniformly scales `body_id` by `factor` about its own
    current bounding-box centre (see `app.document.scale_body._bbox_
    center` - recomputed fresh at every resolve, not a stored reference;
    v1 has no user-pickable origin - see this feature's own scope doc).
    `factor` must be > 0 (see `app.document.router._validate_scale_body_
    factor`) - zero collapses to a point, a negative factor isn't a scale.
    Modifies `body_id` in place (Fillet/Chamfer's "keep the same id"
    pattern - see `FilletFeature`'s own docstring), unlike Mirror, which
    always mints a brand-new Body. Non-uniform (independent X/Y/Z factors)
    is deferred - see `app.document.scale_body`'s own module docstring for
    why."""

    id: str
    body_id: str
    factor: float = 1.0

    @property
    def type(self) -> str:
        return "scale_body"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class MoveBodyFeature(Feature):
    """Direct Editing family, third entry (see `docs/direct-editing-
    scope.md`) - "Move/Copy Body", SolidWorks/Fusion 360's own naming for
    this single command (not two separate ones - see this package's own
    scope doc §1.3/1.4 for why translate+rotate+copy are one Feature, not
    three): translates `body_id` by `delta` (world-space XYZ) and/or
    rotates it `rotation_angle_degrees` around `rotation_axis` (a
    `AxisRef`, the same type as the Pattern/Mirror family - see
    that type's own docstring), composed rotate-then-translate (see
    `app.document.move_body`'s own module docstring for why: the axis
    reference is resolved once, against the Body's position *before* any
    translation moves it, matching SolidWorks' own composition order).
    `rotation_axis=None` (or `rotation_angle_degrees=0`) means no rotation
    at all - translate-only is the common case.

    `make_copy=False` (default) modifies `body_id` in place (Fillet/
    Chamfer's "keep the same id" pattern - see `FilletFeature`'s own
    docstring); `make_copy=True` instead mints a brand-new Body under this
    Feature's own `id` (mirrors a Mirror with a single source -
    `_register_solids`'s own un-suffixed-if-single-result convention),
    leaving `body_id` itself untouched. Named `make_copy`, not `copy` -
    `copy` collides with `pydantic.BaseModel.copy()` on this dataclass's
    own wire-schema counterpart (`MoveBodyFeatureCreate`/`Update`/
    `Response` in `app.document.schemas`), so every layer (this dataclass,
    the schemas, the wire JSON key, the client) uses `make_copy`
    consistently rather than diverging names across layers."""

    id: str
    body_id: str
    delta: tuple[float, float, float] = (0.0, 0.0, 0.0)
    rotation_axis: AxisRef | None = None
    rotation_angle_degrees: float = 0.0
    make_copy: bool = False

    @property
    def type(self) -> str:
        return "move_body"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class DeleteFaceFeature(Feature):
    """Direct Editing family, fourth entry (see `docs/direct-editing-
    scope.md`): removes every face named in `face_refs` (1+ entries, all
    sharing one Body - see `app.document.delete_face._delete_face_mixed_
    body_selection`, mirrors `FilletFeature.edge_refs`' own constraint)
    from its Body in one pass, healing the resulting opening(s) closed,
    via OCCT `BRepAlgoAPI_Defeaturing` (see `app.document.delete_face`'s
    own module docstring for why this specific tool, and its own fail-
    closed contract). Modifies the shared `body_id` in place (Fillet/
    Chamfer's "keep the same id" pattern).

    V2 (see `docs/direct-editing-scope.md`'s own "Delete Face V2 spike
    findings" section): accepts planar, cylindrical, and conical faces
    (anything else - spherical, toroidal, free-form/B-spline - is
    rejected), and 2+ faces removed together in one `Build()` call -
    confirmed via a real pythonocc-core spike that `AddFaceToRemove`
    genuinely supports both, not just the single-planar-face case v1
    originally spiked. A face selection with no well-defined single healed
    result (most commonly: a face of a primitive box/cylinder with no
    adjacent fillet/chamfer/pocket geometry to naturally close the gap, or
    two faces whose *combined* removal has nothing to heal into even
    though either alone might) fails closed with a structured 422 rather
    than silently returning an unmodified or invalid Body."""

    id: str
    face_refs: list[SubShapeRef] = field(default_factory=list)  # every entry's shape_type must be FACE

    @property
    def type(self) -> str:
        return "delete_face"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class MoveFaceFeature(Feature):
    """Direct Editing family, fifth (last) entry (see `docs/direct-
    editing-scope.md`) - moves every face named in `face_refs` (all of
    which must belong to the same Body - see `app.document.move_face.
    _move_face_mixed_body_selection`, mirrors `FilletFeature.edge_refs`'
    own single-Body constraint) by exactly one of three mutually-exclusive
    modes (payload shape validated by `app.document.router._validate_
    move_face_payload`, same "exactly one of N fields" convention
    `SplitToolRef`/`AxisRef` already establish):
    - `offset_distance`: along each face's own outward normal (positive =
      outward/adds material, negative = inward/removes material), applied
      identically to every face in `face_refs` (one shared value, mirrors
      `FilletFeature.radius`'s own "list of refs, one shared param"
      convention). V2 (see `docs/direct-editing-scope.md`'s own "Move Face
      V2" section): supports non-planar (cylindrical/conical) faces and
      2+ faces at once, via OCCT's own `BRepOffset_MakeOffset` (a genuine
      per-face variable-offset engine - see `app.document.move_face`'s own
      module docstring for why this mode specifically moved off v1's
      original prism-sweep technique and the other two modes below did
      not).
    - `delta`: an explicit world-space XYZ translation - permissive by
      design (not restricted to a face's own normal direction); only its
      component along the group's own reference face's outward normal
      actually determines whether material is added or removed, any
      tangential component shears the swept region between the group's
      old and new position. **V3** (see `docs/direct-editing-scope.md`'s
      own "Move Face V3" section): `face_refs` now accepts 1+ *connected*
      faces, swept together as one rigid group - e.g. a flat cap plus its
      own blend fillets, so a filleted feature can be translated as a
      whole (imported/non-sketch geometry's own motivating case - it has
      no Sketch to fall back to editing). Every face must be planar,
      cylindrical, or conical, and the group must contain at least one
      planar face (it anchors the Fuse-vs-Cut sign decision - a curved
      face's own "outward" is only ever locally defined, confirmed via
      spike that per-face voting across a group's curved members is
      unreliable) - **unless** it's a lone coaxial cylindrical/conical
      group (**V4**, see `docs/direct-editing-scope.md`'s own "Move Face
      V4" section): a hole or boss's own wall (optionally plus its own
      coaxial tip/counterbore faces) can be repositioned by reconstructing
      its canonical solid-of-revolution at the original and target
      positions and Fuse/Cut-ing it in and out - genuinely different
      geometry from the sweep-the-picked-profile technique above (see
      `app.document.move_face`'s own module docstring for the full
      reasoning), not an extension of it. Every coaxial cylindrical/
      conical neighbour of a picked face (e.g. a blind hole's own conical
      tip) must also be in `face_refs`, or the request fails closed
      (`move_face_group_incomplete_coaxial_chain`) rather than silently
      leaving an internal cavity; a group of 2+ faces whose own fitted
      axes don't coincide fails closed too
      (`move_face_group_axis_mismatch`). Repositioning a lone *planar*
      face by an arbitrary vector remains unsupported either way (a flat
      face alone has no "hole/boss" geometry to reconstruct).
    - `direction_ref` + `direction_distance`: along a picked edge's
      direction (`AxisRef`, direction only, as the Pattern/
      Mirror family), with the sign of `direction_distance` acting as the
      client's own "Flip direction" control (mirrors Extrude's own
      flip-via-sign convention, not a separate boolean field). **V3**/
      **V4** - same multi-face-group support/restrictions as `delta`
      above, same reasoning.

    Modifies the shared `body_id` in place (Fillet/Chamfer's "keep the
    same id" pattern). No guaranteed healing across an offset large enough
    to consume a neighbouring face for `delta`/`direction_ref` modes -
    fails closed with a structured 422 (`move_face_failed`) rather than
    producing invalid/wrong geometry; `offset_distance` mode *does*
    guarantee this (confirmed via spike, see the module docstring)."""

    id: str
    face_refs: list[SubShapeRef] = field(default_factory=list)  # every entry's shape_type must be FACE
    offset_distance: float | None = None
    delta: tuple[float, float, float] | None = None
    direction_ref: AxisRef | None = None
    direction_distance: float | None = None

    @property
    def type(self) -> str:
        return "move_face"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass
class ShellFeature(Feature):
    """Hollows the solid Body `body_id` into a thin-walled shell: every face
    named in `faces_to_remove` (1+ entries, every one a FACE ref on
    `body_id` itself - payload shape validated by `app.document.router.
    _validate_shell_faces_to_remove`, same-Body check by `app.document.
    shell._shell_mixed_body_selection`) is opened up, and every remaining
    face becomes a wall of uniform `thickness` (> 0, `app.document.router.
    _validate_shell_thickness`).

    Built via `app.document.extrude._thin_wall_solid_for_direction` - the
    exact same `BRepOffsetAPI_MakeThickSolid.MakeThickSolidByJoin` +
    `ClosingFaces` primitive (`app.document.shell_ops.thicken_capped_solid_
    to_solid`) the thin-wall Extrude path already relies on, so
    `thickness_direction` reuses `ThicknessDirection` (and that helper's
    OUTWARD/INWARD/SYMMETRIC handling) verbatim rather than inventing a
    Shell-specific enum: OUTWARD grows each wall outside the Body's
    original boundary, INWARD grows it inside (the Body's outer
    dimensions are preserved), SYMMETRIC straddles it.

    v1 scope: one uniform `thickness` for every wall - per-face thickness
    overrides are an explicit future v2 (they need OCCT's variable-offset
    shell API, not yet proven in this codebase). Modifies the shared
    `body_id` in place (Fillet/Chamfer's "keep the same id" pattern)."""

    id: str
    body_id: str
    faces_to_remove: list[SubShapeRef] = field(default_factory=list)  # every entry's shape_type must be FACE
    thickness: float = 0.0
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD

    @property
    def type(self) -> str:
        return "shell"

    @property
    def produces_solid_geometry(self) -> bool:
        return True

    @property
    def produces(self) -> Produces:
        return Produces.BODY


@dataclass(frozen=True)
class MaterialAssignment:
    """A resolved material as assigned to a Part (default) or a specific
    Body (override) - not the full material-library entry (name plus 8
    optional stress-analysis fields), which lives client-side only in the
    Flutter app's own `MaterialStore` and never needs to reach the backend.
    The backend only ever needs `name`+`density_g_cm3` (to compute mass and,
    on STEP export, to populate STEP's `material_designation`); `material_id`
    is an opaque client-library id, stored and echoed back verbatim but never
    interpreted here - it lets the client re-identify "this is the same
    material as library entry X" on reload without the backend needing to
    know anything about the client's own library schema."""

    material_id: str
    name: str
    density_g_cm3: float


@dataclass(frozen=True)
class FaceAppearance:
    """The Appearance tool (`docs/appearance-tool-scope.md` D2): a Part's own appearance for one of its faces
    (`Part.face_appearances`). `face` is a face `SubShapeRef` carrying its signature, re-found the way a fillet's edge
    is (`subshape_identity.decide_subshape`); one that can't be re-found is kept and reported, never moved."""

    face: SubShapeRef
    appearance: Appearance


@dataclass(frozen=True)
class AppearanceOverride:
    """The Appearance tool (`docs/appearance-tool-scope.md` D2): an appearance painted in an assembly, stored in the
    assembly Part (`Part.appearance_overrides`), never in the files of the parts it paints.

    `path` is an occurrence path from the owning Part (the mate convention, `#pattern:` segments allowed); `""` is
    the Whole assembly, or with `body_id` one of the assembly's own bodies. `body_id` narrows it to one body of the
    Part at `path`, `face` (whose `body_id` is the same) to one face. `scope`: None (this target), `"pattern"` (every
    copy of `pattern_id`, whose source is the last segment of `path`, including copies added later) or `"same_part"`
    (every placement of `part_id` inside this assembly at any depth; `path` is then empty). Which one wins is
    `app.document.appearance`'s rule."""

    appearance: Appearance
    path: str = ""
    body_id: str | None = None
    face: SubShapeRef | None = None
    scope: str | None = None
    pattern_id: str | None = None
    part_id: str | None = None


@dataclass(frozen=True)
class SceneOverride:
    """One entry of a scene (`docs/scenes-scope.md` D2-D4): what the scene changes about one placed instance, each field optional,
    at least one set. `path` is an occurrence path from the scene's Part (`#pattern:` copies allowed; "" = the Part's own bodies,
    which take an appearance only). `transform` is that node's LOCAL transform at its own level (the frame `Occurrence.transform`
    uses; for a pattern copy it replaces the derived one). `body_id` / `face` narrow an `appearance` to one body / face (a body or
    face never moves or hides on its own). Composition: `app.document.scene_compose`."""

    path: str
    transform: "RigidTransform | None" = None
    hidden: bool | None = None
    appearance: Appearance | None = None
    body_id: str | None = None
    face: SubShapeRef | None = None


@dataclass(frozen=True)
class SceneViewpoint:
    """Where a scene is looked at from, in its Part's frame (mm). DIDSA-VR keeps the user's own scale and only turns and places
    the model (Owner, D2)."""

    eye: tuple[float, float, float]
    target: tuple[float, float, float]
    up: tuple[float, float, float] = (0.0, 1.0, 0.0)


@dataclass
class Scene:
    """A named arrangement of an assembly (`docs/scenes-scope.md`): stored with the Part it was made in (`Part.scenes`), never its
    real state. Sparse: it lists only what it changes. `section_planes` is the flat app's `SectionPlane` JSON, kept as given."""

    id: str
    name: str
    overrides: list[SceneOverride] = field(default_factory=list)
    section_planes: list[dict] = field(default_factory=list)
    viewpoint: SceneViewpoint | None = None


@dataclass
class TreeFolder:
    """A user folder of an assembly level's tree (`docs/assembly-tree/spec.md` section 15; tree overhaul scope 14.2, #18). Display
    only: it changes nothing in geometry, mates, solving, export or a bill of materials. `occurrence_ids` are ids of the owning
    Part's own occurrences; an occurrence is in at most one folder of its Part. Placed components only: no features, mates or
    other folders."""

    id: str
    name: str
    occurrence_ids: list[str] = field(default_factory=list)


@dataclass
class Part:
    """A `.didsa` file's content: an ordered list of Features (this Part's
    own local solid-modeling history) *and*, since assembly support
    (`docs/assembly-scope.md`), an assembly structure - `occurrences`
    placing other Parts (in other files) as components, and `mates`
    constraining them. Both coexist on every Part rather than being two
    separate node kinds: exactly the NX-style "one file, features and
    assembly structure side by side" model the brainstorm settled on - a
    user models local/reference geometry (import a fixture, sketch a
    mounting boss) via `features` in the same file where they place and
    mate other Parts as components via `occurrences`/`mates`, switching
    between a "feature tools + feature tree" lens and an "assembly tools +
    assembly tree" lens on the client without ever leaving the file. A
    Part with empty `occurrences`/`mates` is indistinguishable from a
    pre-assembly Part; a Part with an empty `features` list is a pure
    assembly shell. Nothing here requires a Part to be "only" one or the
    other.

    Parts still never share Features/Sketches/Points directly, and a
    Part's own Feature history still never references another Part's
    Features/Sketches/Points - that invariant (in-context editing is
    visual-only, no persistent associative links - decision #3) is
    unchanged. What's new is `occurrences`: a *first-class*, deliberate
    reference from this Part to another Part-in-another-file, addressed by
    `Occurrence.external_ref` (an opaque relative path, never a Feature/
    Sketch/Point reference) - a different, explicitly-designed relationship
    from the one that invariant forbids, not an exception to it.

    Stage 7's locking rule: a Feature can only be edited/deleted while it
    is the LAST Feature in this list; earlier Features are permanently
    locked for this stage once something is added after them. Locking
    applies only to `features` - `occurrences`/`mates` have their own,
    independent mutation rules (Phase 5/7).

    Part Properties (MBD metadata): `part_number`/`description`/`revision`
    have a real STEP home (`product.id`/`.description`,
    `product_definition_formation.id` respectively - see
    `app.document.step_export`) and round-trip with other CAD platforms;
    `remarks`/`supplier`/`supplier_part_number` are DIDSA-CAD-only (no STEP
    AP has a schema slot for them) and are deliberately never written into a
    STEP export. `default_material`/`body_material_assignments` are this
    Part's material assignment - resolution order for a given Body is: its
    own entry in `body_material_assignments` if present, else
    `default_material`, else unassigned. All of these are plain in-memory
    Part state, exactly like `name` already is - they flow through
    `exportNative`/`import_native` the same way, with no separate
    client-side stash needed.
    """

    id: str
    name: str
    features: list[Feature] = field(default_factory=list)
    part_number: str | None = None
    description: str | None = None
    revision: str | None = None
    remarks: str | None = None
    supplier: str | None = None
    supplier_part_number: str | None = None
    default_material: MaterialAssignment | None = None
    body_material_assignments: dict[str, MaterialAssignment] = field(default_factory=dict)
    occurrences: list["Occurrence"] = field(default_factory=list)
    mates: list["Mate"] = field(default_factory=list)
    # Phase 7 (`docs/assembly-scope.md` §3 item 7): linear/circular patterns
    # of this Part's own top-level Occurrences - coexists with `occurrences`/
    # `mates` the same way every assembly-structure field on `Part` already
    # does (decision #2).
    component_patterns: list["ComponentPattern"] = field(default_factory=list)
    # The Appearance tool (`docs/appearance-tool-scope.md` D2): this Part's own look (travels with it into every
    # assembly), and what it paints as an assembly (`appearance_overrides`, see `AppearanceOverride`).
    appearance: Appearance | None = None
    body_appearances: dict[str, Appearance] = field(default_factory=dict)
    face_appearances: list[FaceAppearance] = field(default_factory=list)
    appearance_overrides: list[AppearanceOverride] = field(default_factory=list)
    # Scenes (`docs/scenes-scope.md` D1 B): named display arrangements of this Part's assembly, never its real state.
    scenes: list[Scene] = field(default_factory=list)
    # Hide / Show (`docs/touch-viewport-ux-plan.md` section 6.1): the Features the user has hidden, and which Origin items
    # are hidden. Purely cosmetic - every Body is still computed against the real history; the
    # mesh routes only flag a hidden Body. Saved in the file (`native_format._part_to_dict`).
    hidden_feature_ids: set[str] = field(default_factory=set)
    # The Bodies hidden one by one, of Features that made several (`<feature id>#0`...). A Body is hidden when its Feature is in the set
    # above or it is in this one: ask `body_visibility.body_is_hidden`, and change either only through that module.
    hidden_body_ids: set[str] = field(default_factory=set)
    # Which Origin items are hidden, each one of `ORIGIN_ITEM_IDS` (`docs/origin-scope.md` section 4.1); empty = all seven
    # shown.
    hidden_origin_items: set[str] = field(default_factory=set)
    # User folders of this Part's own level in the assembly tree (spec section 15): display only, in the folder order. Saved in the
    # file under `tree_folders`, left out when empty (`native_format._part_to_dict`).
    tree_folders: list[TreeFolder] = field(default_factory=list)

    def remove_from_tree_folders(self, occurrence_id: str) -> None:
        """An occurrence leaving this Part (a delete) leaves its folder too; the folder stays, perhaps empty."""
        for folder in self.tree_folders:
            if occurrence_id in folder.occurrence_ids:
                folder.occurrence_ids = [oid for oid in folder.occurrence_ids if oid != occurrence_id]

    def resolve_material(self, body_id: str, bodies: Mapping | None = None) -> MaterialAssignment | None:
        """The material that applies to `body_id`: its own override if one
        exists, else (a member of a fabrication) its section's, else this
        Part's own default, else `None` (unassigned) - the
        one resolution rule used identically by Measure's mass calculation,
        the mass-properties endpoint, and STEP export. `bodies`: the Part's,
        as `compute_part_bodies` gives them, which tell what a copy was made
        from: a copy of a member (Mirror, Pattern, Move Body) is of what the
        member is of."""
        if body_id not in self.body_material_assignments:
            copy = bodies.copy_of(body_id) if isinstance(bodies, PartBodies) else None
            of = copy.of if copy is not None else body_id
            if isinstance(self.get_feature(of.split("#", 1)[0]), FabricationFeature):
                from app.document.fabrication import section_material

                # A piece of a member that a cut has split goes by what the member was given.
                member = "#".join(of.split("#")[:2])
                return self.body_material_assignments.get(of) or self.material_with_section(member, section_material(self, of))
        return self.material_with_section(body_id, None)

    def material_with_section(self, body_id: str, of_section: MaterialAssignment | None) -> MaterialAssignment | None:
        """`resolve_material` where the material of the section is known already."""
        return self.body_material_assignments.get(body_id) or of_section or self.default_material

    def add_feature(self, feature: Feature) -> None:
        self.features.append(feature)

    @property
    def produces_solid_geometry(self) -> bool:
        """True once any Feature in this Part's history produces real solid
        geometry (see `Feature.produces_solid_geometry`). Kept meaning
        literally "solid" - see `produces_displayable_geometry` below for
        the broader "anything tessellatable at all" check `get_part_mesh`
        actually gates on."""
        return any(f.produces_solid_geometry for f in self.features)

    @property
    def produces_displayable_geometry(self) -> bool:
        """True once any Feature in this Part's history yields a real,
        tessellatable shape via `compute_part_bodies` - a solid Body, a
        non-solid Surface, or a standalone Curve alike (`Produces.BODY`/
        `Produces.SURFACE`/`Produces.CURVE`; a `PLANE`/`SKETCH`/`NONE`
        Feature never does). Distinct from `produces_solid_geometry` above:
        this is what `get_part_mesh` should gate its placeholder box on, so
        a Surface-only or Curve-only Part (no Extrude/Revolve/etc.) still
        gets its real geometry rendered instead of staying stuck on the
        placeholder."""
        return any(f.produces in (Produces.BODY, Produces.SURFACE, Produces.CURVE) for f in self.features)

    def is_locked(self, feature_id: str) -> bool:
        """True if `feature_id` is not the last Feature in the list (so it
        cannot be edited/deleted), or doesn't exist at all. Selection/read
        access is never restricted by this - only mutation."""
        if not self.features or self.features[-1].id != feature_id:
            return True
        return False

    def get_feature(self, feature_id: str) -> Feature | None:
        for feature in self.features:
            if feature.id == feature_id:
                return feature
        return None

    def delete_feature(self, feature_id: str) -> None:
        """Remove the last Feature. Callers must check `is_locked` first -
        this raises ValueError if asked to remove anything else, as a
        defensive double-check rather than the primary enforcement point."""
        if self.is_locked(feature_id):
            raise ValueError("Only the last Feature in a Part can be deleted")
        self.features.pop()
        self.hidden_feature_ids.discard(feature_id)
        self.forget_hidden_bodies({feature_id})

    def delete_features(self, feature_ids: set[str]) -> list[Feature]:
        """B2: deletes exactly the Features named in `feature_ids` (in their
        original relative order), leaving every other Feature untouched in
        its original relative order too - the only way to remove a locked
        Feature, since removing it always also requires removing every
        Feature that actually depends on it being in the history.

        `feature_ids` is expected to already be a real dependency-graph
        transitive-dependents closure (see
        `app.document.graph.transitive_dependents`, called by
        `app.document.router.delete_feature_cascade` before this) - this
        method itself has no graph knowledge and does no closure
        computation of its own, it just partitions `self.features` by
        membership in the given id set. Replaces the pre-B2
        `delete_feature_cascade`, which deleted `feature_id` and everything
        *after it in the list* - correct only by coincidence for every
        pre-A1 scenario where list order and dependency order happened to
        coincide, and wrong as soon as a Feature could depend on something
        other than its immediate predecessor (A1's `target_body_ids`).

        Returns the deleted Features (in their original order) so callers
        can clean up anything each one owns - e.g. each SketchFeature's
        underlying Sketch."""
        deleted = [f for f in self.features if f.id in feature_ids]
        self.features = [f for f in self.features if f.id not in feature_ids]
        self.hidden_feature_ids -= feature_ids
        self.forget_hidden_bodies(feature_ids)
        return deleted

    def forget_hidden_bodies(self, feature_ids: set[str]) -> None:
        """Takes every Body of these Features out of `hidden_body_ids` (the id up to `#` is the Feature's: `graph.base_feature_id`)."""
        self.hidden_body_ids = {bid for bid in self.hidden_body_ids if bid.split("#", 1)[0] not in feature_ids}


@dataclass(frozen=True)
class RigidTransform:
    """Assembly support's placement primitive: an Occurrence's position in
    its parent Assembly's coordinate space, as a translation plus an axis-
    angle rotation about the Occurrence's own origin, applied rotate-then-
    translate - the identical composition order `MoveBodyFeature` already
    uses (see that class's own docstring: "matching SolidWorks' own
    composition order"), kept consistent across the codebase rather than
    introducing a second rotation convention.

    Unlike `MoveBodyFeature.rotation_axis` (an `AxisRef` - an axis
    *derived* from existing Body/Sketch geometry), a `RigidTransform`'s
    `rotation_axis` is a free unit-vector direction in the parent's
    coordinate space, not resolved from any geometry - an Occurrence's
    placement is arbitrary, not pinned to a reference feature. Stored as
    axis-angle (not a quaternion) for this same MoveBodyFeature-consistency
    reason; the assembly mate solver (`app.document.assembly_solver`,
    Phase 6) converts to/from quaternion only at its own SolveSpace FFI
    boundary, never in this wire type."""

    translation: tuple[float, float, float] = (0.0, 0.0, 0.0)
    rotation_axis: tuple[float, float, float] = (0.0, 0.0, 1.0)
    rotation_angle_degrees: float = 0.0

    @staticmethod
    def identity() -> "RigidTransform":
        return RigidTransform()


class MateType(str, Enum):
    """Assembly support's basic mate set (`docs/assembly-scope.md`) - the
    five industry-standard mates available immediately; more complex mates
    (gear, cam, path, symmetry, width, limit) are explicitly out of scope
    for this pass, added later the same way `PatternType`/`PlaneType` grew
    new members without disturbing existing ones."""

    COINCIDENT = "coincident"
    CONCENTRIC = "concentric"
    PARALLEL = "parallel"
    DISTANCE = "distance"
    ANGLE = "angle"
    # Coupler ("motion") mates (`docs/gears-and-motion-plan.md` 3.3): they do not place anything, they keep a relation between the
    # MOVES of two parts (see `app.document.coupler`). `value` is the ratio / travel per turn / lead, `secondary_flip` the sense.
    GEAR = "gear"
    RACK_PINION = "rack_pinion"
    SCREW = "screw"
    # Limit mates (`docs/limit-mates-scope.md`): a distance / angle kept between `limit_min` and `limit_max` instead of at one value.
    # They place nothing and are inequalities: a solve holds one at its nearest bound only while it would otherwise be violated.
    LIMIT_DISTANCE = "limit_distance"
    LIMIT_ANGLE = "limit_angle"


COUPLER_TYPES = (MateType.GEAR, MateType.RACK_PINION, MateType.SCREW)
LIMIT_TYPES = (MateType.LIMIT_DISTANCE, MateType.LIMIT_ANGLE)


# `Mate.alignment` values (`docs/mate-solution-choice-plan.md`): whether the driven direction points the same way as the fixed one.
MATE_ALIGNED = "aligned"
MATE_ANTI_ALIGNED = "anti_aligned"
MATE_ALIGNMENTS = (MATE_ALIGNED, MATE_ANTI_ALIGNED)
# `Mate.branch_source` values: who chose the branch (see `Mate`).
BRANCH_AUTO = "auto"
BRANCH_USER = "user"


@dataclass(frozen=True)
class MidplaneRef:
    """The mid-plane between two parallel plane-like references (`docs/width-mate-plan.md` §2): a Width mate's one side.
    Never stored as geometry - resolved on the fly from `a` and `b` on every solve (`create_plane.midplane_of_resolved`).
    `a` lives in the owning `MateEntityRef.occurrence_id`'s Part; `b` in `b_occurrence_id`'s Part (`None` = the same
    occurrence). Both must sit under the same top-level Occurrence."""

    a: PlaneRef
    b: PlaneRef
    b_occurrence_id: str | None = None


@dataclass(frozen=True)
class MateEntityRef:
    """One side of a Mate: which Occurrence the referenced geometry belongs
    to, plus the geometry itself. Reuses `SubShapeRef`/`PlaneRef`/`PointRef`
    verbatim - the same reference types a Feature's own parameters already
    use - since a mate references a face/edge/vertex/plane exactly the way
    an existing Feature does; only `occurrence_id` is new, since a bare
    `SubShapeRef` alone doesn't say which of possibly-many Occurrences of
    the same Part definition it belongs to. Exactly one of the five ref
    fields (`subshape_ref`/`plane_ref`/`point_ref`/`midplane`/`axis_ref`) is ever set, mirroring `PointRef`/`PlaneRef`'s own established
    "exactly one of N fields, payload shape validated by the router"
    convention."""

    occurrence_id: str
    subshape_ref: SubShapeRef | None = None
    plane_ref: PlaneRef | None = None
    point_ref: PointRef | None = None
    midplane: MidplaneRef | None = None
    # An axis (`docs/origin-scope.md` section 4.1): an Origin axis, an edge, a cylindrical face or a Sketch Line; it resolves
    # the way a straight edge does (`assembly_solver._resolve_local_geometry`).
    axis_ref: AxisRef | None = None


@dataclass
class Mate:
    """A constraint between two Occurrences' geometry, of one of the five
    `MateType`s. `value` is the distance (mm, never negative: the side of a
    DISTANCE is `secondary_flip`) for `DISTANCE` or the angle
    (degrees) for `ANGLE`, unused otherwise. Solving (turning a Mate into a resolved `RigidTransform`
    for the Occurrences it references) is `app.document.assembly_solver`'s
    job (Phase 6), not this dataclass's - this is data only, mirroring how
    a Feature's own dataclass never resolves its own geometry either.

    Most mates have several separate placements that satisfy them exactly (the "root identification problem"):
    two directions can be parallel the same way or opposite ways, a DISTANCE can sit on either side of its face.
    The mate stores which one it means (`docs/mate-solution-choice-plan.md`), so a later solve or drag can never land
    on another:
    - `alignment`: `"aligned"` / `"anti_aligned"`, whether the driven direction (face normal or axis) points the same
      way as the fixed one (COINCIDENT plane-plane, CONCENTRIC and edge-edge COINCIDENT, PARALLEL, DISTANCE
      plane-plane and axis-axis);
    - `secondary_flip`: the second binary choice - the SIDE of a DISTANCE plane/point mate (False = the offset runs along
      the fixed plane's +normal, True = along -normal), the spin half-turn of a CONCENTRIC with rotation locked, or the
      supplement of an ANGLE;
    `None` means "Closest": resolved from the pose the first solve starts from (`assembly_solver.resolve_branch`) and
    then written back. A field a mate's geometry does not use stays `None`.

    `branch_source` says who chose the branch: `"auto"` (Closest resolved it, or a legacy `flipped=False` default) or
    `"user"` (the user set Aligned / Flip side explicitly). When a NEW mate can only be met if an earlier mate sits on its
    other branch, only `auto` branches are offered for an automatic change - and only with the user's confirmation
    (`assembly_group.search_branch_changes`); a `user` branch is reported, never moved.

    `flipped` is the DEPRECATED single-flag form of these, kept readable/writable for one release: for COINCIDENT
    plane-plane `flipped=True` means `alignment == "aligned"`, for ANGLE it is `secondary_flip`; CONCENTRIC / PARALLEL /
    DISTANCE never used it. It is kept in step with the two fields (`sync_flipped`).

    Test report item 4: `allow_rotation`, `CONCENTRIC`-only (ignored by every
    other `MateType`, same "meaningful for a subset of types" precedent
    `value` itself already sets for `DISTANCE`/`ANGLE`). A plain CONCENTRIC
    mate only ever locks two axes onto one line (`assembly_solver`'s own
    `_add_mate_constraints`) - rotation about, and translation along, the
    shared axis both stay free, a deliberate v1 simplification that module's
    own docstring already documents. Defaults `True` (free spin) so every
    pre-existing Mate - authored before this field existed - keeps behaving
    exactly as it always has; setting it `False` additionally locks spin
    about the shared axis (see `assembly_solver._add_mate_constraints`'s
    CONCENTRIC branch for how, and that module's own docstring for why this
    is a canonical-phase lock, not a "freeze wherever it currently is"
    one)."""

    id: str
    type: MateType
    references: list[MateEntityRef] = field(default_factory=list)
    value: float | None = None
    flipped: bool = False
    suppressed: bool = False
    allow_rotation: bool = True
    alignment: str | None = None
    secondary_flip: bool | None = None
    branch_source: str = "auto"
    # LIMIT_DISTANCE / LIMIT_ANGLE only (mm / degrees; either may be None = one-sided, never both): the measured value
    # (`app.document.limit`) stays within [limit_min, limit_max].
    limit_min: float | None = None
    limit_max: float | None = None


@dataclass
class Occurrence:
    """One placed instance of another Part (in another file) inside this
    Part's assembly structure (see `Part`'s own docstring for why
    `occurrences`/`mates` live directly on `Part` rather than on a
    separate composite type). The definition/instance split an assembly
    needs that a bare `Document.parts` dict alone doesn't give: the same
    Part definition can appear as several Occurrences, each with its own
    `transform`, while sharing one underlying feature history and one
    `app.document.body_cache` entry (keyed by part id, unaffected by how
    many Occurrences reference it - so N occurrences of one definition
    trigger one recompute, not N).

    `external_ref` is this Occurrence's target, expressed the same way
    `MaterialAssignment.material_id` already is (see that field's own
    docstring): an opaque, client-owned string - a relative file path,
    for DIDSA-CAD's multi-file assembly model - that this backend stores
    and echoes back verbatim and never parses or resolves itself. This
    backend has no filesystem/SAF access at all (`docs/assembly-scope.md`);
    resolving `external_ref` into a real Part is entirely the client's
    job, done before it ever sends a composed graph to this backend.

    `part_id` is `str | None`, not required - the session-local id (a key
    into this Document's own `parts` dict) of whichever Part `external_ref`
    has been resolved to, valid for *this* editing session only. It IS
    round-tripped through `native_format.py`, but only ever as a same-
    payload cross-reference (wire key `"resolved_part_id"`,
    `_occurrence_to_dict`/`_occurrence_from_dict`): `import_native`
    trusts a `resolved_part_id` only when it actually matches another
    Part's `id` present in that *same* import payload (a two-pass build -
    every Part first, then every Occurrence's cross-reference validated
    against that set), never a bare stored path. This is exactly what lets
    the client's compose step (`docs/assembly-scope.md`) build one combined
    `/import/native` payload out of N resolved `.didsa` files - each file's
    own parsed Part keeps its own persisted `id` unchanged (the client's
    compose step, `AssemblyGraphComposer.compose`, trusts each file's
    stored id as-is and never assigns a new one - Phase 16, §2s, confirmed
    this directly rather than trusting this docstring's own prior, backwards
    "the client assigns" wording), and each Occurrence's `resolved_part_id`
    names which of those *other Parts in the same payload* it resolves to.
    A single-file save
    (`export_native(..., part_id=X)`) naturally can't have its Occurrences'
    targets satisfy this - the referenced Part lives in a different file,
    not in that solo payload - so re-opening such a file alone always
    leaves `part_id=None` regardless of what was echoed into
    `resolved_part_id` when it was last saved: never assume it survives a
    single-file save/reload round-trip on its own, only a same-session
    composed-graph one.

    `fixed` (assembly testing bug fix) is a "Fix" constraint, mirroring real
    CAD's own fixed/grounded-component convention: `True` locks this
    Occurrence's own `transform` against every mutation path that would
    otherwise drive it (the gizmo's drag-end PATCH and a Mate solve
    targeting it - `app.document.router`'s `update_occurrence_transform`/
    `solve_for_occurrence` both reject those attempts with a 422 while this
    is set), never against being referenced as the *other*, already-fixed
    side of a Mate driving some other Occurrence - `assembly_solver.py`'s own
    solve already treats every non-driven Occurrence that way regardless of
    this flag. The client auto-applies this to the very first Occurrence
    added to a Part's own assembly (`add_component.dart`'s
    `mergeComponentIntoDocument`) - a Mate-driven placement is only ever
    meaningful relative to at least one fixed reference, the same
    "first component is grounded by convention" real CAD tools apply."""

    id: str
    part_id: str | None = None
    external_ref: str | None = None
    name_override: str | None = None
    transform: RigidTransform = field(default_factory=RigidTransform)
    suppressed: bool = False
    hidden: bool = False
    fixed: bool = False
    # Bug report (assembly testing): "a colour disc that when tapped allows
    # user to select the colour of that part" - a `"#RRGGBB"` hex string
    # override for this Occurrence's own rendered color, `None` (the
    # default) meaning "no override, render with the viewport's ordinary
    # default body colour" - the same override-vs-inherit-default shape
    # `ViewPreferences.bodyColourHex` already gives every *unplaced* Body,
    # just per-Occurrence instead of global. Applies only to this
    # Occurrence's own placed instance - `app.document.router._walk` passes
    # each instance its own Occurrence's `color` directly, the same
    # per-instance (not inherited-down-the-tree) shape it already gives
    # `hidden`.
    color: str | None = None
    # Finding moved files (`docs/moved-files-scope.md` F1): the root Part id of the file this Occurrence places, kept
    # even while the Occurrence is unresolved (unlike `part_id`, which a single-file reload drops), so a client can
    # look the file up by id when `external_ref` misses (`app.document.file_lookup`). `placed_part_id` is what is
    # written: the resolved target's id when there is one, else this stored value.
    ref_part_id: str | None = None

    @property
    def placed_part_id(self) -> str | None:
        return self.part_id or self.ref_part_id


class ComponentPatternType(str, Enum):
    """Assembly support's Phase 7 (`docs/assembly-scope.md` §3 item 7):
    which construction method a `ComponentPattern` uses - mirrors
    `PatternType`'s own "one dataclass, many construction methods"
    precedent, one level up (Occurrences instead of Bodies). Named `LINEAR`/
    `CIRCULAR`, not `RECTANGULAR`/`CIRCULAR` like the body-level
    `PatternType`.

    Bug report (assembly testing): "add option for second direction when
    patterning a component in an assembly (similar to pattern body or
    feature in a part)" - `LINEAR` now optionally crosses `direction` with
    `direction_2` for a 2D grid, the same way `PatternType.RECTANGULAR`
    already crosses `direction_1`/`direction_2` (see `ComponentPattern`'s
    own docstring) - `direction_2` is simply inert (never resolved/applied)
    while `count_2 <= 1`, so this stays "LINEAR" rather than being renamed
    "RECTANGULAR": a `ComponentPattern` still has no Circular-style second
    axis concept of its own, and every existing single-direction pattern
    (`count_2` defaulting to `1`) is unaffected."""

    LINEAR = "linear"
    CIRCULAR = "circular"


@dataclass(frozen=True)
class ComponentPatternAxis:
    """A `ComponentPattern`'s circular axis: a free world-space origin point
    + direction, arbitrary and never resolved from any Body/Sketch geometry -
    mirrors `RigidTransform.rotation_axis`'s own "free unit-vector
    direction ... not resolved from any geometry" convention (see that
    field's own docstring), the correct one-level-up precedent here rather
    than `AxisRef`'s edge/face/sketch-line resolution: an Occurrence
    has no sub-shape topology of its own to reference without resolving its
    target Part's Bodies, which would reintroduce the OCCT dependency this
    whole feature is designed to avoid (`docs/assembly-scope.md` §3 item 7:
    "expanded via assembly.py's transform math only")."""

    origin: tuple[float, float, float] = (0.0, 0.0, 0.0)
    direction: tuple[float, float, float] = (0.0, 0.0, 1.0)


@dataclass
class ComponentPattern:
    """Assembly support's Phase 7 (`docs/assembly-scope.md` §3 item 7): a
    linear or circular pattern of one or more top-level Occurrences,
    repeated by `count`/`count_angular` derived *placed instances* - never
    new `Occurrence` entries in `Part.occurrences` (there is no new solid
    geometry to instance, only an existing placement to repeat, so there is
    nothing for a persisted new Occurrence to usefully own beyond a
    transform `app.document.assembly`'s pure functions already compute on
    demand). Expansion happens the same way `PatternFeature`'s own derived
    Bodies do - computed at fetch time (`GET /parts/{part_id}/
    assembly-mesh`, this pattern's own recompute-equivalent), not persisted -
    matching this codebase's "re-derive, don't cache" philosophy one level
    up: components instead of bodies, `app.document.assembly.compose`/
    `compose_chain` instead of an OCCT `gp_Trsf`.

    `source_occurrence_ids` accepts one or more entries, mirroring
    `PatternFeature.source_body_ids`'s own (Phase 6-widened) shape - each
    source's own existing placement is index 0 (untouched, never
    re-created, the exact same "count includes the original" convention
    `PatternFeature`'s own docstring documents), and every source shares
    the identical instance-transform grid (`direction`/`axis`, `count`/
    `count_angular`, `spacing`, `reverse`/`reverse_angular`). v1 scope,
    matching Phase 5/6's own identical limit (`Occurrence.transform` is
    relative to its immediate parent, and only a top-level Occurrence's
    local and world transforms coincide): every `source_occurrence_ids`
    entry must name a top-level Occurrence of the Part that owns this
    `ComponentPattern` (`app.document.router._validate_component_pattern_
    create`) - patterning an Occurrence nested inside a focused
    sub-assembly isn't attempted here, the same real, undone follow-up
    Phase 5's gizmo already carries forward.

    Every Linear-only and Circular-only field is optional/defaulted, same
    as `PatternFeature`'s identical convention - which fields are actually
    meaningful for a given `pattern_type` is a router/expansion concern
    (`app.document.assembly.expand_component_pattern_instances`), not
    encoded in this dataclass.

    Bug report (assembly testing): `direction_2`/`count_2`/`spacing_2`/
    `reverse_2` (Linear-only, mirroring `direction`/`count`/`spacing`/
    `reverse`) are the optional second direction `ComponentPatternType`'s
    own docstring describes - `direction` alone is crossed with
    `direction_2` for a 2D grid of `count * count_2` total placements
    (index 0 the untouched seed, same convention as every other index
    here), the identical `PatternFeature.direction_1`/`direction_2`
    relationship one level up. Inert (never resolved/applied) while
    `count_2 <= 1`, its default - every pattern authored before this field
    existed round-trips unchanged."""

    id: str
    source_occurrence_ids: list[str]
    pattern_type: ComponentPatternType = ComponentPatternType.LINEAR
    # Linear:
    direction: tuple[float, float, float] = (1.0, 0.0, 0.0)
    count: int = 1
    spacing: float = 0.0
    reverse: bool = False
    direction_2: tuple[float, float, float] = (0.0, 1.0, 0.0)
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False
    # Circular:
    axis: ComponentPatternAxis | None = None
    count_angular: int = 1
    angle_total: float = 360.0
    reverse_angular: bool = False
    # Phase 11 (`docs/assembly-scope.md` §6 `[9]`): mirrors `PatternFeature.
    # skip_indices` exactly - suppresses specific derived instances by the
    # same 1-based, seed-excluded index `expand_component_pattern_
    # instances` already enumerates (Linear's flattened `i * count_2 + j`,
    # row-major - the identical `PatternFeature.skip_indices` convention,
    # unaffected by `count_2 == 1` since `j` never exceeds 0 then -
    # Circular's own plain `range(1, count_angular)`), validated the same
    # way (`app.document.router._validate_pattern_skip_indices`, reused
    # verbatim).
    skip_indices: list[int] = field(default_factory=list)
    # Phase 11 (`docs/assembly-scope.md` §6 `[10]`): Circular-only - `True`
    # (default) rotates each derived instance's own orientation around
    # `axis` along with its position, the existing Phase 7 behavior. `False`
    # repositions each instance around the circle without also rotating its
    # own local orientation (e.g. patterning bolts/pins that should stay
    # upright). Ignored for `pattern_type == LINEAR` (a pure translation has
    # no rotation term to begin with).
    orient_with_rotation: bool = True
    suppressed: bool = False


@dataclass
class Document:
    """The single Document instance this stage assumes - no multi-document
    management. Owns one or more Parts (`parts`) - each already able to
    hold both local Features and assembly structure at once (see `Part`'s
    own docstring). `root_part_id` names which Part is this session's
    currently-open file, as opposed to a Part pulled in only because
    something else's `Occurrence.external_ref` resolved to it (Phase 2's
    multi-file graph compose) - optional, since a session opening a single
    plain file has no need to distinguish "the" Part from itself."""

    id: str
    parts: dict[str, Part] = field(default_factory=dict)
    root_part_id: str | None = None

    def add_part(self, name: str) -> Part:
        part = Part(id=str(uuid.uuid4()), name=name)
        self.parts[part.id] = part
        if self.root_part_id is None:
            self.root_part_id = part.id
        return part
