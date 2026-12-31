"""AI Modelling workstream 3: the locked structured-plan schema, as real
Pydantic models - see docs/ai-modelling/03-structured-plan-schema.md for
the authoritative shape/rationale this file implements.

Every step names earlier steps by `local_id` (plan-local, never a real
backend id - nothing is created against the real backend until workstream
4's translator runs for real) rather than a real `SketchEntityRef`/
`SubShapeRef` - those types don't exist yet when a plan is authored, since
the Body/Sketch-entity they'd point at hasn't been created. Every field
that would hold a real ref/id in the corresponding `...FeatureCreate`
schema (`app.document.schemas`) instead holds a plan-local `local_id`
string (or list of them) here, under the *same field name* - so a field's
name always matches its real-schema counterpart; only the value's meaning
(local_id vs. real id) differs.

Client-side mirror: `client/lib/ai/ai_plan.dart` (parsing/display only, not
re-validated there - see that file's own doc comment). System-prompt
vocabulary reference: `client/lib/ai/ai_scoping_prompt.dart`, a hand-
maintained copy of this file's shape per `docs/ai-modelling/02-scoping-
conversation.md`'s own maintenance note - a field or `kind` added here
needs a matching manual update in both, or they silently drift.
"""

from enum import Enum
from typing import Annotated, Literal, Union

from pydantic import BaseModel, ConfigDict, Field, model_validator

from app.document.models import (
    BooleanOperation,
    ExtrudeSide,
    ExtrudeType,
    FixedAxis,
    LoftMode,
    MateType,
    MergeMode,
    PatternType,
    PlaneType,
    RevolveMode,
    SweepMode,
    ThicknessDirection,
)
from app.document.schemas import ComponentPatternAxisSchema, PlaneRefSchema, PointRefSchema, SubShapeRefSchema
from app.sketch.models import Plane


class SketchStep(BaseModel):
    local_id: str
    kind: Literal["sketch"] = "sketch"
    plane: Plane | None = None
    plane_feature_id: str | None = None


class SketchPointStep(BaseModel):
    local_id: str
    kind: Literal["sketch_point"] = "sketch_point"
    sketch_feature_id: str
    x: float
    y: float


class SketchLineStep(BaseModel):
    local_id: str
    kind: Literal["sketch_line"] = "sketch_line"
    sketch_feature_id: str
    start_point_id: str
    end_point_id: str | None = None
    length: float | None = None
    # Degrees, per 00-conventions.md's "degrees for every angle" - despite
    # the real `LineCreate.angle` this ultimately drives being radians,
    # `ai_plan.py`'s handler converts before calling it. Don't pass this
    # value to a radians-expecting call unconverted.
    angle: float | None = None
    construction: bool = False


class SketchCircleStep(BaseModel):
    local_id: str
    kind: Literal["sketch_circle"] = "sketch_circle"
    sketch_feature_id: str
    center_point_id: str
    radius_point_id: str | None = None
    radius: float | None = None
    # Degrees - see `SketchLineStep.angle`'s identical note.
    angle: float | None = None
    construction: bool = False


class SketchArcStep(BaseModel):
    local_id: str
    kind: Literal["sketch_arc"] = "sketch_arc"
    sketch_feature_id: str
    center_point_id: str
    start_point_id: str
    end_point_id: str | None = None
    # Degrees - see `SketchLineStep.angle`'s identical note.
    end_angle: float | None = None
    construction: bool = False


class SketchEllipseStep(BaseModel):
    local_id: str
    kind: Literal["sketch_ellipse"] = "sketch_ellipse"
    sketch_feature_id: str
    center_point_id: str
    major_point_id: str | None = None
    major_radius: float | None = None
    # Degrees - see `SketchLineStep.angle`'s identical note.
    angle: float | None = None
    minor_radius: float
    construction: bool = False


class SketchPolygonStep(BaseModel):
    local_id: str
    kind: Literal["sketch_polygon"] = "sketch_polygon"
    sketch_feature_id: str
    center_point_id: str
    first_vertex_point_id: str
    sides: int
    construction: bool = False
    reference_circles: bool = False


class SketchSlotStep(BaseModel):
    local_id: str
    kind: Literal["sketch_slot"] = "sketch_slot"
    sketch_feature_id: str
    center1_point_id: str
    center2_point_id: str
    radius: float
    construction: bool = False


class SketchRectangleStep(BaseModel):
    local_id: str
    kind: Literal["sketch_rectangle"] = "sketch_rectangle"
    sketch_feature_id: str
    # Exactly 4 local_ids of earlier `sketch_point` steps, in order
    # (corner0 -> corner1 -> corner2 -> corner3 -> corner0) - mirrors
    # `RectangleCreate.corner_point_ids` exactly (real backend Rectangle
    # creation always references 4 existing Points, there is no
    # corner+width+height convenience at the API layer - a plan wanting a
    # rectangle must emit 4 `sketch_point` steps first).
    corner_point_ids: list[str]
    axis_aligned: bool = True
    construction: bool = False
    # Workstream "dimension-driven sketches"
    # (docs/ai-modelling/08-dimension-driven-sketches.md): purely advisory
    # - never consumed by `sketch.add_rectangle` itself (the 4 corner Points
    # already fully determine the geometry, same as before this field
    # existed). When given, the translator/dry-run validator turns it into
    # a real, non-provisional DistanceConstraint between corner0/corner1
    # (width) and corner1/corner2 (height) - the same edges `axis_aligned`
    # already pins Horizontal/Vertical, so this only adds a length to an
    # edge whose *direction* was already fixed, never a redundant/
    # conflicting constraint. `width` is corner0->corner1's own length;
    # `height` is corner1->corner2's. Left `None` (the default) leaves the
    # rectangle exactly as before - implicitly sized by its corner Points'
    # own coordinates only, no real dimension.
    width: float | None = None
    height: float | None = None


class AxisStep(BaseModel):
    """Mirrors the backend's `AxisRef` (`docs/origin-scope.md` section 9), minus its `edge_ref` / `face_ref` options - a Body edge or
    face doesn't exist at plan-authoring time, the same problem Fillet/Chamfer's edges have, and no selector heuristic has been
    designed for an axis the way one has for Fillet/Chamfer's edges (see 03's own scope note). Exactly one of the two fields must be
    set. One step for every axis field of a plan: Revolve's `axis`, Pattern's `direction_1` / `direction_2` / `axis` and Move Body's
    `rotation_axis` (a direction-only use ignores where the axis passes). `fixed_axis` is an Origin axis, through (0, 0, 0)."""

    fixed_axis: FixedAxis | None = None
    sketch_line_ref: str | None = None  # local_id of a `sketch_line` step - must be a Line, never any other entity kind


class ExtrudeStep(BaseModel):
    local_id: str
    kind: Literal["extrude"] = "extrude"
    sketch_feature_id: str
    extrude_type: ExtrudeType
    start_distance: float
    end_distance: float
    target_body_ids: list[str] = []
    # local_ids of earlier Line/Circle/Arc/Ellipse steps in the same
    # Sketch - never a `sketch_rectangle`/`sketch_polygon`/`sketch_slot`
    # step directly (the real `select_profiles` only accepts an anchor
    # entity of type Line/Circle/Arc/Ellipse/Spline/Text; a composite
    # entity's own boundary Lines are what stand in for it). Empty (the
    # default) uses every outer profile the Sketch currently has, exactly
    # like the real `ExtrudeFeatureCreate.profile_refs` default.
    profile_refs: list[str] = []
    # docs/extrude-scope.md: the same meanings and defaults as `ExtrudeFeatureCreate`. `up_to_face` (and so `end_ref`) is not offered to
    # a plan (scope section 6: a face doesn't exist at plan-authoring time). With `through_all`, `end_distance` is not used.
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD
    draft_angle: float | None = None
    draft_outward: bool = True
    direction: AxisStep | None = None
    end_type: Literal["distance", "through_all"] = "distance"
    end_side: ExtrudeSide = ExtrudeSide.POSITIVE


class RevolveStep(BaseModel):
    # No old plans (owner, 8 Dec 2026): the Sketch-Line-only `axis_ref` string is refused, not aliased. Only that key is refused: a
    # stray key of any other name is ignored here as on every other step kind.
    @model_validator(mode="before")
    @classmethod
    def _refuse_old_axis_ref(cls, data):
        if isinstance(data, dict) and "axis_ref" in data:
            raise ValueError("revolve takes `axis` ({\"sketch_line_ref\": ...} or {\"fixed_axis\": ...}); `axis_ref` is no longer accepted")
        return data

    local_id: str
    kind: Literal["revolve"] = "revolve"
    sketch_feature_id: str
    axis: AxisStep  # must lie in the Sketch's plane (the resolver refuses `axis_not_in_sketch_plane`)
    angle: float
    mode: RevolveMode
    target_body_ids: list[str] = []
    profile_refs: list[str] = []
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD


class SweepStep(BaseModel):
    local_id: str
    kind: Literal["sweep"] = "sweep"
    sketch_feature_id: str
    # local_ids of earlier Line/Arc/Ellipse steps (Spline excluded - out of
    # v1 generation scope per 00-conventions.md), at least one required. A
    # line of a `sketch_3d` step is `<local_id>/<name>-<name>`.
    path_refs: list[str]
    mode: SweepMode
    target_body_ids: list[str] = []
    profile_refs: list[str] = []
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD


class Sketch3DPlanSize(BaseModel):
    """A typed size in a `sketch_3d` step. Both kinds name two points: `length` the two ends of a line, `along` any two, with
    the `axis` the distance is measured along."""

    kind: Literal["length", "along"]
    points: list[str]
    axis: Literal["x", "y", "z"] | None = None
    value: float


class BoxFrame(BaseModel):
    """`width` along X, `height` along Y (up), `depth` along Z, from the origin. Its corners have fixed names
    (`app.document.ai_plan_sketch_3d.BOX_CORNERS`); `feet` false leaves the four bottom lines out."""

    width: float
    depth: float
    height: float
    feet: bool = True


class Sketch3DStep(BaseModel):
    """A 3D sketch (`app.sketch3d`): named points in mm and straight lines between them. A Sweep's `path_refs` names one of its
    lines as `<local_id>/<name>-<name>`."""

    local_id: str
    kind: Literal["sketch_3d"] = "sketch_3d"
    points: dict[str, tuple[float, float, float]] = {}
    lines: list[tuple[str, str]] = []
    bends: dict[str, float] = {}  # point name: radius
    sizes: list[Sketch3DPlanSize] = []
    box_frame: BoxFrame | None = None


class FabricationPlanMember(BaseModel):
    """Which lines of the sketch are of a section: `lines` "all" or a list of "<point>-<point>". `section` and `material` are names
    of the catalogue (`app.sections`); `family` its id, for a name that two have. A later entry wins for a line both name."""

    lines: str | list[str]
    section: str
    family: str | None = None
    material: str | None = None
    turn: float = 0.0  # degrees about the line


class FabricationPlanJoint(BaseModel):
    """How the members at a point meet. `type`: a joint kind of `app.fabrication.joints`. `order`: lines, as in `members`."""

    at: str
    type: str
    order: list[str] = []
    radius: float | None = None  # of a bend's middle line


class FabricationStep(BaseModel):
    """A frame of sections along the lines of a `sketch_3d` step (`app.document.ai_plan_fabrication`). A member is a body,
    named `<local_id>/<point>-<point>` where a later step asks for one."""

    local_id: str
    kind: Literal["fabrication"] = "fabrication"
    sketch: str  # the local_id of a sketch_3d step; in `POST ai-fabrication-features`, the id of the feature it became
    members: list[FabricationPlanMember]
    joints: list[FabricationPlanJoint] = []
    gap: float = 0.0  # mm between members that are cut against each other


class EdgeSelectorKind(str, Enum):
    """The four deterministic edge-selector heuristics adopted for v1
    (see 03-structured-plan-schema.md's "Open design problem" section,
    option (b)) - resolved against a Body's real, already-computed
    topology by `app.document.ai_plan_edges`, never by a second LLM call -
    plus two more (Workstream 12, `docs/ai-modelling/12-provenance-edge-
    selectors.md`) resolving a *specific single* edge by tracing it back to
    the sketch entity that produced it (via OCCT's own `.Generated()`/
    `.Modified()` shape-history query), rather than a geometric heuristic
    over the finished Body - see that doc's own "Spike findings" for the
    exact mechanics and confirmed limits per Feature type."""

    TOP_FACE_EDGES = "top_face_edges"
    BOTTOM_FACE_EDGES = "bottom_face_edges"
    VERTICAL_EDGES = "vertical_edges"
    ALL_EDGES_OF_FACE_AT_POSITION = "all_edges_of_face_at_position"
    # Workstream 12: the safe, primary provenance selector - a corner
    # sketch_point local_id names the single lateral edge generated at
    # that corner. Confirmed clean (no failure case found) on Extrude,
    # partial Revolve, full-360 Revolve, and Sweep.
    EDGE_FROM_SKETCH_POINT = "edge_from_sketch_point"
    # Workstream 12: the more powerful, slightly riskier provenance
    # selector - a sketch_line local_id names either that edge as
    # originally drawn (far=False) or its generated counterpart on the
    # swept-to end (far=True). Real, confirmed working, with one disclosed
    # exception: a full-360 Revolve's radially-oriented profile edges can
    # have no far-edge result at all (fails closed, never a silent guess).
    EDGE_FROM_SKETCH_LINE = "edge_from_sketch_line"


class CardinalDirection(str, Enum):
    """A world-axis direction, used by `all_edges_of_face_at_position` to
    name which face to select (the one whose outward normal most closely
    aligns with this direction). v1 limitation, stated explicitly: this is
    always a world/global axis, never a Sketch-local or Body-local one -
    see `app.document.ai_plan_edges`'s own module docstring."""

    PLUS_X = "+x"
    MINUS_X = "-x"
    PLUS_Y = "+y"
    MINUS_Y = "-y"
    PLUS_Z = "+z"
    MINUS_Z = "-z"


class EdgeSelector(BaseModel):
    selector: EdgeSelectorKind
    # local_id of an earlier Body-producing step (extrude/revolve/sweep/
    # pattern/mirror/gear_request) - required for a `fillet`/`chamfer` step
    # (`ai_plan.py._resolve_edges` raises `invalid_step_payload` if omitted
    # there), but *ignored* when this `EdgeSelector` is instead
    # `MateEntityRefStep.edge_selector` (Phase 14, `docs/assembly-scope.md`
    # §6 `[3]`) - a Mate reference names its Body directly via `subshape_ref.
    # body_id`, so there is no plan-local Body-producing step to name in the
    # first place. Optional at the schema level (rather than two near-
    # identical schemas) so one `EdgeSelector` type serves both call sites,
    # the same "one schema reused, per-caller validation" convention
    # `MateEntityRefStep`'s own docstring already establishes for its three
    # ref fields.
    of: str | None = None
    # Required iff selector == ALL_EDGES_OF_FACE_AT_POSITION; unused (and
    # ignored) for every other selector.
    direction: CardinalDirection | None = None
    # Required iff selector == EDGE_FROM_SKETCH_POINT: local_id of a
    # sketch_point step belonging to the same profile Sketch `of`'s
    # Body-producing step consumed. Unused otherwise.
    sketch_point_ref: str | None = None
    # Required iff selector == EDGE_FROM_SKETCH_LINE: local_id of a
    # sketch_line step, same Sketch requirement as sketch_point_ref above.
    # Unused otherwise.
    sketch_line_ref: str | None = None
    # EDGE_FROM_SKETCH_LINE only, optional (default False): False selects
    # the edge as originally drawn, on the profile's own base/start face;
    # True selects its generated counterpart on the swept-to end (Extrude's
    # end face, Revolve's end-angle face, Sweep's path-end face). Ignored
    # for every other selector, including EDGE_FROM_SKETCH_POINT (which has
    # no such ambiguity - a corner generates exactly one lateral edge).
    far: bool = False


class FilletStep(BaseModel):
    local_id: str
    kind: Literal["fillet"] = "fillet"
    edges: EdgeSelector
    radius: float


class ChamferStep(BaseModel):
    local_id: str
    kind: Literal["chamfer"] = "chamfer"
    edges: EdgeSelector
    distance: float


class ShellStep(BaseModel):
    """Hollows the solid Body `body_of` into a thin-walled shell - the
    plan-step counterpart to `ShellFeatureCreate` (`app.document.schemas`).
    No face-selector object analogous to Fillet/Chamfer's `EdgeSelector`
    exists (no plan ever needed to name a *face* before this step): rather
    than inventing a full heuristic-selector schema for a single v1 use,
    `faces_to_remove` reuses the same fixed-direction heuristic
    `all_edges_of_face_at_position` already relies on internally
    (`app.document.ai_plan_edges._find_face_for_direction`, resolved for
    Shell by that module's `resolve_face_selector`) - each `CardinalDirection`
    entry names exactly one planar face of `body_of`'s own current shape (the
    one whose outward normal most closely aligns with that world axis), with
    the same v1 "global axis, not Sketch/Body-local" limitation documented
    there. `body_of` mirrors `EdgeSelector.of`: the local_id of an earlier
    Body-producing step (never a `sketch`/`create_plane`/`fillet`/`chamfer`/
    `shell` step - same `_BODY_PRODUCING_KINDS` restriction every other
    body-producing reference in this schema already has, deliberately
    excluding Shell's own sibling steps for the same "modifies a Body in
    place" schema-ordering reason Fillet/Chamfer already are)."""

    local_id: str
    kind: Literal["shell"] = "shell"
    body_of: str
    faces_to_remove: list[CardinalDirection]
    thickness: float
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD


class PatternStep(BaseModel):
    local_id: str
    kind: Literal["pattern"] = "pattern"
    source_body_ids: list[str]
    pattern_type: PatternType = PatternType.RECTANGULAR
    direction_1: AxisStep | None = None
    count_1: int = 1
    spacing_1: float = 0.0
    reverse_1: bool = False
    direction_2: AxisStep | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False
    axis: AxisStep | None = None
    count_angular: int = 1
    angle_total: float = 360.0
    reverse_angular: bool = False
    skip_indices: list[int] = []
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    tool_feature_id: str | None = None


class MirrorPlaneStep(BaseModel):
    """Mirrors `PlaneRef`, minus its `face_ref` option - same "doesn't
    exist yet at plan-authoring time" reasoning as `AxisStep`.
    Exactly one of the two fields must be set."""

    fixed_plane: Plane | None = None
    plane_feature_id: str | None = None


class MirrorStep(BaseModel):
    local_id: str
    kind: Literal["mirror"] = "mirror"
    source_body_ids: list[str]
    mirror_plane: MirrorPlaneStep
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    tool_feature_id: str | None = None


class OriginPointStep(BaseModel):
    """The part origin as a plan point (`docs/origin-scope.md` section 9): a `create_plane` `three_points` entry."""

    model_config = ConfigDict(extra="forbid")

    fixed_point: Literal["origin"]


class CreatePlaneStep(BaseModel):
    """v1 scope: only the two `PlaneType` values expressible via plan-
    local Sketch references (`NORMAL_TO_LINE_AT_POINT`, `THREE_POINTS`) -
    the other four (`OFFSET_FACE`, `MIDPLANE`, `NORMAL_TO_EDGE_THROUGH_
    VERTEX`, `PARALLEL_TO_FACE_THROUGH_VERTEX`) all need a real Body face/
    edge/vertex `SubShapeRef`, which - like Fillet/Chamfer's edges -
    doesn't exist until a Body has been computed, and no selector
    heuristic has been designed for faces/vertices the way one has for
    Fillet/Chamfer's edges (a real, deliberate v1 scope-narrowing
    consequence, not an oversight - see 03's own scope note, which
    generalizes the "Open design problem" beyond just Fillet/Chamfer)."""

    local_id: str
    kind: Literal["create_plane"] = "create_plane"
    plane_type: Literal[PlaneType.NORMAL_TO_LINE_AT_POINT, PlaneType.THREE_POINTS]
    line_ref: str | None = None  # local_id of a `sketch_line` step (NORMAL_TO_LINE_AT_POINT)
    point_ref: str | None = None  # local_id of a `sketch_point` step (NORMAL_TO_LINE_AT_POINT)
    # THREE_POINTS: exactly 3 entries, each a `local_id` of a `sketch_point` step or `{"fixed_point": "origin"}` (the part origin).
    point_refs: list[str | OriginPointStep] = []


class GearRequestStep(BaseModel):
    """Routing only (00-conventions.md's "Gear-request routing") - the
    translator hands this off to the existing Gear Design screens instead
    of executing it as a Feature-tree step, so this endpoint never
    resolves it against real geometry (always `ok: true`, no OCCT call -
    see `app.document.ai_plan`'s own handling). A later step's `edges.of`/
    `target_body_ids`/`source_body_ids` naming a `gear_request` step's
    `local_id` is a real reference-kind match (a routed gear request does
    produce a real Body once the translator runs it for real) but cannot
    be dry-run validated here - reported as its own `gear_body_not_
    validatable` error rather than silently skipped or falsely passed.
    Parameters are carried opaquely (gear type, module, tooth count, etc.
    - shaped by workstream 2's own routing instruction, not by this
    schema) since this endpoint never inspects them."""

    model_config = ConfigDict(extra="allow")

    local_id: str
    kind: Literal["gear_request"] = "gear_request"


class LoftSectionStep(BaseModel):
    """Mirrors `LoftSectionSchema`/`LoftSection` with plan-local `local_id`s
    in place of real refs - each section may name a different `sketch`
    step, exactly like `SweepStep.path_refs` may span multiple sketches -
    this is what makes a square-to-round transition between two independent
    Sketches possible at all."""

    sketch_feature_id: str
    profile_refs: list[str] = []
    reference_point: str | None = None
    alignment_point: str | None = None


class LoftStep(BaseModel):
    local_id: str
    kind: Literal["loft"] = "loft"
    sections: list[LoftSectionStep]
    mode: LoftMode
    ruled: bool = False
    target_body_ids: list[str] = []
    thickness: float | None = None
    # Each guide is a chain: the local_ids of earlier Line/Arc/Ellipse steps (Spline excluded - out of
    # v1 generation scope, same restriction SweepStep.path_refs already has), in order. Guides shape
    # the loft and should touch every section; a ruled loft cannot have any.
    guide_curves: list[list[str]] = []


class MergeStep(BaseModel):
    local_id: str
    kind: Literal["merge"] = "merge"
    body_ids: list[str]


class BooleanStep(BaseModel):
    local_id: str
    kind: Literal["boolean"] = "boolean"
    operation: BooleanOperation
    target_body_ids: list[str]
    tool_body_ids: list[str]
    consume_tool_bodies: bool = True


class DeleteBodyStep(BaseModel):
    local_id: str
    kind: Literal["delete_body"] = "delete_body"
    body_ids: list[str]


class ScaleBodyStep(BaseModel):
    local_id: str
    kind: Literal["scale_body"] = "scale_body"
    body_id: str
    factor: float = 1.0


class MoveBodyStep(BaseModel):
    local_id: str
    kind: Literal["move_body"] = "move_body"
    body_id: str
    delta: tuple[float, float, float] = (0.0, 0.0, 0.0)
    # Same `AxisStep` as Pattern's own `axis` field.
    rotation_axis: AxisStep | None = None
    rotation_angle_degrees: float = 0.0
    make_copy: bool = False


class AddComponentStep(BaseModel):
    """Assembly support Phase 18 (`docs/assembly-scope.md` §6 `[2]`): the
    first `PlanStep` kind that places a brand-new Occurrence rather than
    only ever referencing one a human already placed by hand. Mirrors
    `add_component.dart`'s own `mergeComponentIntoDocument` shape - the real
    insertion this validator's dry run never performs itself, since this
    backend is stateless (`docs/assembly-scope.md` decision #6: no
    filesystem/SAF access at all) and can never open `relative_path` to
    discover the real target Part's geometry. `relative_path` is stored
    verbatim into the resulting scratch Occurrence's own `external_ref`
    (never parsed/validated against a real file beyond a bare non-empty
    check) - the client's own real execution (`PlanTranslator`) resolves it
    for real against `StorageService`/`ProjectRoot` and fails with a clear
    error if it doesn't exist, exactly like a human-picked "Insert Existing
    Component" file. `name_override`, if given, becomes the new Occurrence's
    own `name_override` verbatim.

    A later `mate`/`move_component`/`hide_component`/`isolate_component`/
    `pattern_component` step may reference this step's own `local_id`
    directly (bare, no `existing:` prefix) as an occurrence reference - see
    `_PlanValidator._lookup_occurrence`'s own widened docstring for the
    exact resolution rule."""

    local_id: str
    kind: Literal["add_component"] = "add_component"
    relative_path: str
    name_override: str | None = None


class MidplaneRefStep(BaseModel):
    """A Width mate's side (`docs/width-mate-plan.md`): the mid-plane of two parallel faces, `a` on the owning reference's occurrence and
    `b` on `b_occurrence_id` (same convention as `MateEntityRefStep.occurrence_id`: "", `existing:<id>` or a plan-local add_component
    local_id; omitted = the same occurrence). `a`/`b` reuse `PlaneRefSchema` verbatim (a face_ref, in practice). The faces may belong to
    different top-level occurrences (a gap of two loose bars, a tab of two parts). The mid-plane is never created: the mate stores only these refs."""

    a: PlaneRefSchema
    b: PlaneRefSchema
    b_occurrence_id: str | None = None


class MateFaceSelector(BaseModel):
    """A mate reference's face named by geometry, in that component's own (Part-local) frame - the frame its part
    plan was written in: a planar face whose outward normal is `direction` (one of the six axes) or `normal` (any
    vector, for a sloped face - a dovetail flank), or a cylindrical face (a bore, a shaft) of `cylinder_radius`.
    `near` (a point in the same frame) picks among several; without it a planar selector takes the outermost face
    along its normal. `body_id` may be left out when the component has only one Body, or (several Bodies) when `near` is given: the Body
    whose matching face is nearest `near` is used."""

    body_id: str | None = None
    direction: CardinalDirection | None = None
    normal: list[float] | None = Field(default=None, min_length=3, max_length=3)
    cylinder_radius: float | None = Field(default=None, gt=0)
    near: list[float] | None = Field(default=None, min_length=3, max_length=3)

    @model_validator(mode="after")
    def _one_kind(self) -> "MateFaceSelector":
        if sum(x is not None for x in (self.direction, self.normal, self.cylinder_radius)) != 1:
            raise ValueError("face_selector needs exactly one of direction, normal or cylinder_radius")
        if self.normal is not None and sum(c * c for c in self.normal) < 1e-12:
            raise ValueError("face_selector.normal must not be the zero vector")
        return self


class MateAxisStep(BaseModel):
    """A mate side that is an Origin axis of that component (`MateEntityRef.axis_ref`, `docs/origin-scope.md` section 9): only
    `fixed_axis` - a plan has no edges or sketch lines of a placed component."""

    model_config = ConfigDict(extra="forbid")

    fixed_axis: FixedAxis


class MateEntityRefStep(BaseModel):
    """Mirrors `MateEntityRefResponse` (`app.document.schemas`) - one side of
    a `MateStep`. `occurrence_id` is either `""` (this Part's own root
    content, the same convention `_validate_mate_entity_ref` already allows
    for a real Mate), `existing:<occurrence_id>` (a real Occurrence already
    on the Part being edited), or a bare plan-local `local_id` naming an
    `AddComponentStep` earlier in this same plan (Phase 18, `docs/assembly-
    scope.md` §6 `[2]`) - never any other step kind's `local_id`, see
    `_PlanValidator._lookup_occurrence`'s own docstring for the exact
    resolution rule. `subshape_ref`/`plane_ref`/`point_ref` are
    reused verbatim from the real schema and are always literal, already-real
    refs into that Occurrence's own resolved target Part's geometry - never a
    plan-local id either, since that Part's Bodies aren't built by this plan
    at all (they're assumed to already exist, the same way an `existing:`
    Feature reference assumes the Part being edited already has one).
    `point_ref` may be `{"fixed_point": "origin"}` and `axis_ref` is `{"fixed_axis": ...}` only (an Origin item of that component:
    `docs/origin-scope.md` section 9).
    Exactly one of the five ref fields (`subshape_ref`/`plane_ref`/`point_ref`/`axis_ref`/`midplane`) must be set (or `face_selector`); `midplane` only for coincident / distance / parallel mates.

    `edge_selector` (Phase 14, `docs/assembly-scope.md` §6 `[3]`): optional,
    only meaningful alongside `subshape_ref` (`shape_type == "edge"`) -
    resolved *instead of* `subshape_ref.index` when set, the same benefit
    `FilletStep`/`ChamferStep`'s own `edges: EdgeSelector` already gives a
    Fillet/Chamfer edge pick (a heuristic name - "the top face's edges,"
    "the vertical edges" - instead of guessing a raw topology index).
    `ai_plan.py`'s own resolution only ever reaches `v.part`'s real, current
    Body geometry (`compute_part_bodies`), so this is only honored for
    `occurrence_id == ""` (the currently-open Part's own root content) -
    `existing:<id>` names a placed Occurrence's own *different* target Part,
    which this single-Part-scoped validator has no geometry access to at
    all, so `edge_selector` there is rejected with a clear
    `invalid_step_payload` rather than silently ignored. Only the four
    non-provenance selectors (`top_face_edges`/`bottom_face_edges`/
    `vertical_edges`/`all_edges_of_face_at_position`) are supported here -
    `edge_from_sketch_point`/`edge_from_sketch_line` need a real Feature id
    to trace lineage from, which `EdgeSelector.of`'s own doc comment already
    explains this call site has no equivalent of."""

    occurrence_id: str
    subshape_ref: SubShapeRefSchema | None = None
    plane_ref: PlaneRefSchema | None = None
    point_ref: PointRefSchema | None = None
    axis_ref: MateAxisStep | None = None
    midplane: MidplaneRefStep | None = None
    edge_selector: EdgeSelector | None = None
    face_selector: MateFaceSelector | None = None


class MateStep(BaseModel):
    """Assembly support Phase 8 (`docs/assembly-scope.md` §2k): mirrors
    `MateCreate` (`app.document.schemas`) - creates a Mate between two
    Occurrences on the Part being edited. Each reference may name an
    already-placed Occurrence (`existing:<id>`) or a bare `local_id` naming
    an `AddComponentStep` earlier in this same plan (Phase 18, `docs/
    assembly-scope.md` §6 `[2]`) - see `MateEntityRefStep.occurrence_id`'s
    own docstring."""

    local_id: str
    kind: Literal["mate"] = "mate"
    type: MateType
    references: list[MateEntityRefStep]
    value: float | None = None
    flipped: bool = False


class MoveComponentStep(BaseModel):
    """Assembly support Phase 8 (`docs/assembly-scope.md` §2k): follows
    `MoveBodyStep`'s template one level up - components instead of bodies -
    but its own placement shape mirrors `RigidTransform`/
    `OccurrenceTransformUpdate` directly rather than `MoveBodyStep`'s
    delta+`AxisStep`+`make_copy` shape: an Occurrence's placement is a
    whole-value replace with a free world-space rotation axis (`RigidTransform`'s
    own docstring - "not resolved from any geometry"), never a sketch-line-
    derived axis the way a Body's own rotation is, and there is no "make a
    copy" concept for a component (patterning is `pattern_component`'s own,
    separately-scoped concern - see that item's note in §3). `occurrence_id`
    is `existing:<occurrence_id>` or a bare `AddComponentStep` `local_id`
    from earlier in this same plan (Phase 18) - see `MateEntityRefStep`'s
    own docstring."""

    local_id: str
    kind: Literal["move_component"] = "move_component"
    occurrence_id: str
    translation: tuple[float, float, float] = (0.0, 0.0, 0.0)
    rotation_axis: tuple[float, float, float] = (0.0, 0.0, 1.0)
    rotation_angle_degrees: float = 0.0


class HideComponentStep(BaseModel):
    """Assembly support Phase 8 (`docs/assembly-scope.md` §2k): sets
    `occurrence_id`'s own `hidden` flag - the first time an AI plan step
    (or, transitively, this phase's own widened `OccurrenceTransformUpdate`,
    see that schema's own docstring) has ever persisted `Occurrence.hidden`
    at all, closing §5's appendix item 1's real gap as a side effect of
    giving this step somewhere real to write to."""

    local_id: str
    kind: Literal["hide_component"] = "hide_component"
    occurrence_id: str


class IsolateComponentStep(BaseModel):
    """Assembly support Phase 8 (`docs/assembly-scope.md` §2k): the real,
    persisted counterpart to the client's own session-only Isolate overlay
    (`docs/assembly-scope.md` §2f) - hides every *other* top-level Occurrence
    of the Part `occurrence_id` belongs to and un-hides `occurrence_id`
    itself. Unlike the client's own toggle-to-undo Isolate, this is a plain
    one-shot mutation (matching `hide_component`'s own shape) - there is no
    "isolate again to restore everything" concept at the AI-plan level, since
    an AI plan has no notion of "the isolation this step itself started" to
    toggle off later."""

    local_id: str
    kind: Literal["isolate_component"] = "isolate_component"
    occurrence_id: str


class PatternComponentStep(BaseModel):
    """Phase 14 (`docs/assembly-scope.md` §6 `[1] partial`): mirrors
    `ComponentPatternCreate` (`app.document.schemas`) directly - creates a
    `ComponentPattern` repeating one or more already-placed Occurrences.

    `source_occurrence_ids` entries are `existing:<occurrence_id>` or a bare
    `local_id` naming an `AddComponentStep` earlier in this same plan
    (Phase 18, `docs/assembly-scope.md` §6 `[2]`, landed) - the same
    convention `MateEntityRefStep.occurrence_id` uses.
    `_PlanValidator._lookup_occurrence`'s own widening (Phase 18) covers
    this handler transparently - `_handle_pattern_component` itself needed
    no change at all, since it already resolves every entry through that
    same generic lookup. This closes only the *achievable* half of the
    original deferred note below - a plan can pattern an Occurrence a human
    already placed by hand, or one an earlier `add_component` step in the
    same plan just placed; Phase 19's own remaining scope is the client-side
    prompt/vocabulary wording and end-to-end testing of this exact
    combination, not new validator logic here.

    Former deferred-scope note, restated for why this was ever left out in
    the first place: every Occurrence a plan *can* reference (via
    `existing:<id>`) is already a real, persisted top-level Occurrence - one
    the real, already-shipped `POST /parts/{part_id}/component-patterns`
    endpoint (Phase 7, §2j) could already pattern directly, with no
    AI-plan-authored step strictly *needed* to reach it. Added anyway once
    genuinely useful on its own terms (an AI plan chaining "mate this bolt,
    then pattern it 4 times around the flange" in one request, rather than
    requiring a separate manual step after the plan finishes) - not because
    the original blocker was ever removed for the *full* version."""

    local_id: str
    kind: Literal["pattern_component"] = "pattern_component"
    source_occurrence_ids: list[str]
    pattern_type: Literal["linear", "circular"] = "linear"
    direction: tuple[float, float, float] = (1.0, 0.0, 0.0)
    count: int = 1
    spacing: float = 0.0
    reverse: bool = False
    # Bug report (assembly testing): the optional second direction, mirrors
    # `ComponentPatternCreate`'s own identical fields - see
    # `app.document.models.ComponentPattern`'s doc comment on these four.
    direction_2: tuple[float, float, float] = (0.0, 1.0, 0.0)
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False
    axis: ComponentPatternAxisSchema | None = None
    count_angular: int = 1
    angle_total: float = 360.0
    reverse_angular: bool = False
    skip_indices: list[int] = []
    orient_with_rotation: bool = True


PlanStep = Annotated[
    Union[
        SketchStep,
        SketchPointStep,
        SketchLineStep,
        SketchCircleStep,
        SketchArcStep,
        SketchEllipseStep,
        SketchPolygonStep,
        SketchSlotStep,
        SketchRectangleStep,
        ExtrudeStep,
        RevolveStep,
        SweepStep,
        FilletStep,
        ChamferStep,
        ShellStep,
        PatternStep,
        MirrorStep,
        CreatePlaneStep,
        GearRequestStep,
        LoftStep,
        MergeStep,
        BooleanStep,
        DeleteBodyStep,
        ScaleBodyStep,
        MoveBodyStep,
        AddComponentStep,
        MateStep,
        MoveComponentStep,
        HideComponentStep,
        IsolateComponentStep,
        PatternComponentStep,
        Sketch3DStep,
        FabricationStep,
    ],
    Field(discriminator="kind"),
]


class PlanValidateRequest(BaseModel):
    version: Literal[1] = 1
    steps: list[PlanStep]
    # Tool-toggle enforcement (AI Settings -> Tools): plan-step `kind`
    # strings the client has currently turned off. A step whose kind
    # appears here fails with `{"type": "kind_disabled", "kind": ...}`
    # before it is ever dispatched - see `_PlanValidator._run_step`. Empty
    # (the default) disables nothing, identical to every caller before this
    # field existed.
    disabled_kinds: list[str] = []


class StepResult(BaseModel):
    local_id: str
    ok: bool
    warnings: list[str] = []
    # fabrication steps only: what the frame comes to (members, mass, cut list, loose ends), which is no fault in it.
    report: list[str] = []
    # Always a structured `{"type": "...", ...}` dict on failure (never a
    # bare string) - every domain error in this codebase is already
    # HTTPException(422/400, detail={"type": ...}), and this endpoint's
    # own hand-raised errors (unknown/wrong-kind local_id references,
    # depends-on-failed-step short-circuiting, edge-selector failures)
    # follow the identical shape for consistency.
    error: dict | None = None
    # Workstream 4: only present (and only meaningful) on a successful
    # `fillet`/`chamfer` step - the real Body edges its `EdgeSelector`
    # heuristic resolved to, so the translator can reuse this dry-run's
    # own resolution for real execution instead of re-deriving it (there is
    # no other way for the client to resolve an EdgeSelector at all - the
    # heuristics in `app.document.ai_plan_edges` need real OCCT topology,
    # never available client-side). Each entry's `body_id` is deliberately
    # the plan's own `edges.of` local_id (plus any `#N` multi-solid suffix
    # `_resolve_body_shape` added), never this validator's own scratch
    # Feature id - the translator substitutes its real id at the point of
    # use, exactly like every other local_id reference. `index` values are
    # only valid reused against real execution because both walk the same
    # step sequence from the same empty starting Part (00-conventions.md's
    # "v1 always starts a fresh Part") - the same assumption this endpoint's
    # own module docstring already relies on ("a step that dry-run-passes
    # here behaves identically once workstream 4's translator executes it
    # for real").
    resolved_edges: list[SubShapeRefSchema] | None = None
    # `02-scoping-conversation.md`'s own "Real end-to-end exercise" fix 3b:
    # only present (and only meaningful) on a successful `extrude`/
    # `revolve`/`sweep` step - the real number of holes (nested inner
    # loops) its selected profile(s) carry, sourced from `app.sketch.
    # profile.detect_profile`'s own already-computed `Profile.inner_loops`
    # during this endpoint's own dry-run resolution (see `app.document.
    # ai_plan._hole_count`) - real backend truth, not a client-side guess
    # (the client has no OCCT topology to reason about this with at all).
    hole_count: int | None = None
    # Phase 14 (`docs/assembly-scope.md` §6 `[3]`): only present (and only
    # meaningful) on a successful `mate` step that used `edge_selector` on
    # at least one of its two `references` - exactly 2 entries, in the same
    # order as `step.references`, `None` for whichever side (if either)
    # didn't use a selector (send that side's own `subshape_ref` unchanged).
    # Unlike `resolved_edges`' own `body_id`-is-a-local_id indirection, each
    # entry's `body_id` here is already the same real/plan-local-scratch
    # value the step's own `references[i].subshape_ref.body_id` supplied -
    # a Mate reference has no `edges.of`-style separate body-producing-step
    # field to resolve through, `subshape_ref.body_id` already names it
    # directly - so the translator substitutes only `index`, not `body_id`,
    # at the point of use.
    resolved_mate_references: list[SubShapeRefSchema | None] | None = None
    # Only present (and only meaningful) on a successful `shell` step - the
    # real Body faces its plain `list[CardinalDirection]` face selector
    # resolved to, the exact same "translator reuses this dry-run's own
    # resolution, never re-derives it" reason `resolved_edges` exists for
    # Fillet/Chamfer (Shell's faces need real OCCT topology to resolve too,
    # just as unavailable client-side). Same `body_id`-is-the-plan's-own-
    # `body_of`-local_id-(plus any `#N` suffix) indirection as
    # `resolved_edges` - see that field's own doc comment for why.
    resolved_faces: list[SubShapeRefSchema] | None = None


class PlanValidateResponse(BaseModel):
    results: list[StepResult]
