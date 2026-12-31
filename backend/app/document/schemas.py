import math
from typing import Annotated, Any, Literal, Union

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_serializer, model_validator

from app.document.models import (
    BevelGearType,
    BooleanOperation,
    CurveType,
    ExtrudeEnd,
    ExtrudeSide,
    ExtrudeType,
    FixedAxis,
    GearChainMemberType,
    GearType,
    ImportSourceFormat,
    LoftMode,
    MergeMode,
    PatternOrientationMode,
    PatternType,
    PlaneType,
    Produces,
    RackType,
    Sketch3DEntityType,
    SpringEnd,
    RevolveMode,
    SpiralBevelHand,
    SubShapeType,
    SweepMode,
    ThicknessDirection,
    WrapOutput,
)
from app.sketch.models import Plane, SketchEntityType
from app.sketch.schemas import ArcResponse, CircleResponse, EllipseArcResponse, EllipseResponse, LineResponse, PointResponse, SplineResponse


class PartCreate(BaseModel):
    name: str


class MaterialAssignmentSchema(BaseModel):
    """Wire counterpart of `app.document.models.MaterialAssignment` - the
    backend only ever stores/echoes `material_id` (opaque, client-library
    id) + `name` + `density_g_cm3`; the client's own full material-library
    entry (8 additional optional stress-analysis fields) never reaches the
    backend at all - see `MaterialAssignment`'s own docstring."""

    material_id: str
    name: str
    density_g_cm3: float


class PartUpdate(BaseModel):
    """Part Properties: partial update, same omitted-vs-current-value
    convention as every `*FeatureUpdate` schema in this file. `remarks`/
    `supplier`/`supplier_part_number` are DIDSA-CAD-only metadata (see
    `app.document.models.Part`'s own docstring) - stored here alongside the
    STEP-portable fields for a uniform Part Properties CRUD surface, but
    `app.document.step_export` deliberately never reads them.

    Save/project overhaul Phase 2 (`docs/save-project-overhaul-scope.md`
    §3.2): widened to also accept `name` - the assembly tree's own Rename
    action, closing the gap where `Part.name` (set once at `create_part`
    time) had no mutation path of its own at all. Unlike every other field
    here, `name` can't use the plain omitted-vs-cleared convention:
    `Part.name` is a required `str`, never `None`, so an explicitly empty
    value is rejected by `update_part` rather than silently clearing
    anything - see that endpoint's own docstring."""

    part_number: str | None = None
    description: str | None = None
    revision: str | None = None
    remarks: str | None = None
    supplier: str | None = None
    supplier_part_number: str | None = None
    name: str | None = None
    # The Appearance tool (`docs/appearance-tool-scope.md` D2): the Part's own look. Omitted = unchanged; an explicit
    # `null` clears `appearance`; `body_appearances` / `face_appearances` replace the whole map / list ({} / [] clears).
    # An appearance is `{colour?, opacity?, metallic?, roughness?, emission?, emission_strength?}` (section 2).
    appearance: dict | None = None
    body_appearances: dict[str, dict] | None = None
    face_appearances: list["FaceAppearanceSchema"] | None = None


class MaterialAssignmentUpdate(BaseModel):
    """Body `{material: ...}` for the default-material/per-Body-material
    endpoints - `material: null` explicitly clears the assignment (Part
    default) or reverts a Body to the Part default (per-Body override)."""

    material: MaterialAssignmentSchema | None = None


class PartResponse(BaseModel):
    id: str
    name: str
    feature_ids: list[str]

    # Assembly support (`docs/assembly-scope.md`): cheap summary ids only,
    # mirroring `feature_ids`' own "id list here, full detail via its own
    # endpoint" split - `GET /parts/{part_id}/occurrences`/`.../mates`
    # return the full `OccurrenceResponse`/`MateResponse` objects. A Part's
    # `occurrences`/`mates` coexist with `features` (decision #2), so both
    # id lists can be non-empty on the same Part at once.
    occurrence_ids: list[str] = []
    mate_ids: list[str] = []
    # Phase 7 (`docs/assembly-scope.md` §3 item 7): same cheap id-only
    # summary split as `occurrence_ids`/`mate_ids` above - `GET /parts/
    # {part_id}/component-patterns` returns the full `ComponentPatternResponse`
    # objects.
    component_pattern_ids: list[str] = []

    part_number: str | None = None
    description: str | None = None
    revision: str | None = None
    remarks: str | None = None
    supplier: str | None = None
    supplier_part_number: str | None = None
    default_material: MaterialAssignmentSchema | None = None
    body_material_assignments: dict[str, MaterialAssignmentSchema] = {}
    # The Appearance tool: the Part's own look (see `PartUpdate`); what it paints as an assembly is
    # `GET /parts/{id}/appearance-overrides`.
    appearance: dict | None = None
    body_appearances: dict[str, dict] = {}
    face_appearances: list["FaceAppearanceSchema"] = []
    # Hide / Show state (`PATCH /parts/{id}/visibility`); see `Part.hidden_feature_ids`.
    hidden_feature_ids: list[str] = []
    # Bodies hidden one by one, of a Feature that made several and is not hidden itself; see `Part.hidden_body_ids`.
    hidden_body_ids: list[str] = []
    # The hidden Origin items (`docs/origin-scope.md` section 4.2), in `ORIGIN_ITEM_IDS` order; empty = all seven shown.
    hidden_origin_items: list[str] = []


def _refuse_removed_fields(data, removed: dict[str, str]):
    """O5a's cleanup (`docs/origin-scope.md` 4.2): a body that still gives a removed transition field a value is a 422 that says what replaced it,
    not a 200 that quietly ignores the field (a client built before the cleanup would otherwise think it hid the planes or moved the axis). A
    field that says nothing (`null`, `false`, an empty list: what an older client sent on every request) is tolerated, since ignoring it loses nothing."""
    if isinstance(data, dict):
        for name, instead in removed.items():
            if data.get(name) not in (None, False, [], {}):
                raise ValueError(f"`{name}` was removed: {instead}")
    return data


_REMOVED_REVOLVE_FIELDS = {"axis_ref": "send `axis` ({\"sketch_line_ref\": ...} or {\"fixed_axis\": ...} ...)"}
_REMOVED_VISIBILITY_FIELDS = {
    "reference_planes": "name the planes in `origin_item_ids` (\"XY\", \"XZ\", \"YZ\")",
    "reference_plane_ids": "name the planes in `origin_item_ids` (\"XY\", \"XZ\", \"YZ\")",
}


class PartVisibilityUpdate(BaseModel):
    """`PATCH /parts/{part_id}/visibility`: hides (`hidden=True`) or shows (`hidden=False`) every named target. `feature_ids`
    are explicit Features, `body_ids` single Bodies (`body_visibility.set_bodies_hidden`), `categories` are resolved on the server from each Feature's `produces` at call time, and
    `origin_item_ids` names Origin items (the point, the axes, the planes: `docs/origin-scope.md` section 3). Each list is optional but at
    least one target is required.

    `rollback_excluded_feature_ids` is no target: the Features the client leaves out of the mesh it shows (as on the mesh routes). Which Bodies
    a Feature has can depend on it, so it goes with `body_ids`."""

    hidden: bool
    feature_ids: list[str] = []
    body_ids: list[str] = []
    rollback_excluded_feature_ids: list[str] = []
    categories: list[Literal["plane", "sketch", "curve", "body", "surface"]] = []
    origin_item_ids: list[Literal["origin", "x", "y", "z", "XY", "XZ", "YZ"]] = []

    @model_validator(mode="before")
    @classmethod
    def _no_removed_fields(cls, data):
        return _refuse_removed_fields(data, _REMOVED_VISIBILITY_FIELDS)


class PartVisibilityResponse(BaseModel):
    """A Part's whole Hide / Show state; the client replaces its copy with this, never patches it."""

    hidden_feature_ids: list[str]
    hidden_body_ids: list[str]
    hidden_origin_items: list[str]


class MassPropertiesResponse(BaseModel):
    """`GET /parts/{part_id}/mass-properties` - explicit/on-demand (not
    folded into the cheap `GET /parts/{part_id}`, which must stay metadata-
    only) since computing this requires a full `compute_part_bodies` geometry
    recompute. Volume (mm^3) for every current Body; mass (g) only for a
    Body with a resolvable material (`Part.resolve_material`) - a Body with
    none assigned is simply absent from `body_masses`."""

    body_volumes: dict[str, float]
    body_masses: dict[str, float]


class FeatureResponseBase(BaseModel):
    """Reference-identity overhaul (docs/reference-identity-design.md): every Feature response can say that some of the Feature's `SubShapeRef`s (an edge a Fillet
    rounds, the face a Plane sits on, a Pattern's direction edge, ...) are lost - not found, or found only ambiguously, never silently rebound - or were bound on
    weaker evidence ("potentially moved"), or were re-followed at a new index (informational). Entries are reference paths inside the Feature (`edge_refs[0]`,
    `face_refs[1].face_ref`, `edge_ref`, ...); `reference_reasons` maps each flagged path to a short machine-readable reason (`no_match`, `ambiguous`,
    `body_missing`, `unique_fingerprint_far`, `nearest_of_identical_vertices`, ...). A Sketch reports its external-reference Points instead (see
    `SketchFeatureResponse`). `has_lost_reference` is the one flag a client tree shows."""

    has_lost_reference: bool = False
    lost_references: list[str] = []
    moved_references: list[str] = []
    followed_references: list[str] = []
    reference_reasons: dict[str, str] = {}


class SketchEntityRefSchema(BaseModel):
    """C2: the wire counterpart to `app.sketch.models.SketchEntityRef` (C1)
    - same "no schema until a real consumer exists" story as
    `SubShapeRefSchema` below. Moved above the Extrude/Revolve schemas
    (Prompt G) since `ExtrudeFeatureCreate`/`RevolveFeatureCreate`'s own new
    `profile_refs` field needs it defined first - Pydantic resolves
    annotations at class-creation time in this file (no `from __future__
    import annotations`), so forward-referencing a not-yet-defined class
    would raise `NameError` at import."""

    sketch_id: str
    entity_type: SketchEntityType
    entity_id: str


class ExtrudeFeatureCreate(BaseModel):
    """Creates an ExtrudeFeature from an existing SketchFeature's closed
    Profile - the API layer validates `sketch_feature_id` resolves to a
    SketchFeature in this Part with a closed profile before construction
    (see app.document.router._require_closed_sketch_feature).

    A1: `target_body_ids` names which Body/Bodies (by id - see
    app.document.models.ExtrudeFeature's docstring for how Body ids are
    derived) this Feature combines with. Boss: empty starts a brand-new
    Body; non-empty fuses into each named Body. Cut: must be non-empty -
    see app.document.router._validate_target_body_ids, which raises 422 for
    an empty Cut list.

    Prompt G: `profile_refs` names which outer profile(s) of the Sketch to
    use - empty (the default) means every outer profile currently detected,
    exactly the pre-Prompt-G behaviour; see
    app.document.extrude.select_profiles."""

    sketch_feature_id: str
    extrude_type: ExtrudeType
    start_distance: float
    end_distance: float
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    # Thin extrude: `None` (default) is the ordinary solid-face-prism path.
    # Set (and nonzero - see `app.document.router._validate_thickness_
    # nonzero`), the profile's own wire is prismed into an open shell and
    # thickened by this signed value instead - see `LoftFeatureCreate.
    # thickness`'s own doc comment for the identical sign convention.
    thickness: float | None = None
    # Meaningful only when `thickness` is set - see `ThicknessDirection`'s
    # own doc comment.
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD
    # Extrude draft (degrees, strictly inside (0, 90)): `None` (default) is
    # the ordinary straight-walled prism. Mutually exclusive with
    # `thickness` and single-profile only in v1 - see `app.document.router.
    # _validate_draft_payload` and `ExtrudeFeature.draft_angle`.
    draft_angle: float | None = None
    # Meaningful only when `draft_angle` is set: True tapers outward (wider
    # away from the Sketch plane), False inward.
    draft_outward: bool = True
    # The direction the distances run along; `None` is the Sketch's normal. See `ExtrudeFeature.direction_ref`.
    direction_ref: "AxisRefSchema | None" = None
    # Where it stops: `end_distance`, through every target body, or `end_ref`. See `ExtrudeFeature.end_type`.
    end_type: ExtrudeEnd = ExtrudeEnd.DISTANCE
    end_side: ExtrudeSide = ExtrudeSide.POSITIVE
    end_ref: "PlaneRefSchema | None" = None


class ExtrudeFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves - any subset of fields may
    be supplied; omitted fields keep their current value. `target_body_ids`
    follows the same omitted-vs-empty-list distinction as the other
    fields: omitted (None) leaves the Feature's current targets untouched;
    an explicit `[]` replaces them with an empty list (rejected for Cut,
    same as on create). Prompt G: `profile_refs` follows the identical
    omitted-vs-empty-list convention - omitted keeps the Feature's current
    selection, an explicit `[]` reverts to "every outer profile".

    `thickness`, `direction_ref` and `draft_angle` distinguish omitted from an explicit
    `null` (via pydantic's `model_fields_set` - see `app.document.router.
    update_extrude_feature`): omitted keeps the Feature's current value, an
    explicit `null` clears it (turns thin-wall/draft off). Needed since the
    two are mutually exclusive - switching a preview from thin-wall to
    draft must be able to clear `thickness` in the same PATCH that sets
    `draft_angle`, and vice versa. `end_ref` likewise; it is also cleared by an `end_type` that has no use for it.

    `restore`: these are the values it had before (Cancel, Undo). They are saved without building and without the checks that a changed
    Sketch can make fail; a rebuild leaves the Extrude out, with its warning, when it can no longer be built."""

    extrude_type: ExtrudeType | None = None
    start_distance: float | None = None
    end_distance: float | None = None
    target_body_ids: list[str] | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None
    thickness: float | None = None
    thickness_direction: ThicknessDirection | None = None
    draft_angle: float | None = None
    draft_outward: bool | None = None
    direction_ref: "AxisRefSchema | None" = None
    end_type: ExtrudeEnd | None = None
    end_side: ExtrudeSide | None = None
    end_ref: "PlaneRefSchema | None" = None
    restore: bool = False


class ExtrudeFeatureResponse(FeatureResponseBase):
    type: Literal["extrude"] = "extrude"
    id: str
    sketch_feature_id: str
    extrude_type: ExtrudeType
    start_distance: float
    end_distance: float
    locked: bool
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD
    draft_angle: float | None = None
    draft_outward: bool = True
    direction_ref: "AxisRefSchema | None" = None
    end_type: ExtrudeEnd = ExtrudeEnd.DISTANCE
    end_side: ExtrudeSide = ExtrudeSide.POSITIVE
    end_ref: "PlaneRefSchema | None" = None
    # `"<code>: <sentence>"`: set when the last rebuild had to leave this Extrude out (its end face is lost, its wall no longer fits, ...).
    warnings: list[str] = []
    # B1: see SketchFeatureResponse.produces above - always BODY for an
    # ExtrudeFeature today (Boss and Cut alike).
    produces: Produces


class SubShapeRefSchema(BaseModel):
    """C2: the wire (pydantic) counterpart to `app.document.models.
    SubShapeRef` - B1 built that dataclass and its resolver with no consumer
    yet, so no pydantic schema existed for it either; this is the first
    Feature payload to embed one (`CreatePlaneFeatureCreate.face_ref`).
    Converted to/from the domain dataclass in `app.document.router`, the
    same plain-BaseModel-vs-dataclass split every other schema/model pair
    in this file already keeps."""

    body_id: str
    shape_type: SubShapeType
    index: int


class FaceAppearanceSchema(BaseModel):
    """The Appearance tool: a Part's own appearance for one face (`models.FaceAppearance`). `face.shape_type` is "face".
    `index` in a response is the stored one; `current_index` is where the face is now (it is re-found by its signature
    after an edit) and `unresolved` says why it could not be found ("no_match", "ambiguous", "missing_body")."""

    face: SubShapeRefSchema
    appearance: dict
    current_index: int | None = None
    unresolved: str | None = None


class AppearanceOverrideSchema(BaseModel):
    """The Appearance tool (`docs/appearance-tool-scope.md` D2, section 6): one override in an assembly
    (`models.AppearanceOverride`). As a PUT body, `appearance: null` clears the override with this target; anything
    else sets or replaces it. `path` is an occurrence path from the assembly (`#pattern:` segments allowed; "" = the
    Whole assembly, or with `body_id` one of its own bodies); `scope` is null, "pattern" (with `pattern_id`, every copy
    of the pattern whose source is the last segment of `path`) or "same_part" (with `part_id` and an empty `path`)."""

    path: str = ""
    scope: str | None = None
    pattern_id: str | None = None
    part_id: str | None = None
    body_id: str | None = None
    face: SubShapeRefSchema | None = None
    appearance: dict | None = None


class AppearanceOverrideResponse(AppearanceOverrideSchema):
    """One override as `GET /parts/{id}/appearance-overrides` lists it. `legacy`: it comes from an Occurrence's old
    `color` field and has no override record of its own. `unresolved`: why its target can't be found in the assembly
    as it is now ("occurrence_not_found", "pattern_copy_not_found", "pattern_not_found", "part_not_resolved",
    "part_not_placed", "body_not_found", "no_match", "ambiguous") - kept, but ignored until it resolves again.
    `face_current_index`: where a face override's face is now."""

    legacy: bool = False
    unresolved: str | None = None
    face_current_index: int | None = None


class AppearanceOverridesResponse(BaseModel):
    overrides: list[AppearanceOverrideResponse] = []


class MeasureEntityRefSchema(BaseModel):
    """Measure tool: one already-picked entity - `occurrence_id` (`""` for
    the currently-open Part's own root content, non-empty for a placed
    Occurrence, mirroring `MateEntityRefResponse`'s identical convention)
    plus the sub-shape itself. Assembly-testing bug fix: `MeasureRequest`
    previously carried bare `SubShapeRefSchema`s only, always resolved
    against the URL's own `part_id` - a face picked on a placed Occurrence
    (a *different* Part's own body cache) could never resolve, always
    `missing_reference` regardless of which face was actually picked."""

    occurrence_id: str = ""
    # O3a (docs/origin-scope.md section 7): exactly one of the two. `origin_item` names an Origin item of the occurrence's Part (or
    # of the open Part for `""`): "origin", "x" / "y" / "z", "XY" / "XZ" / "YZ". Checked by the router (422 `invalid_measure_selection`).
    subshape_ref: SubShapeRefSchema | None = None
    origin_item: Literal["origin", "x", "y", "z", "XY", "XZ", "YZ"] | None = None


class MeasureRequest(BaseModel):
    """Measure tool: the wire payload for POST /parts/{part_id}/measure - 1
    or 2 [MeasureEntityRefSchema]s (an already-picked vertex/edge/face,
    optionally on a placed Occurrence). Order is cosmetic only (which ref
    becomes point_a/shape1 vs point_b/shape2 in the response) - every named
    result (axis_distance, normal_distance) is symmetric in its two inputs,
    so swapping refs never changes what's reported, just which point is
    labelled A vs B."""

    refs: list[MeasureEntityRefSchema]

    @field_validator("refs", mode="before")
    @classmethod
    def _wrap_legacy_flat_refs(cls, value: Any) -> Any:
        """Backward compatibility: before the assembly-testing bug fix that
        added `occurrence_id`, a ref's *only* wire shape was a bare
        `{body_id, shape_type, index}` - still accepted here, defaulting to
        `occurrence_id=""` (this Part's own root content), the exact
        meaning that shape already had. Anything already carrying its own
        `subshape_ref` key (the new, assembly-aware shape) passes through
        unchanged."""
        if not isinstance(value, list):
            return value
        return [
            {"occurrence_id": "", "subshape_ref": item}
            if isinstance(item, dict) and "subshape_ref" not in item and "body_id" in item
            else item
            for item in value
        ]


class FaceOwnerFeaturesRequest(BaseModel):
    """`POST /parts/{part_id}/face-owner-features` (bug report 2026-11-17 item 2A): faces picked for a Pattern / Mirror scope, as the
    selection sends them (`MeasureRequest`'s ref shape, a bare `{body_id, shape_type, index}` included). `rollback_excluded_feature_ids`:
    the Features the client has rolled back, which made nothing."""

    faces: list[MeasureEntityRefSchema]
    rollback_excluded_feature_ids: list[str] = []

    @field_validator("faces", mode="before")
    @classmethod
    def _wrap_legacy_flat_refs(cls, value: Any) -> Any:
        return MeasureRequest._wrap_legacy_flat_refs(value)


class FaceOwnerEntry(BaseModel):
    face: MeasureEntityRefSchema
    feature_id: str


class FaceOwnerFeaturesResponse(BaseModel):
    """One entry per requested face, in order: the Feature that made it (`app.document.face_owner`)."""

    features: list[FaceOwnerEntry]


class ComponentPatternDirectionFromRefRequest(BaseModel):
    """Bug fix (assembly testing: "pattern component tool: selecting a
    custom line to use as a direction always seems to silently fail and
    fall back to using an X/Y/Z direction vector"): `ComponentPatternPanel`
    previously had no way at all to resolve a picked edge into a direction -
    only typed X/Y/Z fields (see `ComponentPatternAxisPreset`'s own doc
    comment). This is the wire payload for `POST /parts/{part_id}/
    component-pattern-direction`, which lets the client resolve a picked
    edge (any placed Occurrence's own geometry, or the root Part's own body,
    exactly like [MeasureEntityRefSchema]) into a plain direction vector
    *once*, at pick time - deliberately not a `direction_ref` stored on
    `ComponentPattern` itself (`ComponentPatternAxis`'s own docstring: a
    `ComponentPattern`'s direction/axis are free world-space vectors, never
    re-resolved from geometry on every `assembly-mesh` fetch, to keep that
    expansion path OCCT-free by design). The resolved vector is sent back to
    the client, which then treats it exactly like any other `custom`
    direction value - no new field on `ComponentPatternCreate`/`Update` at
    all."""

    ref: MeasureEntityRefSchema


class ComponentPatternDirectionFromRefResponse(BaseModel):
    direction: tuple[float, float, float]


class AxisSchema(BaseModel):
    """A `gp_Ax1` (origin + direction), for a circular edge's or
    cylindrical face's own fitted axis."""

    origin: tuple[float, float, float]
    direction: tuple[float, float, float]


class MeasurementResultSchema(BaseModel):
    """The response to a Measure query - one flat, mostly-optional schema
    (matching this file's existing convention for a multi-shaped response,
    e.g. FeatureResponse) rather than a tagged union, since which fields are
    populated already fully describes what was measured. Single-entity
    fields (point/length/area/radius/diameter/center/axis/normal/
    point_on_face) are set by a 1-ref request; two-entity fields (distance/
    point_a/point_b/delta are always set, axis_distance/axes_parallel/
    normal_distance/faces_parallel only when detected) are set by a 2-ref
    request. See `app.document.measure.MeasurementResult`, this schema's
    plain-dataclass domain counterpart."""

    # Single-entity fields.
    point: tuple[float, float, float] | None = None
    length: float | None = None
    area: float | None = None
    radius: float | None = None
    diameter: float | None = None
    center: tuple[float, float, float] | None = None
    axis: AxisSchema | None = None
    normal: tuple[float, float, float] | None = None
    point_on_face: tuple[float, float, float] | None = None
    # Two-entity fields - distance/point_a/point_b/delta always set for a
    # 2-ref request; the rest only when the specific relationship holds.
    distance: float | None = None
    point_a: tuple[float, float, float] | None = None
    point_b: tuple[float, float, float] | None = None
    delta: tuple[float, float, float] | None = None
    axis_distance: float | None = None
    axes_parallel: bool | None = None
    normal_distance: float | None = None
    faces_parallel: bool | None = None
    # O3a: the angle in degrees (0..90) between two lines, a line and a plane, or two planes, when one side is an Origin axis or
    # plane (`docs/origin-scope.md` section 7); null otherwise.
    angle_degrees: float | None = None
    # Volume (mm^3)/mass (g) of every distinct Body among the request's refs,
    # keyed by Body id - see `app.document.measure.MeasurementResult`'s own
    # doc comment for the exact population rules.
    body_volumes: dict[str, float] | None = None
    body_masses: dict[str, float] | None = None


class ExternalVertexReferenceCreate(BaseModel):
    """Sketcher-roadmap Phase 4.3 v1: the payload for the new materialize-
    a-body-vertex-as-a-Point endpoint - the wire counterpart to
    `app.sketch.models.ExternalVertexReference`. Deliberately its own small
    schema rather than reusing `SubShapeRefSchema` directly (which carries
    a `shape_type` that would always have to be `vertex` here anyway, per
    v1's own explicit scope - see the roadmap doc's own "vertices only in
    v1" reasoning) - `app.document.router` converts this into the domain
    `ExternalVertexReference` at the same boundary every other schema/
    dataclass pair here already converts at."""

    body_id: str
    vertex_index: int


class ExternalReferenceStatus(BaseModel):
    """Reference-identity overhaul: one external-reference Point's health, as of a fresh refresh. `status` is `ok`, `followed` (re-found at a new index,
    informational), `potentially_moved` (bound on weaker evidence; confirm or re-attach) or `lost` (not found / consumed / ambiguous: never rebound).
    `reason` and `method` ("index" / "signature" / "history" / "position") say why; `candidates` lists the vertex indices a lost-as-ambiguous reference
    could be (empty otherwise), so a client can offer them."""

    point_id: str
    body_id: str
    # What `vertex_index` indexes: "vertex" (a Body vertex) or "circle_centre" (a circular Body EDGE whose centre the Point sits at).
    kind: str = "vertex"
    vertex_index: int
    status: str
    reason: str = ""
    method: str = ""
    candidates: list[int] = []


class ExternalReferenceReattach(BaseModel):
    """Re-attach an existing external-reference Point to a different Body vertex (the one the user picked as the replacement)."""

    body_id: str
    # The replacement for a "vertex" reference; omit for a "circle_centre" one.
    vertex_index: int | None = None
    # The replacement circular edge for a "circle_centre" reference (the Point then sits at that circle's centre); omit for a "vertex" one.
    edge_index: int | None = None


class ExternalEdgeReattach(BaseModel):
    """DIDSA-VR plan, phase 4.1: re-attach the two corner references of ONE edge in a single call: `point_ids` the two vertex-following external-reference Points
    (a pinned line's ends), `body_id` + `edge_index` the replacement edge."""

    point_ids: list[str]
    body_id: str
    edge_index: int


class ExternalEdgeReferenceCreate(BaseModel):
    """Sketcher-roadmap Phase 4.3 v2: the payload for the materialize-a-
    body-edge endpoint - same "deliberately its own small schema, not
    `SubShapeRefSchema`" reasoning as `ExternalVertexReferenceCreate`
    above (`shape_type` would always be `edge` here)."""

    body_id: str
    edge_index: int


class ExternalEdgeReferenceResponse(BaseModel):
    """Sketcher-roadmap Phase 4.3 v2: an edge external reference
    materializes as two Points (each exactly like
    `ExternalVertexReferenceCreate`'s own response would return) plus a
    real Line between them - this bundles all three into one response so
    the client can populate its local Point/Line state from a single
    round trip, the same way `create_line`'s own response already
    carries everything a freshly-created Line's endpoints need."""

    line: LineResponse
    start_point: PointResponse
    end_point: PointResponse


class ConvertVertexCreate(BaseModel):
    """Sketcher-roadmap Phase 9 v2 (Convert Entities): the payload for
    materializing a Body vertex as a real, *associative* Point in the
    active Sketch - deliberately its own schema, not
    `ExternalVertexReferenceCreate`, since the two endpoints create
    genuinely different things even though both are now backed by
    `Sketch.add_or_reuse_external_vertex_reference`: this one's Point is
    meant to participate in ordinary sketch geometry (profile detection,
    Extrude) as real, non-construction geometry, not to be a pinned
    dimensioning target - see `app.document.router.convert_body_vertex`'s
    own doc comment for the full picture, including what "associative"
    means here (staleness detection and the feature-tree lost-reference
    indicator both fall out for free) and its one known limitation
    (inherited, not introduced: dragging one snaps back on the next
    solve, same as every other external-reference Point)."""

    body_id: str
    vertex_index: int
    # DIDSA-VR plan, phase 2: true when the client wants the Point only to point the sketch at the part's own corner (it is flagged in `Sketch.reference_ids`, and
    # cleaned up once nothing depends on it). False (the default, every earlier client) makes ordinary geometry, and takes a flagged Point over as real.
    reference: bool = False


class ConvertEdgeCreate(BaseModel):
    """Convert Entities' edge-shaped sibling to `ConvertVertexCreate` - see
    that schema's own doc comment for why this is a separate concept from
    `ExternalEdgeReferenceCreate` despite the identical wire shape.

    On-device feedback ("when offsetting an edge, a line or curve is
    created on the edge - these lines should be construction"): defaults
    to `False` (real, extrude-participating geometry), matching every
    prior behavior - Convert Entities itself still wants a real, non-
    construction copy of the picked edge. Offset's own edge-to-seed
    conversion (`SketchController.pickBodyEdgeForOffset`) passes `True`
    instead - that seed is never meant to be its own profile boundary,
    only a reference for the offset distance to measure from."""

    body_id: str
    edge_index: int
    construction: bool = False
    # See `ConvertVertexCreate.reference`: the Points and the Line / Circle / Arc made (or reused, if not yet real) are flagged as reference helpers.
    reference: bool = False


class ConvertFaceCreate(BaseModel):
    """DIDSA-VR plan, phase 2.2: a flat face of the part standing perpendicular to the sketch plane (its edge-on view is a line), or a round face (cylinder / cone /
    sphere / torus) whose axis is perpendicular to the sketch plane (a hole's wall seen from above, even a blind one whose rim is not in the plane), as something
    the sketch can dimension to. `reference` is as on `ConvertEdgeCreate`."""

    body_id: str
    face_index: int
    construction: bool = True
    reference: bool = False


class ConvertEdgeResponse(BaseModel):
    """Convert Entities' edge-shaped sibling to `ExternalEdgeReferenceResponse`
    - same "one response carries the new entity and both Points" reasoning.
    `start_point`/`end_point` may each be either a freshly created,
    associative Point or one this Sketch already had tracking the exact
    same Body vertex (see `Sketch.add_or_reuse_external_vertex_reference`)
    - the client should upsert by id either way, same as it already
    treats `create_line`'s own endpoint response.

    On-device feedback ("when I offset a curved edge it creates a straight
    line"): exactly one of `line`/`arc`/`circle` is ever set now - a
    coplanar circular Body edge resolves as a real `arc` instead of always
    `line` (its own chord), matching `PointRef`'s established "exactly one
    of several optional fields" convention. `center_point` is only present
    alongside `arc`/`circle` - v1 limitation, spelled out on
    `router.convert_body_edge`'s own doc comment: unlike `start_point`/
    `end_point`, the center is a plain, non-associative Point (no existing
    mechanism pins a circular edge's own center the way a vertex reference
    does), so it won't itself track a later change to the Body's shape -
    only the Arc's start/end will, via the same 'lost reference' machinery
    every other external reference already has.

    On-device feedback ("offsetting the circular edge of a cylinder fails
    with a degenerate_edge error"): `circle` is set instead of `line`/`arc`
    for a *full* circular Body edge (both topological endpoints the same
    Body vertex, e.g. a cylinder's rim or a drilled hole) - previously
    always rejected with a `degenerate_edge` 422 before curve-type
    detection ever ran, since a full circle has no distinct `start_point`/
    `end_point` for the old chord-Line/Arc shape to hang off of. `start_
    point`/`end_point` are meaningless for this case and are simply set
    equal to `center_point` (kept required on the wire shape rather than
    made optional, so existing clients that always read `start_point`/
    `end_point` don't need a third null-check) - only `circle`/
    `center_point` carry real information here."""

    line: LineResponse | None = None
    arc: ArcResponse | None = None
    circle: CircleResponse | None = None
    ellipse: EllipseResponse | None = None  # reference-overhaul R-F: a full elliptical edge lying in the sketch plane
    # Bug report 2026-11-18 part C (all optional, additive): an edge not in the sketch plane is projected square onto it (`app.sketch.projection`), so it
    # can also come back as an elliptical arc (a circle seen at an angle), a spline (a free-form edge), a lone `point` (a straight edge along the
    # normal; `start_point` / `end_point` are that point too) or a whole `ellipse` / `circle` / `line` it did not before. `start_point` / `end_point`
    # are the shape's ends (a spline's first and last through points; for an ellipse, its centre, as before). A closed free-form edge makes two splines:
    # the first is here, the rest in `more`, each in this same shape.
    ellipse_arc: EllipseArcResponse | None = None
    spline: SplineResponse | None = None
    point: PointResponse | None = None
    more: list["ConvertEdgeResponse"] | None = None
    # Plan part C2: on an item of `convert-entities/sketch`'s answer, the source Sketch entity (or loose Point) it was projected from.
    source_entity_id: str | None = None
    start_point: PointResponse
    end_point: PointResponse
    center_point: PointResponse | None = None


class ConvertSketchCreate(BaseModel):
    """Bug report 2026-11-18 plan part C2: convert another Sketch's entities into this one, projected square onto its plane, each following its source.
    `source_sketch_feature_id` must come EARLIER in the Part's feature list than this Sketch. `entity_ids` (entity or loose Point ids of the source; a
    pattern / mirror instance's copy by its expanded id; a Polygon / Slot / Rectangle by its own id, meaning its Lines and Arcs) picks some; absent, the
    whole Sketch is converted: every curve entity and every Point that belongs to no entity, its construction geometry only when `include_construction`.
    `construction` and `reference` are as on `ConvertEdgeCreate` (what is made is construction geometry / a reference helper)."""

    source_sketch_feature_id: str
    entity_ids: list[str] | None = None
    construction: bool = False
    reference: bool = False
    include_construction: bool = False


class ConvertSketchSkipped(BaseModel):
    """A source entity `convert-entities/sketch` did not convert, and why: `text` (a Text entity: its outlines are a font's, not sketch geometry),
    `not_found` (no such entity or Point in the source), `degenerate` (a shape with no length or radius), `square_line` (a 3D sketch's line square to this Sketch: only its ends can be taken)."""

    entity_id: str
    reason: str
    message: str = ""


class ConvertSketchResponse(BaseModel):
    """Everything `convert-entities/sketch` made, each item in `ConvertEdgeResponse`'s shapes with its `source_entity_id` (a closed free-form source makes two
    items with the same source), plus what it skipped."""

    items: list[ConvertEdgeResponse]
    skipped: list[ConvertSketchSkipped] = []


class ConvertFaceResponse(BaseModel):
    """`kind == "line"`: the face stands perpendicular to the sketch plane and `line` runs between its two extreme corners, projected (`start_point` / `end_point` are
    live vertex references). `kind == "centre"`: a round face whose axis is perpendicular to the sketch plane; `center_point` is a live `circle_centre` reference
    at the axis, taken from one of the face's circular edges (so it follows and is flagged like any other reference); no shape is made."""

    kind: Literal["line", "centre"]
    line: LineResponse | None = None
    start_point: PointResponse | None = None
    end_point: PointResponse | None = None
    center_point: PointResponse | None = None


class Sketch3DEntityRefSchema(BaseModel):
    """The wire counterpart to `app.document.models.Sketch3DEntityRef`: a line or a point of a 3D sketch."""

    feature_id: str
    entity_type: Sketch3DEntityType
    entity_id: str


class PointRefSchema(BaseModel):
    """C4: the wire counterpart to `app.document.models.PointRef` - exactly
    one of `vertex_ref`/`sketch_point_ref` should be supplied, matching
    `PointRef`'s own "one of three optional fields" convention (see its
    docstring); not enforced here, checked by
    `app.document.router._validate_point_ref`."""

    vertex_ref: SubShapeRefSchema | None = None
    sketch_point_ref: SketchEntityRefSchema | None = None
    # The part origin (`docs/origin-scope.md` section 4.2): exactly one of the four (`app.document.router._validate_point_ref`).
    fixed_point: Literal["origin"] | None = None
    sketch_3d_ref: Sketch3DEntityRefSchema | None = None  # a point


class AxisRefSchema(BaseModel):
    """The wire counterpart to `app.document.models.AxisRef` (`docs/origin-scope.md` section 4.2): exactly one of `fixed_axis`
    (an Origin axis), `edge_ref`, `face_ref` (a cylinder) or `sketch_line_ref` should be supplied; not enforced here, checked by
    `app.document.router._validate_axis_ref`. It replaced `PatternDirectionRefSchema` and `PatternAxisRefSchema` and keeps their
    key names, so an older client's request still parses and a response only gains keys."""

    edge_ref: SubShapeRefSchema | None = None
    face_ref: SubShapeRefSchema | None = None
    sketch_line_ref: SketchEntityRefSchema | None = None
    fixed_axis: FixedAxis | None = None
    sketch_3d_ref: Sketch3DEntityRefSchema | None = None  # a line


class SketchOriginSchema(BaseModel):
    """The wire counterpart to `app.document.models.SketchOrigin`: exactly one of `point_ref` (a Body vertex or a Sketch Point of an EARLIER Sketch) or
    `circle_centre_ref` (a circular Body edge, whose centre is used). Validated by `app.document.router._validate_sketch_origin`."""

    point_ref: PointRefSchema | None = None
    circle_centre_ref: SubShapeRefSchema | None = None


class SketchOriginUpdate(BaseModel):
    """Body of `PATCH .../features/{feature_id}/sketch-origin`: a concrete origin, "auto" (the default for the Sketch's anchor, worked out now against the Sketch's current
    orientation) or null (the anchor plane's own origin)."""

    origin: SketchOriginSchema | Literal["auto"] | None = None


class SketchAlignmentUpdate(BaseModel):
    """Body of `PATCH .../features/{feature_id}/sketch-alignment`: the straight Body edge or Sketch Line (of an EARLIER Sketch) whose direction becomes the Sketch's +X
    axis, or null to go back to the anchor plane's own axes. Flip and rotate then act relative to that edge."""

    x_axis_ref: "SketchOrEdgeRefSchema | None" = None


class SketchFeatureCreate(BaseModel):
    """Creates a SketchFeature wrapping a brand-new, empty Sketch, either on
    one of the three fixed reference planes (`plane`) or (C3) anchored to an
    existing `CreatePlaneFeature` (`plane_feature_id`) - exactly one of the
    two must be supplied (see
    `app.document.router._validate_sketch_feature_payload`, same "payload
    shape validated by the API layer" split every other mutually-exclusive
    Feature field already uses). There is no "wrap an existing Sketch" mode,
    since the out-of-scope "tap a locked Feature to re-edit its sketch" flow
    is the only case that would need one."""

    plane: Plane | None = None
    plane_feature_id: str | None = None
    # Sketch origin (docs/view-override-edit-alone-sketch-origin-plan.md Item 3): omitted / null = the anchor plane's own origin (today's behaviour, so DIDSA-VR, the AI
    # plan and older clients are unchanged). "auto" = the server picks a default and stores the concrete result: the bottom-left corner of a Body face the Sketch sits on
    # (as the Sketch is oriented), or the centre of a disc face's rim; the plane's own origin for anything else.
    origin: SketchOriginSchema | Literal['auto'] | None = None


# `type` is a discriminator, same pattern as app.sketch.schemas'
# SketchEntityResponse.
class SketchFeatureResponse(FeatureResponseBase):
    type: Literal["sketch"] = "sketch"
    id: str
    sketch_id: str
    # C3: echoes SketchFeature.plane_feature_id - null for a Sketch on one of
    # the three fixed reference planes (the common case, unchanged from
    # before C3), set for one anchored to a custom plane instead.
    plane_feature_id: str | None = None
    locked: bool
    # B1: what this Feature contributes, for the client tree's grouping
    # (B3) - see app.document.models.Feature.produces.
    produces: Produces
    # The stored origin (null = the anchor plane's own origin) and, when set and it resolves, where it is in the world (mm, already projected onto the plane). A lost
    # origin reference reports `origin.point_ref.vertex_ref` (or `origin.circle_centre_ref`) in `lost_references` and has no `resolved_origin`.
    origin: SketchOriginSchema | None = None
    resolved_origin: tuple[float, float, float] | None = None
    # Sketch alignment (item 2 of the 2026-11-11 feedback): the stored reference (a straight Body edge or a Sketch Line of an earlier Sketch whose direction is the Sketch's
    # +X axis), and THE RESOLVED FRAME in world coordinates, always present when it can be worked out: anchor plane -> alignment -> flip / turns -> origin, exactly the
    # vectors `basis_for_sketch` uses, so a Sketch point (u, v) is at `resolved_frame_origin + u * resolved_x_axis + v * resolved_y_axis`. A flipped Sketch's frame is
    # left-handed (x cross y = -normal). `resolved_origin` keeps its old meaning (set only for a stored origin that resolves). A lost alignment reports
    # `x_axis_ref.edge_ref` / `x_axis_ref.sketch_entity_ref` in `lost_references` and the frame is the unaligned one.
    x_axis_ref: "SketchOrEdgeRefSchema | None" = None
    resolved_frame_origin: tuple[float, float, float] | None = None
    resolved_x_axis: tuple[float, float, float] | None = None
    resolved_y_axis: tuple[float, float, float] | None = None
    resolved_normal: tuple[float, float, float] | None = None
    # The anchor plane's axes AFTER the alignment but BEFORE this Sketch's flip / turns: what a client that applies flip / turns itself (the orientation step) starts from.
    # Equal to the plane's own axes for an unaligned Sketch.
    aligned_x_axis: tuple[float, float, float] | None = None
    aligned_y_axis: tuple[float, float, float] | None = None
    # Sketcher-roadmap Phase 4.3 v1: true whenever at least one of this
    # Sketch's `external_references` (a Point tracking a Body vertex) no
    # longer resolves against the Part's *current* Bodies - resolved live
    # on every response the same soft-fail-without-raising way
    # `_create_plane_feature_response`'s own `origin`/`normal` fields
    # already are (see `app.document.router._feature_response`'s
    # SketchFeature branch), so one Sketch with a since-broken reference
    # never fails the whole `GET .../features` list. Always false for a
    # Sketch with no external references at all - the common case, and the
    # only case before this field existed.
    has_lost_reference: bool = False
    # Reference-identity overhaul (docs/reference-identity-design.md): which external-reference Points are lost (not found, consumed by an upstream
    # feature, or found ambiguously - never silently rebound), which are bound but "potentially moved" (bound on weaker evidence; the user should look
    # and can confirm or re-attach), and which were re-found at a new index automatically (informational). `reference_reasons` maps each of those ids
    # to a short machine-readable reason ("no_match", "ambiguous", "body_missing", "consumed_by_<feature>", "nearest_of_identical_vertices", ...).
    lost_reference_point_ids: list[str] = []
    moved_reference_point_ids: list[str] = []
    followed_reference_point_ids: list[str] = []
    reference_reasons: dict[str, str] = {}


class SketchOrEdgeRefSchema(BaseModel):
    """The wire counterpart to `app.document.models.SketchOrEdgeRef` - used
    wherever `SweepFeature`/`SweptSurfaceFeature.path_refs` and
    `LoftFeature`/`LoftSurfaceFeature.guide_curves` (each guide a list) previously accepted
    a plain `SketchEntityRefSchema`.

    Deliberately NOT `PointRefSchema`'s own two-nested-field shape
    (`sketch_entity_ref: SketchEntityRefSchema | None` /
    `edge_ref: SubShapeRefSchema | None`) - `sketch_id`/`entity_type`/
    `entity_id` are inlined flat instead, exactly matching
    `SketchEntityRefSchema`'s own field names, so every existing `path_refs`/
    `guide_curves` entry already sent by this app's client (and every
    existing test payload) keeps parsing identically, unchanged, with
    `edge_ref` left unset - this new field is purely additive. Exactly one
    of (`sketch_id`+`entity_type`+`entity_id` all set) or (`edge_ref` set)
    is enforced by the router (`_validate_sketch_or_edge_refs`), not here.

    `curve_feature_id` (Curve features): names a `CurveFeature` in this Part
    instead of a Sketch entity or a Body edge - exactly one of the three is
    ever set now, same additive widening reasoning as `edge_ref`'s own
    addition above.

    `sketch_3d_feature_id` + `sketch_3d_line_id`: a line of a 3D sketch, the fourth kind, flat like the first."""

    sketch_id: str | None = None
    entity_type: SketchEntityType | None = None
    entity_id: str | None = None
    edge_ref: SubShapeRefSchema | None = None
    curve_feature_id: str | None = None
    sketch_3d_feature_id: str | None = None
    sketch_3d_line_id: str | None = None


SketchFeatureResponse.model_rebuild()
SketchAlignmentUpdate.model_rebuild()


class PlaneRefSchema(BaseModel):
    """C5: the wire counterpart to `app.document.models.PlaneRef` - exactly
    one of `face_ref`/`fixed_plane`/`plane_feature_id` should be supplied,
    matching `PlaneRef`'s own "one of three optional fields" convention
    (see its docstring); not enforced here, checked by
    `app.document.router._validate_plane_ref`. Lets OFFSET_FACE/MIDPLANE/
    PARALLEL_TO_FACE_THROUGH_VERTEX reference a Body face, a fixed
    reference plane, or an existing CreatePlaneFeature, instead of only a
    Body face as in C2-C4."""

    face_ref: SubShapeRefSchema | None = None
    fixed_plane: Plane | None = None
    plane_feature_id: str | None = None


class CreatePlaneFeatureCreate(BaseModel):
    """Creates a CreatePlaneFeature (C2/C3/C4/C5) - exactly one combination
    of fields should be supplied, matching `plane_type`:
    - `OFFSET_FACE`: `face_refs` (one entry), `offset`.
    - `MIDPLANE`: `face_refs` (two entries).
    - `NORMAL_TO_LINE_AT_POINT`: `line_ref`, `point_ref`; or `sketch_3d_line_ref`, `sketch_3d_point_ref` (a 3D sketch's).
    - `NORMAL_TO_CURVE_AT_POINT`: `line_ref` (an Arc, despite the field's
      name - see `PlaneType`'s own doc comment), `point_ref`.
    - `NORMAL_TO_EDGE_THROUGH_VERTEX`: `edge_ref`, `vertex_ref`.
    - `PARALLEL_TO_FACE_THROUGH_VERTEX`: `face_refs` (one entry), `vertex_ref`.
    - `THREE_POINTS`: `point_refs` (three entries).
    - `SQUARE_TO_LINE`: `along` (a line, arc or spline of a 2D sketch, a line of a 3D sketch, a Body edge or a curve feature), exactly one of
      `through`, `at_fraction` (0 to 1, by length) or `at_distance` (mm), and `from_end`.
    See `app.document.router._validate_create_plane_payload` for the exact
    combination check (not encoded here, mirroring `ExtrudeFeatureCreate`'s
    own Boss-vs-Cut `target_body_ids` split).

    `face_ref` (C2, singular) became `face_refs` (C3, a list) so MIDPLANE
    (and, C4, PARALLEL_TO_FACE_THROUGH_VERTEX) can reuse the same field as
    OFFSET_FACE. `vertex_ref` (C4) is likewise shared between
    NORMAL_TO_EDGE_THROUGH_VERTEX and PARALLEL_TO_FACE_THROUGH_VERTEX.
    `face_refs` entries became `PlaneRefSchema` (C5, was `SubShapeRefSchema`)
    so each entry can be a Body face, a fixed reference plane, or an
    existing CreatePlaneFeature."""

    plane_type: PlaneType
    face_refs: list[PlaneRefSchema] = []
    offset: float | None = None
    line_ref: SketchEntityRefSchema | None = None
    point_ref: SketchEntityRefSchema | None = None
    edge_ref: SubShapeRefSchema | None = None
    vertex_ref: SubShapeRefSchema | None = None
    point_refs: list[PointRefSchema] = []
    # NORMAL_TO_CURVE_FEATURE_AT_PARAMETER: a CurveFeature id plus a 0-1
    # arc-length fraction along it.
    curve_feature_id: str | None = None
    curve_parameter: float | None = None
    # NORMAL_TO_LINE_AT_POINT: a 3D sketch's line and one of its ends, instead of `line_ref` and `point_ref`.
    sketch_3d_line_ref: Sketch3DEntityRefSchema | None = None
    sketch_3d_point_ref: Sketch3DEntityRefSchema | None = None
    # SQUARE_TO_LINE.
    along: SketchOrEdgeRefSchema | None = None
    through: PointRefSchema | None = None
    at_fraction: float | None = None
    at_distance: float | None = None
    from_end: bool = False
    # How large it is drawn and picked: (min_x, min_y, max_x, max_y) in mm along its own axes, from its origin. Omitted: the server picks one.
    extent: tuple[float, float, float, float] | None = None


class CreatePlaneFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ExtrudeFeatureUpdate` - `plane_type` itself is never changed by an
    update (switching plane-construction method is a delete+recreate, not
    an edit); only the refs/offset for whichever type the Feature already
    is can be revised. Unlike `ExtrudeFeatureUpdate.target_body_ids`, there
    is no "omitted vs. explicit empty" distinction to make here - a
    CreatePlaneFeature's refs are never legitimately cleared to nothing
    while staying valid, so `None` unambiguously means "not provided,
    keep the current value" for every field below."""

    face_refs: list[PlaneRefSchema] | None = None
    offset: float | None = None
    line_ref: SketchEntityRefSchema | None = None
    point_ref: SketchEntityRefSchema | None = None
    edge_ref: SubShapeRefSchema | None = None
    vertex_ref: SubShapeRefSchema | None = None
    point_refs: list[PointRefSchema] | None = None
    curve_feature_id: str | None = None
    curve_parameter: float | None = None
    # NORMAL_TO_LINE_AT_POINT: a 3D sketch's line and one of its ends, instead of `line_ref` and `point_ref`.
    sketch_3d_line_ref: Sketch3DEntityRefSchema | None = None
    sketch_3d_point_ref: Sketch3DEntityRefSchema | None = None
    # SQUARE_TO_LINE. Naming one of `through`, `at_fraction` and `at_distance` lets go of the other two.
    along: SketchOrEdgeRefSchema | None = None
    through: PointRefSchema | None = None
    at_fraction: float | None = None
    at_distance: float | None = None
    from_end: bool | None = None
    # On a plane square to a line, puts back values it had (Cancel): nothing is asked of them, since the line may have got shorter, or gone, since they were saved.
    restore: bool = False
    # Its drawn size (see `CreatePlaneFeatureCreate.extent`), or `fit_extent` to have the server pick one again. An update with nothing else
    # in it changes only the size, and so also works on a plane whose reference is lost.
    extent: tuple[float, float, float, float] | None = None
    fit_extent: bool = False


class CreatePlaneFeatureResponse(FeatureResponseBase):
    type: Literal["create_plane"] = "create_plane"
    id: str
    plane_type: PlaneType
    # Echo of whichever refs/values were supplied - for edit-mode prefill,
    # same purpose B4's Extrude edit-prefill serves.
    face_refs: list[PlaneRefSchema] = []
    offset: float | None = None
    line_ref: SketchEntityRefSchema | None = None
    point_ref: SketchEntityRefSchema | None = None
    edge_ref: SubShapeRefSchema | None = None
    vertex_ref: SubShapeRefSchema | None = None
    point_refs: list[PointRefSchema] = []
    curve_feature_id: str | None = None
    curve_parameter: float | None = None
    # NORMAL_TO_LINE_AT_POINT: a 3D sketch's line and one of its ends, instead of `line_ref` and `point_ref`.
    sketch_3d_line_ref: Sketch3DEntityRefSchema | None = None
    sketch_3d_point_ref: Sketch3DEntityRefSchema | None = None
    # SQUARE_TO_LINE: what was asked for, then where the plane is: the line's length, and the fraction and distance in use, counted from the
    # end `from_end` names (below 0 or past the length for a point beside the ends of a straight line). None while the plane cannot be found.
    along: SketchOrEdgeRefSchema | None = None
    through: PointRefSchema | None = None
    at_fraction: float | None = None
    at_distance: float | None = None
    from_end: bool = False
    line_length: float | None = None
    fraction_in_use: float | None = None
    distance_in_use: float | None = None
    # `line_too_short`: the line got shorter than the stored `at_distance`, and the plane is at its end.
    warnings: list[str] = []
    # How large to draw and pick it (see `CreatePlaneFeatureCreate.extent`). None only while the plane cannot be found.
    extent: tuple[float, float, float, float] | None = None
    # Resolved world-space geometry (see app.document.models.ResolvedPlane)
    # for rendering - null when it can't currently be resolved (e.g. a
    # referenced Body/Sketch was deleted out from under it), rather than
    # failing the whole list/get response over one bad Feature. Always
    # non-null right after a successful create/update, since those
    # endpoints validate resolvability before ever constructing the
    # Feature - see app.document.router._validate_create_plane_payload.
    origin: tuple[float, float, float] | None = None
    normal: tuple[float, float, float] | None = None
    # C3: the plane's own in-plane basis, for a Sketch anchored to it (see
    # app.document.models.ResolvedPlane) to embed its local geometry, and
    # for the client to orient its rendered quad consistently with that
    # embedding rather than deriving its own (possibly different)
    # arbitrary in-plane orientation. Null exactly when origin/normal are.
    x_axis: tuple[float, float, float] | None = None
    y_axis: tuple[float, float, float] | None = None
    locked: bool
    produces: Produces


class HelixSegmentSchema(BaseModel):
    """One stretch of a helix: `turns` revolutions at `pitch` (axis advance per revolution; its sign
    is the direction along the axis, the same for every segment of a helix)."""

    pitch: float
    turns: float


class HelixPitchPointSchema(BaseModel):
    """A variable-pitch helix's `pitch` at axial distance `at` from its start (`HelixPitchPoint`)."""

    at: float
    pitch: float


class CurveFeatureCreate(BaseModel):
    """Creates a `CurveFeature` - exactly one combination of fields should
    be supplied, matching `curve_type`:
    - `HELIX`: `axis_ref`, `radius`, `right_handed`, the pitch as either `segments` (at least one
      `{pitch, turns}`) or `pitch_points` (at least two `{at, pitch}`, `at` from 0 increasing - the
      pitch varies smoothly between them; the helix is as tall as the last `at`),
      and optionally a taper: `end_radius` *or* `taper_angle_degrees` (not both; the angle is
      converted to `end_radius = radius + height * tan(angle)`, positive widening along the helix).
    - `INTERSECTION`: `sketch_feature_id_a`/`profile_refs_a`,
      `sketch_feature_id_b`/`profile_refs_b`.
    See `app.document.router._validate_curve_payload` for the exact
    combination check (not encoded here, mirroring `CreatePlaneFeatureCreate`'s
    own per-`plane_type` split)."""

    curve_type: CurveType
    axis_ref: PlaneRefSchema | None = None
    radius: float | None = None
    end_radius: float | None = None
    taper_angle_degrees: float | None = None
    segments: list[HelixSegmentSchema] = []
    pitch_points: list[HelixPitchPointSchema] = []
    right_handed: bool = True
    sketch_feature_id_a: str | None = None
    profile_refs_a: list[SketchEntityRefSchema] = []
    sketch_feature_id_b: str | None = None
    profile_refs_b: list[SketchEntityRefSchema] = []


class CurveFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `CreatePlaneFeatureUpdate` - `curve_type` itself is never changed by an
    update."""

    axis_ref: PlaneRefSchema | None = None
    radius: float | None = None
    # An explicit null clears the taper (constant radius); omitting keeps the current one.
    end_radius: float | None = None
    taper_angle_degrees: float | None = None
    # Either pitch form replaces the other: sending one clears the other.
    segments: list[HelixSegmentSchema] | None = None
    pitch_points: list[HelixPitchPointSchema] | None = None
    right_handed: bool | None = None
    sketch_feature_id_a: str | None = None
    profile_refs_a: list[SketchEntityRefSchema] | None = None
    sketch_feature_id_b: str | None = None
    profile_refs_b: list[SketchEntityRefSchema] | None = None


class CurveFeatureResponse(FeatureResponseBase):
    type: Literal["curve"] = "curve"
    id: str
    curve_type: CurveType
    axis_ref: PlaneRefSchema | None = None
    radius: float | None = None
    # The taper as stored (`end_radius`) and as an angle - both always returned; null: constant radius.
    end_radius: float | None = None
    taper_angle_degrees: float | None = None
    segments: list[HelixSegmentSchema] = []
    pitch_points: list[HelixPitchPointSchema] = []
    # The height along the axis (signed like the pitch): sum of pitch x turns over the segments, or
    # the last pitch point's `at`; null for an intersection curve.
    total_height: float | None = None
    # How many turns the helix makes (for pitch points, worked out from the pitch); null if not a helix.
    total_turns: float | None = None
    right_handed: bool = True
    sketch_feature_id_a: str | None = None
    profile_refs_a: list[SketchEntityRefSchema] = []
    sketch_feature_id_b: str | None = None
    profile_refs_b: list[SketchEntityRefSchema] = []
    # Resolved for rendering - null when it can't currently be resolved,
    # same soft-fail convention `CreatePlaneFeatureResponse.origin` uses.
    length: float | None = None
    closed: bool | None = None
    locked: bool
    produces: Produces


# --- 3D sketches (docs/3d-sketch-worker-briefs.md, "Agreed between sessions"). What each kind takes is checked by `app.sketch3d.validate`,
# whose refusals name the step and the reason; here only the types.


class Sketch3DPartRefSchema(BaseModel):
    """What a relation or size takes from the Part: exactly one of these, and which one depends on its kind."""

    plane: PlaneRefSchema | None = None
    edge: SubShapeRefSchema | None = None
    vertex: SubShapeRefSchema | None = None
    circle_centre: SubShapeRefSchema | None = None
    edge_middle: SubShapeRefSchema | None = None


class Point3DSchema(BaseModel):
    id: str
    x: float
    y: float
    z: float


class Line3DSchema(BaseModel):
    id: str
    a: str
    b: str
    construction: bool = False


class Bend3DSchema(BaseModel):
    point_id: str
    radius: float


class Relation3DSchema(BaseModel):
    id: str
    kind: str
    points: list[str] = []
    lines: list[str] = []
    axes: str = ""
    part: Sketch3DPartRefSchema | None = None
    inferred: bool = False


class Size3DSchema(BaseModel):
    id: str
    kind: str
    points: list[str] = []
    lines: list[str] = []
    axis: str = ""
    plane: str = ""
    part: Sketch3DPartRefSchema | None = None
    value: float
    label: str | None = None


class Sketch3DStateSchema(BaseModel):
    """A whole 3D sketch, millimetres and degrees."""

    points: list[Point3DSchema] = []
    lines: list[Line3DSchema] = []
    bends: list[Bend3DSchema] = []
    relations: list[Relation3DSchema] = []
    sizes: list[Size3DSchema] = []


class Sketch3DStepSchema(BaseModel):
    """One step: `op`, and the fields that step takes (the others are left out). `points` is a list of ids, but in `move` a place for each
    id."""

    model_config = ConfigDict(extra="forbid")

    op: str
    id: str | None = None
    x: float | None = None
    y: float | None = None
    z: float | None = None
    a: str | None = None
    b: str | None = None
    construction: bool | None = None
    kind: str | None = None
    points: list[str] | dict[str, tuple[float, float, float]] | None = None
    lines: list[str] | None = None
    axes: str | None = None
    axis: str | None = None
    plane: str | None = None
    part: Sketch3DPartRefSchema | None = None
    inferred: bool | None = None
    value: float | None = None
    label: str | None = None
    point_id: str | None = None
    radius: float | None = None
    ids: list[str] | None = None
    line_id: str | None = None
    parts: int | None = None
    spacing: float | None = None
    line_ids: list[str] | None = None
    distance: float | None = None
    copies: int | None = None
    join: bool | None = None
    at: str | None = None
    width: float | None = None
    depth: float | None = None
    height: float | None = None
    feet: bool | None = None


class Sketch3DFeatureCreate(BaseModel):
    state: Sketch3DStateSchema | None = None


class Sketch3DEditRequest(BaseModel):
    steps: list[Sketch3DStepSchema]
    dry_run: bool = False


class Sketch3DStateUpdate(BaseModel):
    state: Sketch3DStateSchema


class Sketch3DFeatureResponse(FeatureResponseBase):
    """The answer of every 3D sketch call, and its entry in the feature list. `state` is the sketch as solved against the Part now. `shared`:
    for each point three numbers; equal ones are one coordinate and 0 cannot move. `dropped` and `made` are about the edit just done."""

    type: Literal["sketch_3d"] = "sketch_3d"
    id: str
    state: Sketch3DStateSchema
    solved: bool
    freedoms: int
    free_point_ids: list[str]
    shared: dict[str, tuple[int, int, int]]
    dropped: list[str] = []
    made: dict[int, list[str]] = {}
    warnings: list[dict[str, Any]] = []
    locked: bool
    produces: Produces


class FilletFeatureCreate(BaseModel):
    """Prompt D: rounds every edge named in `edge_refs` (all must resolve to
    the same Body - see `app.document.fillet._mixed_body_selection`) with
    one shared `radius`. See `app.document.router._validate_fillet_payload`
    for the exact checks (non-empty `edge_refs`, each entry's `shape_type
    == EDGE`, `radius > 0`) - not encoded here, mirroring every other
    Feature's own "payload shape validated by the API layer" split."""

    edge_refs: list[SubShapeRefSchema] = []
    radius: float


class FilletFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ExtrudeFeatureUpdate`/`CreatePlaneFeatureUpdate` - `None` means "not
    provided, keep the current value" for both fields below."""

    edge_refs: list[SubShapeRefSchema] | None = None
    radius: float | None = None


class FilletFeatureResponse(FeatureResponseBase):
    type: Literal["fillet"] = "fillet"
    id: str
    edge_refs: list[SubShapeRefSchema] = []
    radius: float
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # FilletFeature (it modifies, rather than creates, a Body).
    produces: Produces


class ChamferEdgeOptionsSchema(BaseModel):
    """Feature 3: wire counterpart to `app.document.models.
    ChamferEdgeOptions` - see that dataclass for the semantics. `angle` is
    in degrees, exclusive `(0, 180)` (checked by `app.document.router.
    _validate_chamfer_edge_options`); `face_ref` must be a FACE."""

    face_ref: SubShapeRefSchema | None = None
    angle: float | None = None
    flip: bool = False


class ChamferFeatureCreate(BaseModel):
    """Prompt E: mirrors `FilletFeatureCreate` exactly, substituting
    `distance` for `radius` - see `app.document.router.
    _validate_chamfer_edge_refs`/`_validate_chamfer_distance` for the
    payload-shape checks (non-empty `edge_refs`, each entry's `shape_type
    == EDGE`, `distance > 0`)."""

    edge_refs: list[SubShapeRefSchema] = []
    distance: float
    # Feature 3: sparse per-edge angle/flip overrides, keyed by index into
    # `edge_refs` (JSON object keys arrive as strings; pydantic coerces).
    edge_options: dict[int, ChamferEdgeOptionsSchema] = {}


class ChamferFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `FilletFeatureUpdate`. `edge_options`: `None` (omitted) keeps the
    current value; `{}` clears every override. Note that replacing
    `edge_refs` while omitting `edge_options` keeps the existing index-keyed
    overrides, which the router then re-validates against the new edge
    count."""

    edge_refs: list[SubShapeRefSchema] | None = None
    distance: float | None = None
    edge_options: dict[int, ChamferEdgeOptionsSchema] | None = None


class ChamferFeatureResponse(FeatureResponseBase):
    type: Literal["chamfer"] = "chamfer"
    id: str
    edge_refs: list[SubShapeRefSchema] = []
    distance: float
    edge_options: dict[int, ChamferEdgeOptionsSchema] = {}
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # ChamferFeature (it modifies, rather than creates, a Body).
    produces: Produces


class RevolveFeatureCreate(BaseModel):
    """Prompt F: creates a RevolveFeature from an existing SketchFeature's
    closed Profile - mirrors `ExtrudeFeatureCreate` exactly (same
    `sketch_feature_id`/`target_body_ids` Boss-vs-Cut shape, same 422-if-Cut-
    is-empty check in `app.document.router._validate_target_body_ids`,
    generalized to accept a Body from either an ExtrudeFeature or a
    RevolveFeature), substituting `axis`/`angle` for
    `start_distance`/`end_distance`. A Sketch Line `axis`'s Sketch is not required to
    be the same Sketch as `sketch_feature_id`'s (confirmed explicitly - see
    `app.document.models.RevolveFeature`'s own docstring). Prompt G:
    `profile_refs` mirrors `ExtrudeFeatureCreate.profile_refs` exactly."""

    sketch_feature_id: str
    # The axis (`docs/origin-scope.md` section 4.2): any `AxisRef`; the old `axis_ref` (a Sketch Line) is no longer read.
    axis: AxisRefSchema
    angle: float
    mode: RevolveMode
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    # Thin revolve: see `app.document.models.RevolveFeature.thickness`.
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD

    @model_validator(mode="before")
    @classmethod
    def _no_removed_fields(cls, data):
        return _refuse_removed_fields(data, _REMOVED_REVOLVE_FIELDS)


class RevolveFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves, same omitted-vs-current-
    value convention as `ExtrudeFeatureUpdate` - `sketch_feature_id` is never
    revised (same as `ExtrudeFeatureUpdate` never revising its own source
    Sketch), only the axis/angle/mode/targets/profile selection of whichever
    Sketch this Feature already revolves."""

    # Omitted keeps the axis.
    axis: AxisRefSchema | None = None
    angle: float | None = None
    mode: RevolveMode | None = None
    target_body_ids: list[str] | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None
    # `thickness` distinguishes omitted (keep) from an explicit null (back to a solid revolve), like ExtrudeFeatureUpdate.
    thickness: float | None = None
    thickness_direction: ThicknessDirection | None = None

    @model_validator(mode="before")
    @classmethod
    def _no_removed_fields(cls, data):
        return _refuse_removed_fields(data, _REMOVED_REVOLVE_FIELDS)


class RevolveFeatureResponse(FeatureResponseBase):
    type: Literal["revolve"] = "revolve"
    id: str
    sketch_feature_id: str
    axis: AxisRefSchema
    angle: float
    mode: RevolveMode
    locked: bool
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # RevolveFeature (Boss and Cut alike, mirroring ExtrudeFeature).
    produces: Produces


# A fabrication (docs/fabrications-worker-briefs.md, "A fabrication's state" and "The API"). What the numbers may be is asked by
# `app.fabrication.state`, which also reads the file.


class FabricationSectionSchema(BaseModel):
    """One section: `dims` in mm by the names of its `shape`; `outline` (`loops`, `origin`) for the shape `own`."""

    key: str | None = None
    family: str | None = None
    name: str
    standard: str | None = None
    shape: str
    dims: dict[str, Any] = {}
    source: Literal["catalogue", "typed", "own"]
    outline: dict[str, Any] | None = None


class FabricationUsedSectionSchema(BaseModel):
    key: str
    section: FabricationSectionSchema
    material: MaterialAssignmentSchema | None = None


class FabricationSourceSchema(BaseModel):
    """One line (`line`), or a whole sketch, 2D or 3D (`sketch_feature_id`), but for the lines in `except`. An answer has the keys of its kind
    only. A pattern copy of a 2D sketch is written `<pattern>#<row>,<column>#<line>` in answers; `<pattern>#<number>#<line>` is taken too. `way`, of the edge of a body: from its
    start to its end. Like `up` it is filled in when a sent state leaves it out, and then stays."""

    model_config = ConfigDict(populate_by_name=True)

    id: str
    section: str
    line: SketchOrEdgeRefSchema | None = None
    sketch_feature_id: str | None = None
    excepted: list[str] = Field([], alias="except")
    way: tuple[float, float, float] | None = None

    @model_serializer(mode="wrap")
    def _its_own_keys(self, handler):
        other = ("sketch_feature_id", "except", "excepted") if self.line is not None else ("line",)
        if self.line is None or self.line.edge_ref is None:
            other += ("way",)
        return {name: value for name, value in handler(self).items() if name not in other}


class FabricationMemberChoiceSchema(BaseModel):
    section: str | None = None
    up: tuple[float, float, float] | None = None
    turn: float = 0.0
    mirror: bool = False
    anchor: int | str = 5
    shift: tuple[float, float] = (0.0, 0.0)


class FabricationJointChoiceSchema(BaseModel):
    ends: list[str]
    kind: str
    order: list[str] | None = None
    radius: float | None = None
    gap: float | None = None


class FabricationStateSchema(BaseModel):
    sections: list[FabricationUsedSectionSchema] = []
    sources: list[FabricationSourceSchema] = []
    members: dict[str, FabricationMemberChoiceSchema] = {}
    joints: list[FabricationJointChoiceSchema] = []
    gap: float = 0.0


class FabricationFeatureCreate(BaseModel):
    state: FabricationStateSchema


class FabricationStateUpdate(BaseModel):
    """The whole state, every time. `dry_run`: the answer it would get, and nothing is changed. `numbered`: with the `item` of each member, for
    which the whole Part is built; a client that sends a change with every tap does without."""

    state: FabricationStateSchema
    dry_run: bool = False
    numbered: bool = True


class FabricationEndResponse(BaseModel):
    """`angle_deg`: how far the cut is from square. `plane_deg`: which way it leans, round the section from its x towards its y."""

    angle_deg: float
    plane_deg: float
    cut: Literal["square", "mitre", "cope", "compound"]


class FabricationMemberResponse(BaseModel):
    """One body. `line_ids`: the member ids of its lines, several for a bent piece. `section`: its key in the state. `start` and `end`: on the
    middle line of the section. `up`: the one in use, which is not the stored one of a member that is `turned_over`. `mass_kg`: null without
    a material. `item`: its number in the cut list; null, too, when that was not asked for."""

    id: str
    line_ids: list[str]
    body_id: str
    source_id: str
    section: str
    start: tuple[float, float, float]
    end: tuple[float, float, float]
    up: tuple[float, float, float]
    length_mm: float
    mass_kg: float | None
    item: int | None = None
    ends: tuple[FabricationEndResponse, FabricationEndResponse]


class FabricationJointResponse(BaseModel):
    ends: list[str]
    at: tuple[float, float, float]
    kind: str
    order: list[str] | None
    radius: float | None
    gap: float
    chosen: bool
    possible: list[str]


class FabricationWarning(BaseModel):
    code: str
    message: str
    member_ids: list[str] = []
    ends: list[str] = []


_Stock = Annotated[float, Field(gt=0, le=1e6)]


class CutListRequest(BaseModel):
    """The lengths that are sold, in mm: `stock_mm` for every section, but for those named in `by_section`. Each cut costs `kerf_mm`, and
    `trim_mm` is cut off each end of a bar before the first piece is taken."""

    stock_mm: _Stock = 6000
    by_section: dict[str, Annotated[list[_Stock], Field(max_length=20)]] = {}
    kerf_mm: float = Field(3, ge=0, le=100)
    trim_mm: float = Field(0, ge=0, le=1e4)


class CutListItem(BaseModel):
    """Pieces that are the same. `length_mm`: tip to tip, a bent piece along its middle line. `ends`: of one of them, as that of a member.
    `handed`: its mirror image is another piece."""

    item: int
    quantity: int
    section: str
    standard: str | None
    material: str | None
    length_mm: float
    ends: tuple[FabricationEndResponse, FabricationEndResponse]
    mass_each_kg: float | None
    mass_total_kg: float | None
    body_ids: list[str]
    handed: bool


class CutListPiece(BaseModel):
    item: int
    length_mm: float


class CutListBar(BaseModel):
    """`quantity` bars of `stock_mm` that are all sawn like this; `offcut_mm` is left of each."""

    section: str
    standard: str | None
    material: str | None
    stock_mm: float
    quantity: int
    pieces: list[CutListPiece]
    offcut_mm: float


class CutListTooLong(BaseModel):
    """An item that is longer than any bar of its section."""

    item: int
    quantity: int
    section: str
    standard: str | None
    material: str | None
    length_mm: float


class CutListTotals(BaseModel):
    """`mass_kg`: null if a piece has no material. `length_mm`: of all pieces. `bars`: to buy. `least_bars`: fewer cannot do."""

    mass_kg: float | None
    length_mm: float
    bars: int
    least_bars: int


class CutListNotCounted(BaseModel):
    """Copies that a Mirror or Pattern made and that were joined with something else."""

    feature_id: str
    count: int


class CutListResponse(BaseModel):
    items: list[CutListItem]
    bars: list[CutListBar]
    too_long: list[CutListTooLong]
    totals: CutListTotals
    not_counted: list[CutListNotCounted]


class FabricationFeatureResponse(FeatureResponseBase):
    """The answer of every fabrication call, and its entry in the feature list."""

    type: Literal["fabrication"] = "fabrication"
    id: str
    state: FabricationStateSchema
    unsaved_up: bool
    members: list[FabricationMemberResponse]
    joints: list[FabricationJointResponse]
    warnings: list[FabricationWarning]
    locked: bool
    produces: Produces


class FabricationFromPlanResponse(FabricationFeatureResponse):
    """`POST ai-fabrication-features`: the body ids of each line's member, by the line's id in the 3D sketch ("a-b" with the two point
    names in order), the piece from the line's start first."""

    member_bodies: dict[str, list[str]]


class FabricationJointOptionsRequest(BaseModel):
    ends: list[str]


class WrapFeatureCreate(BaseModel):
    """A sketch laid on a round face: see `app.document.models.WrapFeature`. An empty `profile_refs` is every shape of the sketch."""

    sketch_feature_id: str
    profile_refs: list[SketchEntityRefSchema] = []
    face_ref: SubShapeRefSchema
    output: WrapOutput
    height: float = Field(1.0, gt=0, allow_inf_nan=False)
    other_side: bool = False
    turn_degrees: float = Field(0.0, allow_inf_nan=False)
    mirrored: bool = False


class WrapFeatureUpdate(BaseModel):
    """Omitted fields keep their values. The sketch cannot be changed."""

    profile_refs: list[SketchEntityRefSchema] | None = None
    face_ref: SubShapeRefSchema | None = None
    output: WrapOutput | None = None
    height: float | None = Field(None, gt=0, allow_inf_nan=False)
    other_side: bool | None = None
    turn_degrees: float | None = Field(None, allow_inf_nan=False)
    mirrored: bool | None = None


class WrapFeatureResponse(FeatureResponseBase):
    type: Literal["wrap"] = "wrap"
    id: str
    sketch_feature_id: str
    profile_refs: list[SketchEntityRefSchema] = []
    face_ref: SubShapeRefSchema
    output: WrapOutput
    height: float
    other_side: bool = False
    turn_degrees: float = 0.0
    mirrored: bool = False
    locked: bool
    # Why the last rebuild left this Wrap out, as `SweepFeatureResponse.warnings`.
    warnings: list[str] = []
    produces: Produces


class UnrolledFaceResponse(BaseModel):
    """A round face laid flat in a sketch's own coordinates, mm: its edges as closed runs of points, and once round, null for a face that
    does not go all the way round."""

    outline: list[list[tuple[float, float]]]
    period: float | None = None


class SweepFeatureCreate(BaseModel):
    """Creates a SweepFeature from an existing SketchFeature's closed
    Profile - mirrors `ExtrudeFeatureCreate`/`RevolveFeatureCreate` exactly
    (same `sketch_feature_id`/`target_body_ids` Boss-vs-Cut shape, same
    422-if-Cut-is-empty check in `app.document.router._validate_target_
    body_ids`, generalized to accept a Body from any of Extrude/Revolve/
    Sweep), substituting `path_refs` for `start_distance`/`end_distance`/
    `axis_ref`/`angle`.

    `path_refs` is an *ordered* list of Sketch Line references, each
    possibly naming a different Sketch (confirmed explicitly - not
    restricted to one Sketch the way a single `axis_ref` is one Line) -
    must name at least one entry (see `app.document.router._validate_
    sweep_path_refs`); whether the named Lines actually resolve and chain
    into one connected path (open or closed) is checked by
    `app.document.sweep.resolve_sweep` instead, mirroring every other
    structured Feature error in this codebase's "payload shape in the
    router, resolution in the OCCT module" split.

    `profile_refs` mirrors `ExtrudeFeatureCreate.profile_refs` exactly."""

    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRefSchema]
    mode: SweepMode
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    # Thin sweep: `None` is solid; more than 0 otherwise. See `SweepFeature.thickness`.
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD


class SweepFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves, same omitted-vs-current-
    value convention as `ExtrudeFeatureUpdate`/`RevolveFeatureUpdate` -
    `sketch_feature_id` is never revised, only the path/mode/targets/
    profile selection of whichever Sketch this Feature already sweeps.
    `thickness`: omitted keeps it, an explicit `null` goes back to solid.
    `restore`: as `ExtrudeFeatureUpdate`'s."""

    path_refs: list[SketchOrEdgeRefSchema] | None = None
    mode: SweepMode | None = None
    target_body_ids: list[str] | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None
    thickness: float | None = None
    thickness_direction: ThicknessDirection | None = None
    restore: bool = False


class SweepFeatureResponse(FeatureResponseBase):
    type: Literal["sweep"] = "sweep"
    id: str
    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRefSchema] = []
    mode: SweepMode
    locked: bool
    target_body_ids: list[str] = []
    profile_refs: list[SketchEntityRefSchema] = []
    thickness: float | None = None
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD
    # As `ExtrudeFeatureResponse.warnings`: why the last rebuild left this Sweep out.
    warnings: list[str] = []
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # SweepFeature (Boss and Cut alike, mirroring ExtrudeFeature/
    # RevolveFeature).
    produces: Produces


class MirrorFeatureCreate(BaseModel):
    """Pattern/Mirror scoping's Phase 1/6 (`docs/pattern-mirror-scope.md`
    §2.1/§2.8/§4): creates a MirrorFeature reflecting every Body named in
    `source_body_ids`, combined with every Body each `source_feature_ids`
    entry currently resolves to (Phase 6 - a Feature-tree pick), across
    `mirror_plane`. At least one entry between `source_body_ids`/`source_
    feature_ids` is required (see `app.document.router._validate_mirror_
    source_body_ids`) - multi-body seeding was pulled forward from its
    original Phase 6 scoping into Phase 1 on guided-flow UX feedback;
    multi-*feature* seeding (`source_feature_ids`) is Phase 6. `merge`
    (Phase 5, `docs/pattern-mirror-scope.md` §2.10) defaults to `KEEP_
    SEPARATE`, matching `MirrorFeature`'s own dataclass default."""

    source_body_ids: list[str]
    mirror_plane: PlaneRefSchema
    source_feature_ids: list[str] = []
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    # Phase 8 (`docs/pattern-mirror-scope.md` §2.11/§4): a third, mutually
    # exclusive seed-picking mode - names an upstream Extrude/Revolve/Sweep
    # Cut/Boss-into-target Feature instead of `source_body_ids`/`source_
    # feature_ids` (see `app.document.router._validate_tool_feature_id`).
    tool_feature_id: str | None = None
    # Several tool Features mirrored together; the first is also reported as `tool_feature_id`. Give this or `tool_feature_id`, not both.
    tool_feature_ids: list[str] | None = None


class MirrorFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ChamferFeatureUpdate`/`FilletFeatureUpdate`. `tool_feature_id`
    (Phase 8) follows the identical convention - `None` (omitted) keeps
    whatever the Feature already has; there is no supported way to switch
    *out* of `tool_feature_id` mode via update (mirrors `PatternFeature
    Update.pattern_type`'s own immutability - switching modes is delete+
    recreate, not an edit)."""

    source_body_ids: list[str] | None = None
    mirror_plane: PlaneRefSchema | None = None
    source_feature_ids: list[str] | None = None
    merge: MergeMode | None = None
    tool_feature_id: str | None = None
    tool_feature_ids: list[str] | None = None


class MirrorFeatureResponse(FeatureResponseBase):
    type: Literal["mirror"] = "mirror"
    id: str
    source_body_ids: list[str]
    mirror_plane: PlaneRefSchema
    source_feature_ids: list[str] = []
    merge: MergeMode
    tool_feature_id: str | None = None
    tool_feature_ids: list[str] = []
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # MirrorFeature.
    produces: Produces


class MergeFeatureCreate(BaseModel):
    """Creates a `MergeFeature` fusing every Body named in `body_ids` (2+
    required - see `app.document.router._validate_merge_body_ids`) into a
    single Body. Symmetric, no target/tool distinction, no options - unlike
    `MirrorFeatureCreate.merge`, there is no mode to pick."""

    body_ids: list[str]


class MergeFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MirrorFeatureUpdate`/`SurfaceFeatureUpdate`."""

    body_ids: list[str] | None = None


class MergeFeatureResponse(FeatureResponseBase):
    type: Literal["merge"] = "merge"
    id: str
    body_ids: list[str]
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # MergeFeature.
    produces: Produces


class BooleanFeatureCreate(BaseModel):
    """Creates a `BooleanFeature` (Boolean family, Subtract/Common) folding
    every Body named by `tool_body_ids` (1+ required) into/against every
    Body named by `target_body_ids` (1+ required, disjoint from
    `tool_body_ids` - see `app.document.router._validate_boolean_body_ids`)
    via `operation` (SUBTRACT/COMMON). `consume_tool_bodies` (default
    `True`, matching `BooleanFeature`'s own dataclass default) mirrors
    `GearFeatureCreate.is_internal`'s plain-bool convention rather than a
    new enum."""

    operation: BooleanOperation
    target_body_ids: list[str]
    tool_body_ids: list[str]
    consume_tool_bodies: bool = True


class BooleanFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MergeFeatureUpdate`/`MirrorFeatureUpdate`."""

    operation: BooleanOperation | None = None
    target_body_ids: list[str] | None = None
    tool_body_ids: list[str] | None = None
    consume_tool_bodies: bool | None = None


class BooleanFeatureResponse(FeatureResponseBase):
    type: Literal["boolean"] = "boolean"
    id: str
    operation: BooleanOperation
    target_body_ids: list[str]
    tool_body_ids: list[str]
    consume_tool_bodies: bool
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # BooleanFeature.
    produces: Produces


class DeleteBodyFeatureCreate(BaseModel):
    """Direct Editing family (first entry): creates a `DeleteBodyFeature`
    removing every Body named in `body_ids` (1+ required - see `app.
    document.router._validate_delete_body_ids`). No "keep" mode - see
    `DeleteBodyFeature`'s own docstring."""

    body_ids: list[str]


class DeleteBodyFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MergeFeatureUpdate`/`BooleanFeatureUpdate`."""

    body_ids: list[str] | None = None


class DeleteBodyFeatureResponse(FeatureResponseBase):
    type: Literal["delete_body"] = "delete_body"
    id: str
    body_ids: list[str]
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always NONE for a
    # DeleteBodyFeature (it removes geometry, never contributes any).
    produces: Produces


class ScaleBodyFeatureCreate(BaseModel):
    """Direct Editing family (second entry): creates a `ScaleBodyFeature`
    uniformly scaling `body_id` by `factor` (> 0 required - see `app.
    document.router._validate_scale_body_factor`) about its own current
    bounding-box centre. No user-pickable origin, no non-uniform X/Y/Z in
    v1 - see `ScaleBodyFeature`'s own docstring."""

    body_id: str
    factor: float = 1.0


class ScaleBodyFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MergeFeatureUpdate`/`DeleteBodyFeatureUpdate`."""

    body_id: str | None = None
    factor: float | None = None


class ScaleBodyFeatureResponse(FeatureResponseBase):
    type: Literal["scale_body"] = "scale_body"
    id: str
    body_id: str
    factor: float
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # ScaleBodyFeature.
    produces: Produces


class SplitToolRefSchema(BaseModel):
    """Boolean family, fourth/last entry: the wire counterpart to `app.
    document.models.SplitToolRef` - exactly one of `plane_ref`/`surface_
    feature_id`/`sketch_line_ref` should be supplied, matching
    `SplitToolRef`'s own "one of three optional fields" convention (see its
    docstring); not enforced here, checked by `app.document.router.
    _validate_split_tool_ref`."""

    plane_ref: PlaneRefSchema | None = None
    surface_feature_id: str | None = None
    sketch_line_ref: SketchEntityRefSchema | None = None


class SplitFeatureCreate(BaseModel):
    """Boolean family, fourth/last entry: creates a `SplitFeature` dividing
    the Body named by `target_body_id` into two independent, surviving
    pieces along `tool` (a Plane, an existing Surface, or a raw Sketch
    line/curve entity - see `SplitToolRefSchema`'s own docstring). The API
    layer validates `target_body_id`
    resolves to a Body-producing Feature in this Part, and `tool` is
    structurally valid and itself resolvable, before construction (see
    `app.document.router._validate_split_tool_ref`/`app.document.split.
    resolve_split`)."""

    target_body_id: str
    tool: SplitToolRefSchema


class SplitFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MergeFeatureUpdate`/`BooleanFeatureUpdate`."""

    target_body_id: str | None = None
    tool: SplitToolRefSchema | None = None


class SplitFeatureResponse(FeatureResponseBase):
    type: Literal["split"] = "split"
    id: str
    target_body_id: str
    tool: SplitToolRefSchema
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # SplitFeature.
    produces: Produces
    # Non-blocking: "split_no_cut: ..." when the tool no longer crosses the Body (one piece is
    # empty), e.g. after an upstream edit moved the Body off it. Same convention as
    # ThickenFeatureResponse.warnings.
    warnings: list[str] = []


class MoveBodyFeatureCreate(BaseModel):
    """Direct Editing family (third entry, "Move/Copy Body"): creates a
    `MoveBodyFeature` translating `body_id` by `delta` and/or rotating it
    `rotation_angle_degrees` around `rotation_axis` (reuses
    `AxisRefSchema` - see `app.document.router._validate_axis_ref` for
    the same "exactly one of fixed_axis/edge_ref/face_ref/sketch_line_ref"
    check Circular Pattern's own `axis` already gets).
    `rotation_axis=None` (the default) means no rotation - translate-only
    is the common case. `make_copy` (default `False`) mirrors
    `BooleanFeature.consume_tool_bodies`'s plain-bool convention. Named
    `make_copy`, not `copy` - `copy` collides with `pydantic.BaseModel.
    copy()`, which `flutter analyze`-equivalent tooling for this backend
    (a runtime `UserWarning` from Pydantic itself) flags immediately; see
    `MoveBodyFeature`'s own domain-dataclass docstring for the full
    "every layer uses the same name" reasoning."""

    body_id: str
    delta: tuple[float, float, float] = (0.0, 0.0, 0.0)
    rotation_axis: AxisRefSchema | None = None
    rotation_angle_degrees: float = 0.0
    make_copy: bool = False


class MoveBodyFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ScaleBodyFeatureUpdate`."""

    body_id: str | None = None
    delta: tuple[float, float, float] | None = None
    rotation_axis: AxisRefSchema | None = Field(
        default=None, description="Omitted keeps the turn's axis; an explicit null clears it (the body is then not turned)."
    )
    rotation_angle_degrees: float | None = Field(
        default=None, description="Omitted keeps the angle; an explicit null resets it to 0 (the body is then not turned)."
    )
    make_copy: bool | None = None


class MoveBodyFeatureResponse(FeatureResponseBase):
    type: Literal["move_body"] = "move_body"
    id: str
    body_id: str
    delta: tuple[float, float, float]
    rotation_axis: AxisRefSchema | None
    rotation_angle_degrees: float
    make_copy: bool
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # MoveBodyFeature.
    produces: Produces


class DeleteFaceFeatureCreate(BaseModel):
    """Direct Editing family (fourth entry): creates a `DeleteFaceFeature`
    removing every face named in `face_refs` (1+ entries, all belonging to
    the same Body) and healing the opening(s) closed - see `app.document.
    delete_face`'s own module docstring for the OCCT technique and
    fail-closed contract."""

    face_refs: list[SubShapeRefSchema] = []


class DeleteFaceFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ScaleBodyFeatureUpdate`."""

    face_refs: list[SubShapeRefSchema] | None = None


class DeleteFaceFeatureResponse(FeatureResponseBase):
    type: Literal["delete_face"] = "delete_face"
    id: str
    face_refs: list[SubShapeRefSchema]
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # DeleteFaceFeature.
    produces: Produces


class ShellFeatureCreate(BaseModel):
    """Creates a `ShellFeature` - hollows the solid Body `body_id`, opening
    every face named in `faces_to_remove` (1+ FACE refs, all on `body_id`)
    and giving every remaining face a uniform wall `thickness` (> 0), grown
    on the side named by `thickness_direction` (the same `ThicknessDirection`
    thin-wall Extrude uses). See `app.document.router._validate_shell_faces_
    to_remove`/`_validate_shell_thickness` for the payload-shape checks."""

    body_id: str
    faces_to_remove: list[SubShapeRefSchema] = []
    thickness: float
    thickness_direction: ThicknessDirection = ThicknessDirection.OUTWARD


class ShellFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ChamferFeatureUpdate`."""

    body_id: str | None = None
    faces_to_remove: list[SubShapeRefSchema] | None = None
    thickness: float | None = None
    thickness_direction: ThicknessDirection | None = None


class ShellFeatureResponse(FeatureResponseBase):
    type: Literal["shell"] = "shell"
    id: str
    body_id: str
    faces_to_remove: list[SubShapeRefSchema]
    thickness: float
    thickness_direction: ThicknessDirection
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # ShellFeature (it modifies, rather than creates, a Body).
    produces: Produces


class MoveFaceFeatureCreate(BaseModel):
    """Direct Editing family (fifth/last entry): creates a `MoveFaceFeature`
    moving every face named in `face_refs` (1+ entries, all belonging to
    the same Body) via exactly one of `offset_distance`/`delta`/
    (`direction_ref`+`direction_distance`) - matching `MoveFaceFeature`'s
    own "exactly one of three modes" convention (see that dataclass's own
    docstring); enforced by `app.document.router._validate_move_face_
    payload`, not here. V2: `delta`/`direction_ref`+`direction_distance`
    still require exactly one entry in `face_refs` (also enforced there,
    not here) - see `MoveFaceFeature`'s own docstring for why."""

    face_refs: list[SubShapeRefSchema] = []
    offset_distance: float | None = None
    delta: tuple[float, float, float] | None = None
    direction_ref: AxisRefSchema | None = None
    direction_distance: float | None = None


class MoveFaceFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ScaleBodyFeatureUpdate` - note that switching between the three modes
    via PATCH means supplying the new mode's field(s) *and* nulling out
    every other mode's own field(s) in the same request (the router
    doesn't clear a field just because a different mode's field was
    supplied), mirroring how `SplitFeatureUpdate.tool` is always replaced
    as a whole, never partially merged."""

    face_refs: list[SubShapeRefSchema] | None = None
    offset_distance: float | None = None
    delta: tuple[float, float, float] | None = None
    direction_ref: AxisRefSchema | None = None
    direction_distance: float | None = None


class MoveFaceFeatureResponse(FeatureResponseBase):
    type: Literal["move_face"] = "move_face"
    id: str
    face_refs: list[SubShapeRefSchema]
    offset_distance: float | None
    delta: tuple[float, float, float] | None
    direction_ref: AxisRefSchema | None
    direction_distance: float | None
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # MoveFaceFeature.
    produces: Produces


class SurfaceFeatureCreate(BaseModel):
    """Creates a `SurfaceFeature` extruding an existing SketchFeature's wire
    - open or closed - into a non-solid Surface (see `app.document.models.
    SurfaceFeature`'s own docstring). The API layer validates `sketch_
    feature_id` resolves to a SketchFeature in this Part, and `direction_ref`
    (if set) is structurally valid, before construction (see `app.document.
    router._validate_surface_payload`).

    `start_distance`/`end_distance` share `ExtrudeFeatureCreate`'s own
    signed-distance convention exactly. `direction_ref` reuses
    `AxisRefSchema` verbatim - omitted (the default) extrudes
    normal to the backing Sketch's own host plane. `profile_refs` mirrors
    `ExtrudeFeatureCreate.profile_refs` exactly - see that field's own
    docstring."""

    sketch_feature_id: str
    start_distance: float
    end_distance: float
    direction_ref: AxisRefSchema | None = None
    profile_refs: list[SketchEntityRefSchema] = []


class SurfaceFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves - any subset of fields may
    be supplied; omitted fields keep their current value. `direction_ref`
    follows the same omitted-vs-current-value convention as `mirror_plane`/
    `direction_1` on `MirrorFeatureUpdate`/`PatternFeatureUpdate` - `None`
    (omitted) keeps whatever this Surface already has; there is no
    supported way to clear a real `direction_ref` back to "normal to the
    sketch plane" via update (delete+recreate, same as those two)."""

    sketch_feature_id: str | None = None
    start_distance: float | None = None
    end_distance: float | None = None
    direction_ref: AxisRefSchema | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None


class SurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["surface"] = "surface"
    id: str
    sketch_feature_id: str
    start_distance: float
    end_distance: float
    direction_ref: AxisRefSchema | None = None
    profile_refs: list[SketchEntityRefSchema] = []
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always SURFACE for a
    # SurfaceFeature.
    produces: Produces


class PlanarSurfaceFeatureCreate(BaseModel):
    """Phase 1 surfacing package: creates a `PlanarSurfaceFeature` - a flat
    face straight from an existing SketchFeature's closed Profile (see
    `app.document.models.PlanarSurfaceFeature`'s own docstring). Unlike
    `SurfaceFeatureCreate`, the backing Sketch must already have a closed
    profile at create time (`app.document.router._require_closed_sketch_
    feature`) - there is no open-chain fallback for a bare face. `profile_
    refs` mirrors `ExtrudeFeatureCreate.profile_refs` exactly."""

    sketch_feature_id: str
    profile_refs: list[SketchEntityRefSchema] = []


class PlanarSurfaceFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves, same omitted-vs-current-
    value convention as `SurfaceFeatureUpdate`."""

    sketch_feature_id: str | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None


class PlanarSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["planar_surface"] = "planar_surface"
    id: str
    sketch_feature_id: str
    profile_refs: list[SketchEntityRefSchema] = []
    locked: bool
    # B1: always SURFACE for a PlanarSurfaceFeature.
    produces: Produces


class RevolveSurfaceFeatureCreate(BaseModel):
    """Phase 1 surfacing package: creates a `RevolveSurfaceFeature` -
    mirrors `RevolveFeatureCreate` minus `mode`/`target_body_ids` (a
    standalone-only Feature, see `app.document.models.RevolveSurfaceFeature`'s
    own docstring). Unlike `RevolveFeatureCreate`, the backing Sketch is not
    required to already have a closed profile - a single open wire is also
    valid, mirroring `SurfaceFeatureCreate`'s own tolerance."""

    sketch_feature_id: str
    # As `RevolveFeatureCreate`: `axis`, any `AxisRef`.
    axis: AxisRefSchema
    angle: float
    profile_refs: list[SketchEntityRefSchema] = []

    @model_validator(mode="before")
    @classmethod
    def _no_removed_fields(cls, data):
        return _refuse_removed_fields(data, _REMOVED_REVOLVE_FIELDS)


class RevolveSurfaceFeatureUpdate(BaseModel):
    # Omitted keeps the axis.
    axis: AxisRefSchema | None = None
    angle: float | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None

    @model_validator(mode="before")
    @classmethod
    def _no_removed_fields(cls, data):
        return _refuse_removed_fields(data, _REMOVED_REVOLVE_FIELDS)


class RevolveSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["revolve_surface"] = "revolve_surface"
    id: str
    sketch_feature_id: str
    axis: AxisRefSchema
    angle: float
    profile_refs: list[SketchEntityRefSchema] = []
    locked: bool
    # B1: always SURFACE for a RevolveSurfaceFeature.
    produces: Produces


class SweptSurfaceFeatureCreate(BaseModel):
    """Phase 1 surfacing package: creates a `SweptSurfaceFeature` - mirrors
    `SweepFeatureCreate` minus `mode`/`target_body_ids`. Unlike
    `RevolveSurfaceFeatureCreate`, the backing Sketch must already have a
    closed profile at create time (see `app.document.models.
    SweptSurfaceFeature`'s own docstring for why there is no open-chain
    fallback here)."""

    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRefSchema]
    profile_refs: list[SketchEntityRefSchema] = []


class SweptSurfaceFeatureUpdate(BaseModel):
    path_refs: list[SketchOrEdgeRefSchema] | None = None
    profile_refs: list[SketchEntityRefSchema] | None = None


class SweptSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["swept_surface"] = "swept_surface"
    id: str
    sketch_feature_id: str
    path_refs: list[SketchOrEdgeRefSchema] = []
    profile_refs: list[SketchEntityRefSchema] = []
    locked: bool
    # B1: always SURFACE for a SweptSurfaceFeature.
    produces: Produces


class FillSurfaceFeatureCreate(BaseModel):
    """Creates a `FillSurfaceFeature` - a single surface filling the
    boundary curves named by `boundary_refs` (2-4 entries, each a Sketch
    entity, a Body edge, or a Curve feature - see `SketchOrEdgeRefSchema`).
    See `app.document.router._validate_fill_surface_payload` for the exact
    count check (not encoded here, same "payload shape validated by the API
    layer" split every other Feature uses)."""

    boundary_refs: list[SketchOrEdgeRefSchema] = []


class FillSurfaceFeatureUpdate(BaseModel):
    boundary_refs: list[SketchOrEdgeRefSchema] | None = None


class FillSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["fill_surface"] = "fill_surface"
    id: str
    boundary_refs: list[SketchOrEdgeRefSchema] = []
    locked: bool
    # B1: always SURFACE for a FillSurfaceFeature.
    produces: Produces


class PatternFeatureCreate(BaseModel):
    """Pattern/Mirror scoping's Phase 2/4 (`docs/pattern-mirror-scope.md`
    §2.2/§2.3/§4): creates a `PatternFeature` repeating the single Body
    named in `source_body_ids`, either Rectangular (`pattern_type=
    "rectangular"`, the default) - along `direction_1` (`count_1`
    instances, `spacing_1` apart), optionally crossed with `direction_2`
    for a 2D grid - or Circular (`pattern_type="circular"`) - `count_
    angular` instances spaced evenly across `angle_total` degrees around
    `axis`. Which of these two field groups is actually required depends
    on `pattern_type` (see `app.document.router._validate_pattern_
    payload`), not encoded here - the same "payload shape validated by the
    API layer, not the schema" split `CreatePlaneFeatureCreate` already
    uses for its own six construction methods.

    `source_body_ids`, combined with every Body each `source_feature_ids`
    entry currently resolves to (Phase 6 - a Feature-tree pick), must have
    at least one entry between them (see `app.document.router._validate_
    pattern_source_body_ids`) - widened from Phase 2/4's original exactly-
    one-`source_body_ids`-entry requirement, mirroring `MirrorFeatureCreate`'s
    own Phase 1 shape (see `PatternFeature`'s own docstring). `merge`
    (Phase 5, `docs/pattern-mirror-scope.md` §2.10) defaults to `KEEP_
    SEPARATE`, matching `PatternFeature`'s own dataclass default."""

    source_body_ids: list[str]
    source_feature_ids: list[str] = []
    pattern_type: PatternType = PatternType.RECTANGULAR
    direction_1: AxisRefSchema | None = None
    count_1: int = 1
    spacing_1: float = 0.0
    reverse_1: bool = False
    direction_2: AxisRefSchema | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False
    axis: AxisRefSchema | None = None
    count_angular: int = 1
    angle_total: float = 360.0
    reverse_angular: bool = False
    orientation_mode: PatternOrientationMode = PatternOrientationMode.ROTATE_WITH_PATTERN
    skip_indices: list[int] = []
    merge: MergeMode = MergeMode.KEEP_SEPARATE
    # Phase 8 (`docs/pattern-mirror-scope.md` §2.11/§4): mirrors
    # `MirrorFeatureCreate.tool_feature_id`'s own identical shape.
    tool_feature_id: str | None = None
    # Several tool Features patterned together; the first is also reported as `tool_feature_id`. Give this or `tool_feature_id`, not both.
    tool_feature_ids: list[str] | None = None


class PatternFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `MirrorFeatureUpdate`/`ChamferFeatureUpdate`. `direction_2` has no
    separate "omitted vs. explicitly cleared" distinction to make (unlike
    `ExtrudeFeatureUpdate.target_body_ids`' own `None`-vs-`[]` split) -
    `direction_2`/`spacing_2`/`reverse_2` are only ever read when
    `count_2 > 1` (see `PatternFeature`'s own docstring and
    `app.document.pattern.resolve_pattern_from_bodies`), so dropping
    `count_2` back to 1 alone already makes any previously-set `direction_2`
    functionally inert - a client toggling "two-direction" off never needs
    to null `direction_2` out explicitly, just stop sending `count_2 > 1`.
    `pattern_type` is never changed by an update (switching Rectangular
    <-> Circular is a delete+recreate, not an edit - mirrors
    `CreatePlaneFeatureUpdate`'s identical "construction method itself
    never changes" convention for `plane_type`).

    `skip_indices` (Phase 3) genuinely does need an omitted-vs-explicitly-
    cleared distinction, unlike `direction_2` above - `None` (omitted)
    leaves the Feature's current skip set untouched, `[]` explicitly
    un-skips every previously-skipped instance, the same `None`-vs-`[]`
    split `ExtrudeFeatureUpdate.target_body_ids` already establishes."""

    source_body_ids: list[str] | None = None
    source_feature_ids: list[str] | None = None
    direction_1: AxisRefSchema | None = None
    count_1: int | None = None
    spacing_1: float | None = None
    reverse_1: bool | None = None
    direction_2: AxisRefSchema | None = None
    count_2: int | None = None
    spacing_2: float | None = None
    reverse_2: bool | None = None
    axis: AxisRefSchema | None = None
    count_angular: int | None = None
    angle_total: float | None = None
    reverse_angular: bool | None = None
    orientation_mode: PatternOrientationMode | None = None
    skip_indices: list[int] | None = None
    merge: MergeMode | None = None
    # Phase 8: mirrors `MirrorFeatureUpdate.tool_feature_id`'s own identical
    # omitted-vs-current convention (see that field's own doc comment).
    tool_feature_id: str | None = None
    tool_feature_ids: list[str] | None = None


class PatternFeatureResponse(FeatureResponseBase):
    type: Literal["pattern"] = "pattern"
    id: str
    source_body_ids: list[str]
    source_feature_ids: list[str] = []
    pattern_type: PatternType
    direction_1: AxisRefSchema | None = None
    count_1: int
    spacing_1: float
    reverse_1: bool
    direction_2: AxisRefSchema | None = None
    count_2: int
    spacing_2: float
    reverse_2: bool
    axis: AxisRefSchema | None = None
    count_angular: int
    angle_total: float
    reverse_angular: bool
    orientation_mode: PatternOrientationMode = PatternOrientationMode.ROTATE_WITH_PATTERN
    skip_indices: list[int]
    merge: MergeMode
    tool_feature_id: str | None = None
    tool_feature_ids: list[str] = []
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # PatternFeature.
    produces: Produces


class ImportFeatureCreate(BaseModel):
    """Creates an ImportFeature (locked-in scope: import as a fixed,
    non-parametric Body) - `data_base64` is the uploaded file's own raw
    bytes, base64-encoded into the JSON body rather than a multipart
    upload, matching this API's existing all-JSON convention (no other
    endpoint here uses multipart) and mirroring how the native file format
    itself already carries binary-ish data as a plain JSON string."""

    source_format: ImportSourceFormat
    data_base64: str


class ImportFeatureResponse(FeatureResponseBase):
    type: Literal["import"] = "import"
    id: str
    source_format: ImportSourceFormat
    # The uploaded file's own byte count, for display purposes only - the
    # raw `source_data` itself is never echoed back (no client need for it,
    # and it can be large).
    source_byte_count: int
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for an
    # ImportFeature.
    produces: Produces
    # F-3: for a STEP / IGES import, whether the shape came in as a real solid
    # (False = surfaces or an open sewn shell: no volume, mass or booleans).
    # Only set on the create response (None when read back later and for the
    # mesh formats, which are triangulation-only references).
    solid: bool | None = None


class GearFeatureCreate(BaseModel):
    """`docs/gear-design/02-gear-feature.md`: creates a `GearFeature` - an
    external or internal involute spur gear built straight from
    parameters, no backing SketchFeature (`00-conventions.md`'s "gear
    teeth are not Sketch entities" decision). `plane_ref` is a full
    `PlaneRefSchema` (same shape as `MirrorFeatureCreate.mirror_plane`),
    optional here - omitting it defaults to the fixed XY plane at the
    router (`app.document.router._default_plane_ref`), per that
    conventions doc's "always visible [to the client UI], never silently
    chosen" resolution: the *client* always shows and pre-fills XY rather
    than hiding the field, but the API itself stays forgiving of a
    caller/script that omits it entirely.

    `outer_diameter` is required when `is_internal` is True (the ring's
    own rim diameter), meaningless (and rejected) otherwise - see
    `app.document.router._validate_gear_feature_payload`. Boss/Cut +
    `target_body_ids` follow `ExtrudeFeatureCreate`'s exact convention.

    `helix_angle_degrees` (Workstream 4a, default `0.0`) and `herringbone`
    (default `False`) follow `GearFeature`'s own identical fields - see
    that dataclass's docstring for the full construction. `0.0`/`False`
    (the defaults) reproduce every pre-Workstream-4a gear byte-identically.

    `points_per_flank` (default `12`) follows `GearFeature.points_per_
    flank`'s own identical field - a lower value trades tooth-flank
    smoothness for a cheaper OCCT build, most useful for a helical/
    herringbone gear on modest hardware.

    `profile_shift` is optional - omitting it (`None`, the default)
    resolves at build time to whichever value (`0.0`, or a computed
    positive shift) keeps `tooth_count` clear of undercut
    (`app.document.gear.resolve_gear_profile_shift`) - same auto-or-
    override convention as `RackFeatureCreate.backing_height`/
    `BevelPairMemberSpecSchema.profile_shift`."""

    plane_ref: PlaneRefSchema | None = None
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
    target_body_ids: list[str] = []
    helix_angle_degrees: float = 0.0
    herringbone: bool = False
    points_per_flank: int = 12
    # Through bore (mm) on the gear's axis, `0.0` = none; see `GearFeature.bore_diameter`.
    bore_diameter: float = 0.0


class GearFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `ExtrudeFeatureUpdate`/`MirrorFeatureUpdate` - including for
    `profile_shift`: omitting it (`None`) keeps the Feature's current value
    (which may itself be `None`, i.e. auto), the same "can't null a real
    value back out via Update" limitation every other Optional field here
    already has (e.g. `RackFeatureUpdate.backing_height`)."""

    plane_ref: PlaneRefSchema | None = None
    gear_type: GearType | None = None
    is_internal: bool | None = None
    module: float | None = None
    tooth_count: int | None = None
    face_width: float | None = None
    pressure_angle_degrees: float | None = None
    profile_shift: float | None = None
    backlash: float | None = None
    root_fillet_radius: float | None = None
    outer_diameter: float | None = None
    target_body_ids: list[str] | None = None
    helix_angle_degrees: float | None = None
    herringbone: bool | None = None
    points_per_flank: int | None = None
    bore_diameter: float | None = None


class GearFeatureResponse(FeatureResponseBase):
    type: Literal["gear"] = "gear"
    id: str
    plane_ref: PlaneRefSchema
    gear_type: GearType
    is_internal: bool
    module: float
    tooth_count: int
    face_width: float
    pressure_angle_degrees: float
    profile_shift: float | None = None
    backlash: float
    root_fillet_radius: float
    outer_diameter: float | None = None
    target_body_ids: list[str] = []
    helix_angle_degrees: float = 0.0
    herringbone: bool = False
    points_per_flank: int = 12
    bore_diameter: float = 0.0
    # The *resolved* profile_shift (app.document.gear.resolve_gear_profile_
    # shift) - identical to profile_shift above when it's an explicit
    # value, but the actual computed number (not None) whenever that field
    # is left auto. Cheap (pure gear_math, no OCCT) to compute alongside
    # the response - lets the Gear Design screen show "Auto (0.65)" instead
    # of just "Auto". Mirrors BevelPairFeatureResponse.effective_profile_
    # shift_1/_2's own identical convention.
    effective_profile_shift: float
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # GearFeature.
    produces: Produces
    # Non-blocking - a requested root_fillet_radius that was silently
    # honoured-in-name-only (didn't converge, or unsupported on a
    # helical/herringbone tooth), or a resolved profile_shift that still
    # leaves tooth_count undercut (gear_math.undercut_warning) - see
    # app.document.gear.resolve_gear_from_bodies. Same convention as
    # LoftFeatureResponse.warnings/GearChainFeatureResponse.warnings below.
    warnings: list[str] = []


class SpringFeatureCreate(BaseModel):
    """Creates a `SpringFeature`: a helical compression spring as one solid Body. `plane_ref` as the
    gears' (optional, the XY plane by default): its normal is the axis, its origin the base centre.
    Lengths in mm; `mean_diameter` through the wire centre; `active_coils` excludes a closed end's
    dead coil."""

    plane_ref: PlaneRefSchema | None = None
    mean_diameter: float
    wire_diameter: float
    free_length: float
    active_coils: float
    start_end: SpringEnd = SpringEnd.CLOSED_GROUND
    finish_end: SpringEnd = SpringEnd.CLOSED_GROUND
    right_handed: bool = True


class SpringFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as `RackFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    mean_diameter: float | None = None
    wire_diameter: float | None = None
    free_length: float | None = None
    active_coils: float | None = None
    start_end: SpringEnd | None = None
    finish_end: SpringEnd | None = None
    right_handed: bool | None = None


class SpringFeatureResponse(FeatureResponseBase):
    type: Literal["spring"] = "spring"
    id: str
    plane_ref: PlaneRefSchema
    mean_diameter: float
    wire_diameter: float
    free_length: float
    active_coils: float
    start_end: SpringEnd
    finish_end: SpringEnd
    right_handed: bool
    # Worked out from the numbers (`app.document.spring.spring_layout`); null if they make no spring.
    active_pitch: float | None = None
    total_coils: float | None = None
    # The shortest free length these coils allow (closed up solid).
    solid_length: float | None = None
    locked: bool
    produces: Produces


class RackFeatureCreate(BaseModel):
    """`docs/gear-design/03-rack.md`: creates a `RackFeature` - a standalone
    linear trapezoidal-tooth rack over `tooth_count` teeth, no backing
    SketchFeature (same "gear teeth are not Sketch entities" decision as
    `GearFeatureCreate`). `plane_ref` follows the identical optional/
    defaults-to-XY convention. `backing_height` is optional - omitting it
    (`None`) resolves to `2 * module` at build time
    (`app.document.gear_math.default_rack_backing_height`); a literal 0.0
    would silently produce a degenerate zero-area profile, so unlike the
    other numeric fields there is no plain-float default here. Boss/Cut +
    `target_body_ids` follow `ExtrudeFeatureCreate`'s exact convention."""

    plane_ref: PlaneRefSchema | None = None
    rack_type: RackType
    module: float
    tooth_count: int
    face_width: float
    pressure_angle_degrees: float = 20.0
    backlash: float = 0.0
    backing_height: float | None = None
    target_body_ids: list[str] = []


class RackFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `GearFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    rack_type: RackType | None = None
    module: float | None = None
    tooth_count: int | None = None
    face_width: float | None = None
    pressure_angle_degrees: float | None = None
    backlash: float | None = None
    backing_height: float | None = None
    target_body_ids: list[str] | None = None


class RackFeatureResponse(FeatureResponseBase):
    type: Literal["rack"] = "rack"
    id: str
    plane_ref: PlaneRefSchema
    rack_type: RackType
    module: float
    tooth_count: int
    face_width: float
    pressure_angle_degrees: float
    backlash: float
    backing_height: float | None = None
    target_body_ids: list[str] = []
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # RackFeature.
    produces: Produces


class BevelGearFeatureCreate(BaseModel):
    """`docs/gear-design/10-bevel-gear.md`: creates a `BevelGearFeature` -
    a standalone straight bevel gear built straight from parameters, no
    backing SketchFeature (same "gear teeth are not Sketch entities"
    decision as `GearFeatureCreate`/`RackFeatureCreate`). `plane_ref`
    follows the identical optional/defaults-to-XY convention.
    `pitch_cone_angle_degrees` is required and direct - a standalone bevel
    gear has no meshing partner to derive it from (`11-bevel-pair.md`'s
    own future pairing system does that automatically). Boss/Cut +
    `target_body_ids` follow `GearFeatureCreate`'s exact convention."""

    plane_ref: PlaneRefSchema | None = None
    bevel_type: BevelGearType
    module: float
    tooth_count: int
    face_width: float
    pitch_cone_angle_degrees: float
    pressure_angle_degrees: float = 20.0
    backlash: float = 0.0
    profile_shift: float = 0.0
    target_body_ids: list[str] = []
    # See `GearFeatureCreate.points_per_flank`'s own docstring - identical
    # accuracy/build-cost tradeoff, applied to a bevel tooth's spherical-
    # involute flank instead of a planar involute one.
    points_per_flank: int = 12
    # docs/gear-design/12-spiral-bevel-gear.md - see BevelGearFeature's own
    # docstring for the "0.0 is a literal no-op" contract.
    spiral_angle_degrees: float = 0.0
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT
    # Through bore (mm) on the cone axis, `0.0` = none; see `BevelGearFeature.bore_diameter`.
    bore_diameter: float = 0.0


class BevelGearFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `GearFeatureUpdate`/`RackFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    bevel_type: BevelGearType | None = None
    module: float | None = None
    tooth_count: int | None = None
    face_width: float | None = None
    pitch_cone_angle_degrees: float | None = None
    pressure_angle_degrees: float | None = None
    backlash: float | None = None
    profile_shift: float | None = None
    target_body_ids: list[str] | None = None
    points_per_flank: int | None = None
    spiral_angle_degrees: float | None = None
    spiral_hand: SpiralBevelHand | None = None
    bore_diameter: float | None = None


class BevelGearFeatureResponse(FeatureResponseBase):
    type: Literal["bevel_gear"] = "bevel_gear"
    id: str
    plane_ref: PlaneRefSchema
    bevel_type: BevelGearType
    module: float
    tooth_count: int
    face_width: float
    pitch_cone_angle_degrees: float
    pressure_angle_degrees: float
    backlash: float
    profile_shift: float
    target_body_ids: list[str] = []
    points_per_flank: int = 12
    spiral_angle_degrees: float = 0.0
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT
    bore_diameter: float = 0.0
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # BevelGearFeature.
    produces: Produces
    # Non-blocking - face-width-vs-cone-distance, per-flank fold-risk, and
    # assembled-solid sanity warnings (app.document.bevel.resolve_bevel_
    # gear_from_bodies's own second return value). Same convention as
    # GearFeatureResponse.warnings/LoftFeatureResponse.warnings.
    warnings: list[str] = []


class BevelPairMemberSpecSchema(BaseModel):
    """The wire counterpart to `app.document.models.BevelPairMemberSpec` -
    the legitimately-differing per-member fields only (see that
    dataclass's own docstring for why every other bevel pair dimension is
    flat on `BevelPairFeatureCreate` instead). `profile_shift` is optional -
    omitting it (`None`, the default) resolves at build time to whichever
    value (`0.0`, or a computed negative shift) keeps this member's own
    tooth clear of the other member's material (`app.document.bevel_pair.
    resolve_member_profile_shifts`) - same auto-or-override convention as
    `RackFeatureCreate.backing_height`. `spiral_hand` mirrors `BevelGear
    FeatureCreate.spiral_hand` - see `app.document.models.BevelPairMember
    Spec.spiral_hand`'s own docstring for why hand is per-member while
    `BevelPairFeatureCreate.spiral_angle_degrees` is shared."""

    tooth_count: int
    profile_shift: float | None = None
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT


class BevelPairFeatureCreate(BaseModel):
    """`docs/gear-design/11-bevel-pair.md`: creates a `BevelPairFeature` -
    two apex-aligned mating bevel gears, exactly 2 members
    (`member_1`/`member_2`), no backing SketchFeature (same "gear teeth
    are not Sketch entities" decision as `BevelGearFeatureCreate`).
    `plane_ref` follows the identical optional/defaults-to-XY convention.
    Cone angles are **not** accepted here - they're auto-derived from both
    members' own tooth counts plus `shaft_angle_degrees` (`app.document.
    bevel_pair.resolve_bevel_pair_from_bodies`), the whole point of
    automated live bevel pairing vs. `BevelGearFeatureCreate`'s own direct
    `pitch_cone_angle_degrees` field. No `target_body_ids`/Boss-Cut `mode`
    at all - a pair always mints two brand-new Bodies (see `BevelPairFeature`'s
    own docstring). `spiral_angle_degrees` (default `0.0`, a literal no-op -
    see `BevelPairFeature`'s own docstring) is pair-level shared, not
    per-member - `BevelPairMemberSpecSchema.spiral_hand` is the per-member
    field instead."""

    plane_ref: PlaneRefSchema | None = None
    module: float
    member_1: BevelPairMemberSpecSchema
    member_2: BevelPairMemberSpecSchema
    face_width: float
    pressure_angle_degrees: float = 20.0
    shaft_angle_degrees: float = 90.0
    backlash: float = 0.0
    # See `BevelGearFeatureCreate.points_per_flank`'s own docstring -
    # applies to both members' own tooth flanks.
    points_per_flank: int = 12
    spiral_angle_degrees: float = 0.0


class BevelPairFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `BevelGearFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    module: float | None = None
    member_1: BevelPairMemberSpecSchema | None = None
    member_2: BevelPairMemberSpecSchema | None = None
    face_width: float | None = None
    pressure_angle_degrees: float | None = None
    shaft_angle_degrees: float | None = None
    backlash: float | None = None
    points_per_flank: int | None = None
    spiral_angle_degrees: float | None = None


class BevelPairFeatureResponse(FeatureResponseBase):
    type: Literal["bevel_pair"] = "bevel_pair"
    id: str
    plane_ref: PlaneRefSchema
    module: float
    member_1: BevelPairMemberSpecSchema
    member_2: BevelPairMemberSpecSchema
    face_width: float
    pressure_angle_degrees: float
    shaft_angle_degrees: float
    backlash: float
    points_per_flank: int = 12
    spiral_angle_degrees: float = 0.0
    # The *resolved* profile_shift for each member (app.document.bevel_
    # pair.resolve_member_profile_shifts) - identical to member_1/member_2's
    # own profile_shift when it's an explicit value, but the actual
    # computed number (not None) whenever that field is left auto. Cheap
    # (pure math, no OCCT) to compute alongside the response - lets the
    # Gear Design screen show "Auto (-0.52)" instead of just "Auto".
    effective_profile_shift_1: float
    effective_profile_shift_2: float
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # BevelPairFeature.
    produces: Produces
    # Non-blocking - face-width-vs-cone-distance, per-flank fold-risk, and
    # assembled-solid sanity warnings, one set per member (label-prefixed -
    # see app.document.bevel_pair.resolve_bevel_pair_from_bodies's own
    # second return value). Same convention as BevelGearFeatureResponse.warnings.
    warnings: list[str] = []


class LoftSectionSchema(BaseModel):
    """`docs/gear-design/04-helical-herringbone-loft.md` (4b): the wire
    counterpart to `app.document.models.LoftSection` - see that dataclass's
    own docstring for `reference_point`'s alignment semantics and
    `alignment_point`'s own, separate translation semantics."""

    sketch_feature_id: str | None = None
    profile_refs: list[SketchEntityRefSchema] = []
    reference_point: SketchEntityRefSchema | None = None
    alignment_point: SketchEntityRefSchema | None = None
    edge_ref: SubShapeRefSchema | None = None
    seam_param: float | None = Field(default=None, ge=0.0, lt=1.0)
    reverse: bool = False


class LoftFeatureCreate(BaseModel):
    """Creates a `LoftFeature` lofting between `sections` (2+ required - see
    `app.document.router._validate_loft_sections`) via `BRepOffsetAPI_
    a Gordon surface network. Boss/Cut + `target_body_ids` follow `SweepFeatureCreate`'s
    exact convention. `thickness`, if set (see `app.document.router.
    _validate_thickness_nonzero`), switches every section from a closed Profile
    to a single open chain and thickens the resulting lofted shell by this
    signed value instead of lofting directly into a solid - see
    `LoftFeature`'s own docstring. `guide_curves`, if set (see
    `app.document.router._validate_loft_guide_curves`), is a list of guides, each
    the same ordered, cross-Sketch Line/Arc/Ellipse/Spline chain shape as
    `SweepFeatureCreate.path_refs` - see `LoftFeature.guide_curves`'s
    own docstring for what they do here."""

    sections: list[LoftSectionSchema]
    mode: LoftMode
    ruled: bool = False
    target_body_ids: list[str] = []
    thickness: float | None = None
    # Meaningful only when `thickness` is set - `False` (default) is the
    # original open-chain thin-loft source; `True` keeps every section a
    # closed Profile, lofted as a hollow, cap-less tube instead - see
    # `LoftFeature`'s own docstring.
    thin_from_closed_profile: bool = False
    guide_curves: list[list[SketchOrEdgeRefSchema]] = []


class LoftFeatureUpdate(BaseModel):
    """Partial update for live-preview re-solves, same omitted-vs-current-
    value convention as `SweepFeatureUpdate` - including for `thickness`:
    omitting it keeps the Feature's current value (which may itself be
    `None`, i.e. closed-profile mode), and an explicit `null` turns the thin
    wall off again (the same omitted-vs-null convention
    `ExtrudeFeatureUpdate.thickness` uses; `model_fields_set` tells them
    apart). `guide_curves` follows the same convention: `None` (the default) keeps
    whatever the Feature already has; passing `[]` explicitly clears it
    back to "no guide curves" (an empty list is itself a real, meaningful
    value here, unlike a bare omission)."""

    sections: list[LoftSectionSchema] | None = None
    mode: LoftMode | None = None
    ruled: bool | None = None
    target_body_ids: list[str] | None = None
    thickness: float | None = None
    thin_from_closed_profile: bool | None = None
    guide_curves: list[list[SketchOrEdgeRefSchema]] | None = None


class LoftSeamHandleSchema(BaseModel):
    """One closed loft section's start marker: its profile sampled at equal arc-length fractions
    from its default start (`points`, part frame) plus the seam in force. See
    `app.document.loft.loft_seam_handles`."""

    points: list[list[float]]
    seam_param: float
    reverse: bool
    auto: bool


class LoftFeatureResponse(FeatureResponseBase):
    type: Literal["loft"] = "loft"
    id: str
    sections: list[LoftSectionSchema]
    mode: LoftMode
    ruled: bool
    target_body_ids: list[str] = []
    thickness: float | None = None
    thin_from_closed_profile: bool = False
    guide_curves: list[list[SketchOrEdgeRefSchema]] = []
    locked: bool
    # B1: see SketchFeatureResponse.produces above - always BODY for a
    # LoftFeature.
    produces: Produces
    # `docs/gear-design/04-helical-herringbone-loft.md`'s own Result 2
    # finding: a real, best-effort geometric self-intersection check
    # (`app.document.loft._mid_section_warnings`) - non-blocking, per
    # `00-conventions.md`'s validation-banner convention (empty for the
    # common, non-self-intersecting case).
    warnings: list[str] = []


class LoftSurfaceFeatureCreate(BaseModel):
    """Phase 1 surfacing package: creates a `LoftSurfaceFeature` - mirrors
    `LoftFeatureCreate` minus `mode`/`target_body_ids`/`thickness` (see
    `app.document.models.LoftSurfaceFeature`'s own docstring for the
    closed-vs-open probing dispatch this Feature's own eager resolve
    exercises instead of a persisted `thickness` flag)."""

    sections: list[LoftSectionSchema]
    ruled: bool = False
    guide_curves: list[list[SketchOrEdgeRefSchema]] = []


class LoftSurfaceFeatureUpdate(BaseModel):
    sections: list[LoftSectionSchema] | None = None
    ruled: bool | None = None
    guide_curves: list[list[SketchOrEdgeRefSchema]] | None = None


class LoftSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["loft_surface"] = "loft_surface"
    id: str
    sections: list[LoftSectionSchema]
    ruled: bool
    guide_curves: list[list[SketchOrEdgeRefSchema]] = []
    locked: bool
    # B1: always SURFACE for a LoftSurfaceFeature.
    produces: Produces
    # Mirrors LoftFeatureResponse.warnings exactly - see that field's own
    # doc comment.
    warnings: list[str] = []


class RuledSurfaceSectionSchema(BaseModel):
    """Phase 1 surfacing package: the narrower, Ruled-Surface-only section
    shape - just `sketch_feature_id`/`profile_refs`, no `reference_point`/
    `alignment_point` (see `app.document.models.RuledSurfaceFeature`'s own
    docstring - the router constructs the real domain `LoftSection` with
    those two always `None`)."""

    sketch_feature_id: str | None = None
    profile_refs: list[SketchEntityRefSchema] = []
    edge_ref: SubShapeRefSchema | None = None


class RuledSurfaceFeatureCreate(BaseModel):
    """Phase 1 surfacing package: creates a `RuledSurfaceFeature` - exactly
    2 `sections` (see `app.document.router._validate_ruled_surface_
    sections`), no ruled toggle/reference-point/alignment-point/guide-curve
    UI at all (see `RuledSurfaceSectionSchema`'s own docstring)."""

    sections: list[RuledSurfaceSectionSchema]


class RuledSurfaceFeatureUpdate(BaseModel):
    sections: list[RuledSurfaceSectionSchema] | None = None


class RuledSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["ruled_surface"] = "ruled_surface"
    id: str
    sections: list[RuledSurfaceSectionSchema]
    locked: bool
    # B1: always SURFACE for a RuledSurfaceFeature.
    produces: Produces


class ThickenFeatureCreate(BaseModel):
    """Phase 2 surfacing package: creates a `ThickenFeature` - thickens the
    shell produced by the existing surface-producing Feature named by
    `surface_feature_id` (bare Feature id, same convention `SplitToolRef
    Schema.surface_feature_id` already establishes) by `thickness` (nonzero
    - see `app.document.router._validate_thickness_nonzero`, the Phase-0-
    renamed generic check `LoftFeatureCreate.thickness` already uses)."""

    surface_feature_id: str
    thickness: float


class ThickenFeatureUpdate(BaseModel):
    surface_feature_id: str | None = None
    thickness: float | None = None


class ThickenFeatureResponse(FeatureResponseBase):
    type: Literal["thicken"] = "thicken"
    id: str
    surface_feature_id: str
    thickness: float
    locked: bool
    # B1: always BODY for a ThickenFeature.
    produces: Produces
    # Non-blocking: "self_intersecting: ..." when the thickened solid overlaps itself
    # (app.document.thicken.self_intersection_warnings). Same convention as
    # LoftFeatureResponse.warnings.
    warnings: list[str] = []


class KnitSurfaceFeatureCreate(BaseModel):
    """Phase 2 surfacing package: creates a `KnitSurfaceFeature` - sews 2+
    existing surface-producing Features (`surface_feature_ids`, bare
    Feature ids) into one shape (see `app.document.router._validate_knit_
    surface_payload` for the length/type checks)."""

    surface_feature_ids: list[str]


class KnitSurfaceFeatureUpdate(BaseModel):
    surface_feature_ids: list[str] | None = None


class KnitSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["knit_surface"] = "knit_surface"
    id: str
    surface_feature_ids: list[str]
    locked: bool
    # B1: always SURFACE for a KnitSurfaceFeature.
    produces: Produces


class SolidFromSurfacesFeatureCreate(BaseModel):
    """Phase 2 surfacing package: creates a `SolidFromSurfacesFeature` -
    sews 2+ existing surface-producing Features (`surface_feature_ids`,
    same convention as `KnitSurfaceFeatureCreate`) into a single watertight
    solid Body (see `app.document.router._validate_solid_from_surfaces_
    payload` for the length/type checks - watertightness itself is only
    checked at resolve time, see `app.document.solid_from_surfaces`'s own
    module docstring)."""

    surface_feature_ids: list[str]


class SolidFromSurfacesFeatureUpdate(BaseModel):
    surface_feature_ids: list[str] | None = None


class SolidFromSurfacesFeatureResponse(FeatureResponseBase):
    type: Literal["solid_from_surfaces"] = "solid_from_surfaces"
    id: str
    surface_feature_ids: list[str]
    locked: bool
    # B1: always BODY for a SolidFromSurfacesFeature.
    produces: Produces


class OffsetSourceRefSchema(BaseModel):
    """Phase 2 surfacing package: the wire counterpart to `app.document.
    models.OffsetSourceRef` - exactly one of `face_ref`/`surface_feature_id`
    should be supplied, matching `PlaneRefSchema`'s own "one of N optional
    fields" convention (see its docstring); not enforced here, checked by
    `app.document.router._validate_offset_surface_source`."""

    face_ref: SubShapeRefSchema | None = None
    surface_feature_id: str | None = None


class OffsetSurfaceFeatureCreate(BaseModel):
    """Phase 2 surfacing package, last of the four: creates an
    `OffsetSurfaceFeature` - offsets `source` (a Body face or an existing
    single-shell surface Feature) by `distance` along its own outward
    normal, into a brand-new, independent Surface."""

    source: OffsetSourceRefSchema
    distance: float


class OffsetSurfaceFeatureUpdate(BaseModel):
    source: OffsetSourceRefSchema | None = None
    distance: float | None = None


class OffsetSurfaceFeatureResponse(FeatureResponseBase):
    type: Literal["offset_surface"] = "offset_surface"
    id: str
    source: OffsetSourceRefSchema
    distance: float
    locked: bool
    # B1: always SURFACE for an OffsetSurfaceFeature.
    produces: Produces


class GearGroupSchema(BaseModel):
    """`docs/gear-design/05-gear-chain-and-planetary.md`: the wire
    counterpart to `app.document.models.GearGroup` - see that dataclass's
    own docstring."""

    id: str
    module: float
    pressure_angle_degrees: float = 20.0
    display_color: str | None = None


class GearChainMemberSpecSchema(BaseModel):
    """The wire counterpart to `app.document.models.GearChainMemberSpec`."""

    member_type: GearChainMemberType
    group_id: str
    tooth_count: int
    face_width: float
    outer_diameter: float | None = None


class GearChainStageSchema(BaseModel):
    """The wire counterpart to `app.document.models.GearChainStage` - see
    that dataclass's own docstring for the single-vs-compound discriminated-
    union shape and the a/b=incoming/outgoing compound convention."""

    turn_angle_degrees: float = 0.0
    member: GearChainMemberSpecSchema | None = None
    compound_member_a: GearChainMemberSpecSchema | None = None
    compound_member_b: GearChainMemberSpecSchema | None = None
    compound_axial_offset: float = 0.0
    compound_merge: MergeMode = MergeMode.FUSE_INTO_ONE


class GearChainFeatureCreate(BaseModel):
    """`docs/gear-design/05-gear-chain-and-planetary.md`: creates a
    `GearChainFeature` - an ordered list of N>=2 meshing `stages`, no
    backing SketchFeature (same "gear teeth are not Sketch entities"
    decision as `GearFeatureCreate`). `plane_ref` follows the identical
    optional/defaults-to-XY convention. No `target_body_ids`/Boss-Cut
    `mode` at all - a chain always mints brand-new Bodies (see
    `GearChainFeature`'s own docstring)."""

    plane_ref: PlaneRefSchema | None = None
    groups: list[GearGroupSchema]
    stages: list[GearChainStageSchema]
    start_direction_degrees: float = 0.0
    print_clearance_margin: float = 0.2


class GearChainFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `GearFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    groups: list[GearGroupSchema] | None = None
    stages: list[GearChainStageSchema] | None = None
    start_direction_degrees: float | None = None
    print_clearance_margin: float | None = None


class GearChainFeatureResponse(FeatureResponseBase):
    type: Literal["gear_chain"] = "gear_chain"
    id: str
    plane_ref: PlaneRefSchema
    groups: list[GearGroupSchema]
    stages: list[GearChainStageSchema]
    start_direction_degrees: float
    print_clearance_margin: float
    locked: bool
    produces: Produces
    # Non-blocking interference/compound-join findings from `app.document.
    # gear_chain.resolve_gear_chain` - same "known only at create/update
    # time, re-resolved live for a GET" treatment `LoftFeatureResponse.
    # warnings` already gets (see `app.document.router._gear_chain_
    # feature_response`).
    warnings: list[str] = []


class PlanetaryGearFeatureCreate(BaseModel):
    """`docs/gear-design/05-gear-chain-and-planetary.md`: creates a
    `PlanetaryGearFeature` - sun/ring tooth counts are free inputs, planet
    tooth count is derived (not accepted here at all). No `GearGroup`
    concept (one shared `module`/`pressure_angle_degrees` directly on this
    schema - see that Feature's own docstring for why). `ring_outer_
    diameter` is always required (a ring is always present, unlike
    `GearFeatureCreate.outer_diameter`'s internal-only conditional
    requirement)."""

    plane_ref: PlaneRefSchema | None = None
    module: float
    sun_tooth_count: int
    ring_tooth_count: int
    planet_count: int
    face_width: float
    ring_outer_diameter: float
    pressure_angle_degrees: float = 20.0


class PlanetaryGearFeatureUpdate(BaseModel):
    """Partial update, same omitted-vs-current-value convention as
    `GearFeatureUpdate`."""

    plane_ref: PlaneRefSchema | None = None
    module: float | None = None
    sun_tooth_count: int | None = None
    ring_tooth_count: int | None = None
    planet_count: int | None = None
    face_width: float | None = None
    ring_outer_diameter: float | None = None
    pressure_angle_degrees: float | None = None


class PlanetaryGearFeatureResponse(FeatureResponseBase):
    type: Literal["planetary_gear"] = "planetary_gear"
    id: str
    plane_ref: PlaneRefSchema
    module: float
    sun_tooth_count: int
    ring_tooth_count: int
    planet_count: int
    face_width: float
    ring_outer_diameter: float
    pressure_angle_degrees: float
    locked: bool
    produces: Produces


class JobCreateResponse(BaseModel):
    """`docs/lod-strategy/02-phase2-design.md` SS4: returned immediately by
    a job-mode create endpoint, before the real build has even started -
    genuinely different shape from the matching synchronous `*Response`
    (no resolved geometry/warnings yet), the reason job-mode is a separate
    route rather than a query flag on the existing synchronous one. Shared
    by every job-mode Feature type (`BevelPairFeature`, `PlanetaryGear
    Feature` - LOD Phase 2 chunks 2/3) - this immediate-acknowledgment
    shape never varies by Feature type, so one schema serves all of them
    rather than one per-type duplicate (originally `BevelPairJobCreate
    Response`, generalized here when a second Feature type gained job
    mode)."""

    job_id: str
    status: Literal["running"] = "running"


class JobStatusResponse(BaseModel):
    """`GET /parts/{part_id}/jobs/{job_id}` - shared by every job-mode
    Feature type (originally `BevelPairJobStatusResponse`, generalized when
    `PlanetaryGearFeature` gained job mode too). `result` is only ever set
    once `status == "succeeded"`, and is then the *exact same* response
    shape the matching synchronous create endpoint returns for that job's
    own Feature type (`BevelPairFeatureResponse` or `PlanetaryGearFeature
    Response` - `app.document.router`'s own poll handler dispatches on the
    job's actual Feature type, not this schema), so client result-handling
    code for a given Feature type doesn't need a second code path just
    because the fetch was async. `error` is only ever set once `status ==
    "failed"`, carrying the same structured `{"type": ..., "detail": ...}`
    shape every other structured validation error in this codebase already
    uses."""

    job_id: str
    status: Literal["running", "succeeded", "failed", "cancelled"]
    result: BevelPairFeatureResponse | PlanetaryGearFeatureResponse | None = None
    error: dict | None = None


class JobCancelResponse(BaseModel):
    """Returned by `POST /parts/{part_id}/jobs/{job_id}/cancel` - shared by
    every job-mode Feature type (originally `BevelPairJobCancelResponse`).
    `status` may still read `"running"` immediately after this call (the
    kill request was issued, but the background build thread hasn't
    necessarily noticed and finished yet) - poll `GET .../jobs/{job_id}` to
    observe the actual transition to `"cancelled"`."""

    job_id: str
    status: Literal["running", "succeeded", "failed", "cancelled"]


class GearPreviewChainRequest(BaseModel):
    """`GearPreviewRequest.chain` - reuses `GearGroupSchema`/
    `GearChainStageSchema` verbatim (the same shape `GearChainFeatureCreate`
    itself uses) rather than a parallel duplicate schema set, since the
    preview payload needs to be structurally identical to the real Feature
    payload for everything but `plane_ref` anyway."""

    groups: list[GearGroupSchema]
    stages: list[GearChainStageSchema]
    start_direction_degrees: float = 0.0
    print_clearance_margin: float = 0.2


class GearPreviewPlanetaryRequest(BaseModel):
    """`GearPreviewRequest.planetary` - mirrors `PlanetaryGearFeatureCreate`
    minus `plane_ref`."""

    module: float
    sun_tooth_count: int
    ring_tooth_count: int
    planet_count: int
    face_width: float
    ring_outer_diameter: float
    pressure_angle_degrees: float = 20.0


class GearPreviewMember(BaseModel):
    """One resolved chain/planetary member's own outline + reference-circle
    numbers, for the preview canvas to draw directly - same "no client-side
    gear math" principle `GearPreviewResponse.outline_points` already
    establishes for the single-gear case, just repeated once per member.
    `outline_points`/`center` are already translated (and, for a rack,
    rotated - `app.document.gear_chain._rack_rotation`'s own convention)
    into the chain/assembly's own local 2D frame, so the client applies no
    further per-member transform - only the shared screen-space scale/pan
    every preview canvas already does."""

    stage_index: int
    label: str
    member_type: Literal["external", "internal", "rack"]
    group_id: str | None = None
    display_color: str | None = None
    center: tuple[float, float]
    outline_points: list[tuple[float, float]]
    pitch_radius: float | None = None
    base_radius: float | None = None
    addendum_radius: float | None = None
    dedendum_radius: float | None = None
    outer_radius: float | None = None


class GearPreviewInterferenceFinding(BaseModel):
    """The wire counterpart to `app.document.gear_chain_math.
    InterferenceFinding` - see that dataclass's own docstring."""

    stage_index_a: int
    member_label_a: str
    stage_index_b: int
    member_label_b: str
    gap: float
    kind: Literal["overlap", "clearance"]


class GearPreviewLink(BaseModel):
    """One meshing relationship's ratio/rotation-direction summary - the
    wire counterpart to `app.document.gear_chain_math.LinkRatio`, plus
    which stage(s) it connects. `kind == "mesh"` is an ordinary link
    between two adjacent stages (`from_stage_index`/`to_stage_index` differ
    by 1, `mesh_link_ratio`'s own result); `kind == "compound"` is a
    compound stage's own internal a->b transition (`from_stage_index ==
    to_stage_index`, `compound_transition_ratio`'s own display-only ratio -
    see that function's docstring for why it is not folded into
    `GearPreviewChainResult.overall_ratio`)."""

    from_stage_index: int
    to_stage_index: int
    kind: Literal["mesh", "compound"]
    ratio: float | None = None
    reverses_direction: bool
    linear_mm_per_revolution: float | None = None


class GearPreviewChainResult(BaseModel):
    members: list[GearPreviewMember]
    interference_findings: list[GearPreviewInterferenceFinding]
    links: list[GearPreviewLink]
    # `app.document.gear_chain_math.chain_overall_ratio` - null when any
    # link in the chain is a rack link (no single well-defined angular
    # ratio spans it - see that function's own docstring).
    overall_ratio: float | None = None


class GearPreviewPlanetaryResult(BaseModel):
    members: list[GearPreviewMember]
    # Sun/planet and planet/ring are the two independently meaningful mesh
    # ratios for a planetary set (no single "overall ratio" the way a chain
    # has one, since planetary output depends on which member is held
    # fixed - out of scope here, same static/positioned-only scope
    # `PlanetaryGearFeature` itself has).
    sun_to_planet_ratio: float | None = None
    planet_to_ring_ratio: float | None = None


class GearPreviewBevelGearRequest(BaseModel):
    """`GearPreviewRequest.bevel_gear` - mirrors `BevelGearFeatureCreate`
    minus `plane_ref`/`bevel_type`/`target_body_ids` (positioning and
    Boss/Cut mode don't matter for a preview - see `GearPreviewRequest`'s
    own docstring)."""

    module: float
    tooth_count: int
    face_width: float
    pitch_cone_angle_degrees: float
    pressure_angle_degrees: float = 20.0
    backlash: float = 0.0
    profile_shift: float = 0.0


class GearPreviewBevelPairMemberRequest(BaseModel):
    """The wire counterpart to `app.document.models.BevelPairMemberSpec` -
    see `BevelPairMemberSpecSchema`'s own docstring for why only these two
    fields legitimately differ per member, and for the `profile_shift`
    auto-or-override convention (mirrored here so a preview matches what
    Create would actually produce). `spiral_hand` mirrors `BevelPairMember
    SpecSchema.spiral_hand` - included here (cheap, pure math) so the
    live preview can surface `bevel_math.spiral_hand_mismatch_warning`
    before Create, even though the preview's own axial-cross-section
    envelope can't show spiral curvature itself (`12-spiral-bevel-gear.md`'s
    own "Preview stays unchanged" finding, unaffected by this)."""

    tooth_count: int
    profile_shift: float | None = None
    spiral_hand: SpiralBevelHand = SpiralBevelHand.RIGHT


class GearPreviewBevelPairRequest(BaseModel):
    """`GearPreviewRequest.bevel_pair` - mirrors `BevelPairFeatureCreate`
    minus `plane_ref`. Cone angles are not accepted here either - like the
    real Feature, they're auto-derived from both members' own tooth counts
    plus `shaft_angle_degrees` (`app.document.bevel_math.pitch_cone_half_
    angles`). `spiral_angle_degrees` is shared, mirroring `BevelPairFeature
    Create`'s own field."""

    module: float
    member_1: GearPreviewBevelPairMemberRequest
    member_2: GearPreviewBevelPairMemberRequest
    face_width: float
    pressure_angle_degrees: float = 20.0
    shaft_angle_degrees: float = 90.0
    backlash: float = 0.0
    spiral_angle_degrees: float = 0.0


class GearPreviewBevelMember(BaseModel):
    """One bevel gear's axial cross-section schematic - `10-bevel-gear.md`'s
    own point: a bevel tooth has no flat 2D cut profile at all (its flank
    is a curved surface on a cone), so unlike every other `gear_kind` this
    is *not* a tooth outline. It's the standard bevel-drafting side-view
    envelope instead: the symmetric (about the member's own axis) closed
    shape bounded by the face cone (addendum) and root cone (dedendum)
    generators, between the inner (front) and outer (back) cone distances
    - exactly what a bevel gear catalog/engineering drawing shows for an
    at-a-glance size/proportion reference. `pitch_line` (one reference
    segment, the "upper" half only - the outline itself is already
    symmetric) is the pitch cone generator between the same two cone
    distances.

    `outline_points`/`pitch_line` are in the shared preview's local 2D
    frame: the apex at the origin, this member's own axis pointing along
    `axis_angle_degrees` from local +x (`0` for a standalone bevel gear or
    a pair's `member_1`; `shaft_angle_degrees` for a pair's `member_2` -
    `11-bevel-pair.md`'s own apex-aligned, dual-axis positioning, projected
    into this 2D schematic - both members' apexes coincide at the origin,
    same as their real 3D cone apexes)."""

    label: str  # "single" | "member_1" | "member_2"
    axis_angle_degrees: float
    outline_points: list[tuple[float, float]]
    pitch_line: tuple[tuple[float, float], tuple[float, float]]
    pitch_cone_angle_degrees: float
    cone_distance: float
    inner_cone_distance: float
    pitch_radius: float
    face_width: float
    # The actual profile_shift this schematic was built with - for a
    # standalone bevel gear, identical to the request's own plain float;
    # for a bevel pair member, the *resolved* value (`app.document.bevel_
    # pair.resolve_member_profile_shifts`'s own output) whenever the
    # request left it `None` (auto) - lets the Gear Design screen show the
    # live-computed number next to "Auto" instead of just the word alone.
    effective_profile_shift: float


class BevelPairMeshPreviewResult(BaseModel):
    """`bevel_math.BevelPairMeshPreview`'s wire counterpart - a handful of
    consecutive teeth from each member, meshing as Tredgold's virtual flat
    spur gears predict, for a "picture in picture" close-up inset next to
    the existing axial-cross-section schematic (`GearPreviewBevelMember`,
    which draws each member's drafting-style envelope only, never a real
    tooth). Both `*_teeth` lists are already positioned/rotated into one
    shared local 2D frame (`center_1`/`center_2` on the x-axis, tangent at
    the origin) - a client draws them directly, no gear math of its own."""

    member_1_teeth: list[list[tuple[float, float]]]
    member_2_teeth: list[list[tuple[float, float]]]
    center_1: tuple[float, float]
    center_2: tuple[float, float]
    pitch_radius_1: float
    pitch_radius_2: float


class GearPreviewBevelPairResult(BaseModel):
    members: list[GearPreviewBevelMember]
    shaft_angle_degrees: float
    mesh_preview: BevelPairMeshPreviewResult


class GearPreviewRequest(BaseModel):
    """`docs/gear-design/08-entry-screen-and-preview.md`: the cheap
    `/gear/preview` endpoint's request - runs only `gear_math`/`gear_chain_
    math`, no OCCT, so it's cheap enough to call on every debounced
    keystroke while the entry screen's form is still being edited.
    `gear_kind` is the discriminator (`"external"`/`"internal"`/`"rack"`
    for a single `GearFeature`/`RackFeature`-shaped preview, `"chain"`/
    `"planetary"` for `GearChainFeature`/`PlanetaryGearFeature`'s own
    multi-gear preview via the nested `chain`/`planetary` payloads below,
    `"bevel_gear"`/`"bevel_pair"` for `BevelGearFeature`/`BevelPairFeature`'s
    own axial-cross-section schematic via the nested `bevel_gear`/
    `bevel_pair` payloads - a future gear type still adds one more literal
    value here plus a new branch in `app.document.router._gear_preview_
    response`, not a new endpoint, per this field's own original design).

    Deliberately excludes anything `plane_ref`/positioning-related (the
    preview is always drawn in its own local 2D frame, centred on the
    origin - positioning only matters once "Create" builds the real
    Feature) and `root_fillet_radius` (cosmetic only at the OCCT
    construction stage - `gear_math.tooth_profile_points` never uses it,
    so it has no effect on this endpoint's own output)."""

    gear_kind: Literal["external", "internal", "rack", "chain", "planetary", "bevel_gear", "bevel_pair"]
    # Required for gear_kind in ("external", "internal", "rack"); unused
    # (and ignored) for "chain"/"planetary", which carry their own nested
    # `chain`/`planetary` payload below instead - widened from a plain
    # required field so a single-gear kind's blank/irrelevant value doesn't
    # need a placeholder just to satisfy the schema.
    module: float | None = None
    tooth_count: int | None = None
    pressure_angle_degrees: float = 20.0
    # Only for "external"/"internal" (meaningless/ignored otherwise, same
    # as module/tooth_count above) - None (the default) means "auto", same
    # `GearFeatureCreate.profile_shift` convention, so a live preview
    # matches what Create would actually produce.
    profile_shift: float | None = None
    backlash: float = 0.0
    # Required when gear_kind == "internal" (the ring's own rim diameter),
    # meaningless otherwise - same rule as `GearFeatureCreate.outer_diameter`.
    outer_diameter: float | None = None
    # Rack only; None resolves to `default_rack_backing_height(module)`,
    # same convention as `RackFeatureCreate.backing_height`.
    backing_height: float | None = None
    # Required when gear_kind == "chain"/"planetary" respectively -
    # `08-entry-screen-and-preview.md`'s "Chain/planetary/bevel-pair
    # preview" extension. Each mirrors its real Feature's own Create schema
    # minus `plane_ref` (the preview always draws in its own local frame,
    # same convention the single-gear fields above already document).
    chain: GearPreviewChainRequest | None = None
    planetary: GearPreviewPlanetaryRequest | None = None
    # Required when gear_kind == "bevel_gear"/"bevel_pair" respectively -
    # same nested-payload convention as chain/planetary above.
    bevel_gear: GearPreviewBevelGearRequest | None = None
    bevel_pair: GearPreviewBevelPairRequest | None = None


class GearPreviewResponse(BaseModel):
    """`outline_points` is the full 2D tooth-outline polyline (world/local
    frame, gear or rack centred on the origin) for the live preview canvas
    to draw directly. The rest are the reference-circle overlay's own
    numbers - `pitch_radius`/`base_radius`/`addendum_radius`/
    `dedendum_radius`/`outer_radius` for `"external"`/`"internal"` (a rack
    has no such circles, so these stay null for `gear_kind == "rack"`);
    `pitch_line_y`/`addendum_line_y`/`dedendum_line_y`/`rack_length` for
    `"rack"` instead (null for the two gear kinds). `warnings` carries every
    non-blocking `gear_math` validation (currently just undercut risk) per
    `00-conventions.md`'s validation-banner convention - a `GearGeometryError`
    with no valid geometry at all raises a 422 instead of landing here at
    all, matching that same doc's stated blocking exception.

    `chain`/`planetary` are populated only for the matching `gear_kind`
    (null otherwise, mirroring `outline_points`/`pitch_radius`/etc.'s own
    kind-conditional nullability above) - `GearPreviewChainResult`/
    `GearPreviewPlanetaryResult`'s own multi-member payload, per
    `08-entry-screen-and-preview.md`'s "Chain/planetary/bevel-pair preview"
    extension. `outline_points` and the single-gear reference-circle fields
    all stay null for these two kinds - there is no one outline/circle set
    for a multi-member preview, only each member's own (see
    `GearPreviewMember`)."""

    gear_kind: Literal["external", "internal", "rack", "chain", "planetary", "bevel_gear", "bevel_pair"]
    outline_points: list[tuple[float, float]] = []
    pitch_radius: float | None = None
    base_radius: float | None = None
    addendum_radius: float | None = None
    dedendum_radius: float | None = None
    outer_radius: float | None = None
    pitch_line_y: float | None = None
    addendum_line_y: float | None = None
    dedendum_line_y: float | None = None
    rack_length: float | None = None
    # Populated only for "external"/"internal" - the *resolved*
    # profile_shift (app.document.gear.resolve_gear_profile_shift), same
    # "identical to the request's own explicit value, or the live-computed
    # auto one" convention as GearPreviewBevelMember.effective_profile_
    # shift. Null for every other gear_kind, mirroring pitch_radius/etc.'s
    # own kind-conditional nullability above.
    effective_profile_shift: float | None = None
    warnings: list[str] = []
    chain: GearPreviewChainResult | None = None
    planetary: GearPreviewPlanetaryResult | None = None
    # Populated only for "bevel_gear" (one member, label "single") -
    # `GearPreviewBevelMember`'s own axial-cross-section schematic.
    bevel_gear: GearPreviewBevelMember | None = None
    # Populated only for "bevel_pair" (two members, `11-bevel-pair.md`'s
    # own dual-axis apex-aligned positioning projected into 2D).
    bevel_pair: GearPreviewBevelPairResult | None = None


FeatureResponse = Union[
    SketchFeatureResponse,
    ExtrudeFeatureResponse,
    CreatePlaneFeatureResponse,
    FilletFeatureResponse,
    ChamferFeatureResponse,
    RevolveFeatureResponse,
    SweepFeatureResponse,
    SurfaceFeatureResponse,
    MirrorFeatureResponse,
    MergeFeatureResponse,
    BooleanFeatureResponse,
    DeleteBodyFeatureResponse,
    DeleteFaceFeatureResponse,
    ShellFeatureResponse,
    ScaleBodyFeatureResponse,
    MoveBodyFeatureResponse,
    MoveFaceFeatureResponse,
    SplitFeatureResponse,
    PatternFeatureResponse,
    ImportFeatureResponse,
    GearFeatureResponse,
    RackFeatureResponse,
    SpringFeatureResponse,
    WrapFeatureResponse,
    FabricationFeatureResponse,
    LoftFeatureResponse,
    BevelGearFeatureResponse,
    BevelPairFeatureResponse,
    GearChainFeatureResponse,
    PlanetaryGearFeatureResponse,
    PlanarSurfaceFeatureResponse,
    RevolveSurfaceFeatureResponse,
    SweptSurfaceFeatureResponse,
    LoftSurfaceFeatureResponse,
    RuledSurfaceFeatureResponse,
    ThickenFeatureResponse,
    KnitSurfaceFeatureResponse,
    SolidFromSurfacesFeatureResponse,
    OffsetSurfaceFeatureResponse,
    CurveFeatureResponse,
    FillSurfaceFeatureResponse,
    Sketch3DFeatureResponse,
]
"""Pre-existing bug fix (found while verifying LOD Phase 2 chunk 3's own new
`PlanetaryGearFeature` job-mode tests): `GearChainFeatureResponse`/`Planetary
GearFeatureResponse` both existed as real response schemas (`_feature_
response`'s own dispatch in `app.document.router` already builds them
correctly) but were never added to this Union - so `GET /parts/{part_id}/
features` (and anything else typed `list[FeatureResponse]`) 500s with a
`ResponseValidationError` for ANY Part containing a `GearChainFeature` or
`PlanetaryGearFeature`, unconditionally, regardless of job mode. Reproduced
directly against `main` (pre-dating this session's own changes entirely) -
a plain synchronous `POST .../planetary-gear-features` followed by `GET
.../features` 500s the identical way. Never caught before because no prior
test exercised `GET /features` for either of these two Feature types."""


class MeshVertexData(BaseModel):
    vertices: list[tuple[float, float, float]]
    normals: list[tuple[float, float, float]]
    triangle_indices: list[tuple[int, int, int]]
    # Stage 11: flat [x1,y1,z1, x2,y2,z2, ...] edge polyline segments, sampled
    # from the shape's real OCCT curves - see app.document.mesh._extract_edges.
    edges: list[float]
    # Stage 23: stable per-triangle/per-edge-segment/per-topology-vertex ids -
    # foundation for the 3D viewport's selection mode hit-testing (face/edge/
    # vertex pick -> entity id). Defaulted to [] for backward compatibility
    # with any client mesh fixture built before this stage. Only stable
    # within one response - see app.document.mesh.MeshData's own field docs.
    face_ids: list[int] = []
    edge_ids: list[int] = []
    topology_vertices: list[tuple[float, float, float]] = []
    topology_vertex_ids: list[int] = []
    # Fillet follow-up: face_edge_ids[face_id] is the sorted list of edge_ids
    # bounding that face - see app.document.mesh._extract_face_edge_ids.
    # Defaults to [] for the same backward-compatibility reason as the ids
    # above.
    face_edge_ids: list[list[int]] = []
    # Bug fix (on-device feedback: "create plane"/"new sketch on face" are
    # offered for a curved face, which can't actually be used with either -
    # see app.document.mesh_data.MeshData's own `face_is_planar` doc
    # comment): per-face planarity, same dense one-entry-per-face shape as
    # `face_edge_ids` above. Defaults to [] for the same backward-
    # compatibility reason as every other id list here.
    face_is_planar: list[bool] = []
    # `edge_ref_indices[edge id]` is that edge's `SubShapeRef.index`: `edge_ids` leaves out edges without length, a reference counts them. Empty
    # for a body that is only a mesh, whose edges no reference can name. An app that does not know this list still sends the edge id, as before.
    edge_ref_indices: list[int] = []
    # `edge_kinds[edge id]`: "line", "circle" (an arc too), "ellipse" or "other". Empty when `edge_ref_indices` is.
    edge_kinds: list[str] = []


class BodyMeshResponse(BaseModel):
    """A1: one entry of `GET /parts/{id}/mesh`'s response, which is now an
    array of these (one per Body) rather than a single combined mesh - see
    app.document.router.get_part_mesh. `body_id` is the same stable,
    deterministic id described in app.document.models.ExtrudeFeature's
    docstring - stable across recomputes as long as the Body itself isn't
    merged into another. `face_ids`/`edge_ids`/`topology_vertex_ids` inside
    `mesh` are only unique within this one Body's own tessellation, same
    per-request-only stability caveat as before A1 (see
    app.document.mesh.MeshData's field docs) - they do not need to be
    globally unique across the whole array.

    `source` is "placeholder" while the Part has no ExtrudeFeature yet (see
    `Part.produces_solid_geometry`), in which case the array has exactly
    one entry (the fixed dev-time stand-in box) - and "computed" once real
    Feature-derived geometry is being returned instead, one entry per
    actual Body (zero entries if every ExtrudeFeature so far has been
    skipped by the Part's own graph, e.g. a Cut with no target left after a
    genuine deletion - never merely hidden, see `hidden` below).

    On-device feedback (post-C4 hide/rollback fix): every computed Body is
    now always included here, `hidden` set instead of the entry being
    dropped - the Build Tree's own Bodies section needs to keep listing a
    hidden Body (so Show can be reached again from the tree, not only from
    whichever Feature originally produced it), which an omitted entry can't
    support. `source="placeholder"` is never `hidden` - there is nothing to
    hide yet at that point.

    `is_surface` distinguishes a `SurfaceFeature`'s own non-solid shell from
    a real solid Body within this same array - both come back tagged
    `source="computed"` (they're both real, tessellated `compute_part_
    bodies` output), so the client needs this to keep a Surface out of the
    Build Tree's Bodies section (and the viewport's own body-selection
    lists), showing it only under Surfaces instead. `False` for every solid
    Body and for `source="placeholder"`.

    `source="coarse"` (`docs/lod-strategy/01-design.md`) is a real but
    deliberately low-fidelity OCCT solid - a plain cylinder/cone standing in
    for a Gear/BevelGear/BevelPair/GearChain/PlanetaryGear Feature's own
    full construction - returned only when `GET /mesh`'s own `tier=coarse`
    query parameter is set, or by a coarse-preview endpoint for a not-yet-
    created Feature payload. Never persisted, never an input to any
    Boolean/Boss/Cut resolution - purely a rendering-layer stand-in for the
    real geometry `source="computed"` always represents."""

    body_id: str
    source: Literal["placeholder", "computed", "coarse"]
    mesh: MeshVertexData
    name: str | None = None  # of a member of a fabrication: its section, "SHS 50x50x3"
    hidden: bool = False
    is_surface: bool = False
    # `is_curve` distinguishes a `CurveFeature`'s (Helix/Intersection curve)
    # own edge-only shape from a real solid/surface within this same array,
    # mirroring `is_surface`'s identical role - the client should always
    # render it as a wireframe curve, never as a filled body/surface, and
    # keep it out of both the Bodies and Surfaces Build Tree sections.
    # `False` for every solid Body, Surface, and `source="placeholder"`.
    is_curve: bool = False


class FabricationOptionBody(BaseModel):
    member_id: str
    mesh: MeshVertexData


class FabricationJointOption(BaseModel):
    """One way to make a corner, and how it then looks. `ends`: those that a choice for it names; none if no one choice gives it. `chosen`: the
    corner is made like this now, whether somebody chose it or not."""

    ends: list[str]
    kind: str
    order: list[str] | None
    radius: float | None
    chosen: bool
    warnings: list[FabricationWarning]
    bodies: list[FabricationOptionBody]


class KeyedBodyMeshResponse(BodyMeshResponse):
    """One Body in the answer of `GET` and `POST /parts/{id}/mesh`. `mesh_key` differs whenever anything in `mesh` would (`app.document.mesh_cache`),
    and is for `mesh` only: `hidden` and the rest are always sent, and always the newest. `mesh` is null when the client said that it holds this key."""

    mesh: MeshVertexData | None
    mesh_key: str


class PartMeshRequest(BaseModel):
    """`POST /parts/{id}/mesh`: what `GET` takes, and `known`, the `mesh_key`s whose meshes the client still holds."""

    hidden_feature_ids: list[str] = []
    rollback_excluded_feature_ids: list[str] = []
    quality: float | None = Field(default=None, ge=0.0, le=1.0)
    tier: Literal["full", "coarse"] = "full"
    known: list[str] = []


class SectionPlaneRequest(BaseModel):
    """One active clipping plane in a `POST .../section-preview` request -
    see `app.document.section.SectionPlaneSpec`'s own docstring for what
    `origin`/`normal`/`flipped` mean; this schema is the plain-JSON wire
    shape that gets converted 1:1 into that dataclass in the router."""

    origin: tuple[float, float, float]
    normal: tuple[float, float, float]
    flipped: bool = False


class SectionBodyTargetRequest(BaseModel):
    """One Body to section - `occurrence_id` (`""` for the currently-open
    Part's own root content, non-empty for a placed Occurrence's own target
    Part, mirroring `MeasureEntityRefSchema`'s identical convention) plus
    the `body_id` itself. Assembly-testing bug fix ("Section in assembly
    doesn't section parts"): `SectionPreviewRequest` previously carried
    bare `body_ids: list[str]`, always resolved against the URL's own
    `part_id` - an assembly container Part with no local bodies of its own
    always had nothing to section."""

    occurrence_id: str = ""
    body_id: str


class SectionPreviewRequest(BaseModel):
    """`POST /parts/{part_id}/section-preview`'s request body - the
    sectioning tool's own transient, client-held state (which Bodies are
    targeted, and every currently-active section plane) sent fresh on
    every request; nothing here is ever persisted server-side (see
    `app.document.section`'s own module docstring)."""

    targets: list[SectionBodyTargetRequest]
    planes: list[SectionPlaneRequest]

    @model_validator(mode="before")
    @classmethod
    def _wrap_legacy_body_ids(cls, data: Any) -> Any:
        """Backward compatibility: before the assembly-testing bug fix that
        added `occurrence_id`, this request's own field was a bare
        `body_ids: list[str]`, not `targets` - still accepted here (a whole
        top-level payload validator, since the wire *key* itself changed,
        not just one field's own shape), each id defaulting to
        `occurrence_id=""` (this Part's own root content), the exact
        meaning it already had. Mirrors `MeasureRequest`'s analogous
        `_wrap_legacy_flat_refs` field validator (that one only needed a
        per-item shape change, not a renamed key, so a field validator was
        enough there)."""
        if isinstance(data, dict) and "targets" not in data and "body_ids" in data:
            data = dict(data)
            data["targets"] = [{"occurrence_id": "", "body_id": body_id} for body_id in data.pop("body_ids")]
        return data


class SectionBodyMeshResponse(BaseModel):
    """One entry of `POST .../section-preview`'s response - deliberately a
    standalone schema rather than reusing `BodyMeshResponse` (smaller blast
    radius: this stateless preview's own response contract can evolve
    without touching every other mesh-returning endpoint, and `hidden`/
    `is_surface` have no meaning for a non-persisted cutaway preview, so
    they're dropped rather than inherited as always-constant/unused
    fields). `cut_face_ids` are the subset of `mesh.face_ids` that are
    newly-created cut-cap faces (see `app.document.section`'s own
    "Cut-face tagging" docstring) - the client renders triangles whose
    `face_ids` entry is in this list with a distinct cut-face material.

    `occurrence_id` (assembly-testing bug fix) says which placed Occurrence
    this trimmed Body came from (`""` for the currently-open Part's own
    root content) - needed because the *same* `body_id` can legitimately
    appear more than once in one response (two Occurrences placing the
    same Part definition, each independently trimmed after being placed at
    its own world position - see `app.document.section.SectionBody`'s own
    docstring)."""

    occurrence_id: str = ""
    body_id: str
    source: Literal["section"] = "section"
    mesh: MeshVertexData
    cut_face_ids: list[int]


class NativeImportResponse(BaseModel):
    """What `POST /document/import/native` hands back once the full-replace
    import succeeds - just enough for the client to confirm the new state
    (which Parts now exist) without re-fetching, mirroring
    `CascadeDeleteResponse`'s own "confirm what just happened" purpose."""

    document_id: str
    part_ids: list[str]


class ConvertMeshRequest(BaseModel):
    """`POST /convert/mesh` (F-5): a STEP / IGES file to a `.glb`, stateless (no document, no Part is created): the mesh viewer opens B-rep files through this.
    `linear_deflection` (mm, optional) coarsens or refines the tessellation."""

    source_format: ImportSourceFormat
    data_base64: str
    linear_deflection: float | None = None


class ImportProbeRequest(BaseModel):
    """`POST /import/probe` (F-6): the structure of a STEP / IGES file, no geometry sent anywhere - so the client can say "37 parts in 6 sub-assemblies"."""

    source_format: ImportSourceFormat
    data_base64: str


class ImportProbeResponse(BaseModel):
    products: int  # distinct parts with a shape (IGES: solids)
    assemblies: int
    instances: int  # placements, counting every one
    has_structure: bool  # STEP with sub-assemblies; always False for IGES
    mirrored_instances: int  # placements that are mirrored or scaled (baked into their own Part, or skipped for a sub-assembly)
    name: str


class ImportAssemblyRequest(BaseModel):
    """`POST /parts/{root_part_id}/import-assembly` and `POST /import/assembly` (F-6): import a STEP file as an assembly (a Part per product, an Occurrence per
    placement) or an IGES file as one Part per solid (`mode` "solids"). `name` names the imported top assembly (the client sends the file's name)."""

    source_format: ImportSourceFormat
    data_base64: str
    name: str | None = None
    occurrence_id: str | None = None


class ImportAssemblyReportSkip(BaseModel):
    name: str
    reason: str


class ImportAssemblyReport(BaseModel):
    imported: int
    total: int
    skipped: list[ImportAssemblyReportSkip]
    baked: int  # mirrored / scaled placements baked into a Part of their own


class ImportAssemblyResponse(BaseModel):
    """What an assembly import hands back: the new Parts, a suggested file for each (relative to the folder the client writes them to: `folder`; unique and
    sanitised, so the client's Save All can name them) and the per-part report ("35 of 37 parts imported; 2 skipped")."""

    document_id: str
    part_ids: list[str]
    new_part_ids: list[str]
    root_part_id: str  # the imported top assembly's Part
    occurrence_id: str | None  # the Occurrence placing it (insert), None for "open as new"
    folder: str
    suggested_files: dict[str, str]  # Part id -> "<folder>/<File>.didsa"
    part_names: dict[str, str]
    report: ImportAssemblyReport


class AddComponentRequest(BaseModel):
    """`POST /document/parts/{root_part_id}/add-component`'s body:
    `component` is another native file's own already-exported payload (the
    same shape `GET /document/export/native` returns) - the caller is
    responsible for getting that payload itself (reading a local file,
    fetching it from wherever it lives); this backend has no filesystem
    access of its own (`docs/assembly-scope.md` decision #6) and never
    resolves anything by path itself. Mirrors the Flutter client's own
    `mergeComponentIntoDocument` (`client/lib/assembly/add_component.dart`),
    ported so a non-Flutter client (the VR client, which can't run that Dart
    code) can add a component to its live session's assembly without a
    full-replace `/import/native`.

    `occurrence_id` is optional - a caller with no uuid generation of its
    own convenient (the VR client) can leave it out and the endpoint mints
    one. `external_ref`/`name_override` match `Occurrence`'s own fields of
    the same name."""

    component: dict
    occurrence_id: str | None = None
    external_ref: str | None = None
    name_override: str | None = None


class AddComponentResponse(BaseModel):
    """What `POST /document/parts/{root_part_id}/add-component` hands back:
    `NativeImportResponse`'s own "confirm what just happened" shape, plus the
    new Occurrence's real id (whichever the caller supplied, or the one this
    endpoint minted) - needed right away to address the newly-placed
    component, e.g. for a first Mate."""

    document_id: str
    part_ids: list[str]
    occurrence_id: str


class CascadeDeleteResponse(BaseModel):
    """What got deleted by a cascade-delete: the target Feature and every
    Feature that actually transitively depends on it per the real
    dependency graph (B2) - not "every Feature after it in the list", a
    stale pre-B2 description this docstring itself used to carry (on-device
    feedback: the client's own confirmation dialog had the identical stale
    assumption baked in, see `CascadeDeletePreviewResponse` below for the
    fix) - plus the Sketch each deleted SketchFeature owned, in deletion
    order, so a client can confirm the backend's view matches what it just
    asked for (or refresh from it directly)."""

    deleted_feature_ids: list[str]
    deleted_sketch_ids: list[str]


class CascadeDeletePreviewResponse(BaseModel):
    """On-device feedback: a client confirming a cascade delete needs to
    show the user exactly which Features will go *before* they commit -
    the delete endpoint itself is the only place that ran `transitive_
    dependents` previously, so the client's own confirmation dialog had
    fallen back to the stale pre-B2 "every Feature after this one in the
    list" assumption instead. This is a read-only preview of the exact
    same `transitive_dependents(build_feature_graph(part), feature_id)`
    computation `delete_feature_cascade` itself performs, in `part.
    features`' own natural order, mutating nothing."""

    feature_ids: list[str]


class RigidTransformResponse(BaseModel):
    """The wire form of `app.document.models.RigidTransform` - see that
    dataclass's own docstring for why axis-angle, not a quaternion, is this
    codebase's rotation convention. Used by `AssemblyOccurrenceInstance`
    below; not tied to any one Feature the way `BodyMeshResponse` etc. are,
    since a rigid placement isn't itself a Feature (`Occurrence.transform`
    is a value, not something with its own `id`/history)."""

    translation: tuple[float, float, float]
    rotation_axis: tuple[float, float, float]
    rotation_angle_degrees: float


class AssemblyBodyGeometry(BaseModel):
    """`GET /parts/{part_id}/assembly-mesh`'s per-Part-definition geometry -
    one entry per *unique* Part actually reachable from the requested root
    (itself plus every Part any Occurrence resolves to, recursively),
    computed exactly once regardless of how many Occurrences place it
    (`app.document.body_cache`'s own per-Part-id caching already gives this
    for free - see that module's docstring). `bodies` is local-space,
    identical in shape to `GET /parts/{id}/mesh`'s own response (in fact
    the same `compute_part_bodies` call for this same `part_id`) - never
    pre-transformed; every `AssemblyOccurrenceInstance` below that
    references this `part_id` applies its own `world_transform` on top of
    this same shared geometry, the instancing this endpoint exists to
    provide (N occurrences of one definition ship one geometry payload, not
    N)."""

    part_id: str
    bodies: list[BodyMeshResponse]


class AssemblyOccurrenceInstance(BaseModel):
    """One placed instance in `GET /parts/{part_id}/assembly-mesh`'s
    response - either the requested root Part's own local bodies
    (`occurrence_path=[]`, `world_transform` the identity - a Part's own
    geometry is exactly as much part of its assembly view as anything it
    references, since `occurrences`/`mates` coexist with `features` on one
    Part, see `docs/assembly-scope.md` decision #2), or one Occurrence
    somewhere in the resolved tree.

    `occurrence_path` is the chain of `Occurrence.id`s from the root down
    to this instance (e.g. `["occ-subassembly-1", "occ-bolt-3"]` for a bolt
    placed inside a sub-assembly placed inside the root) - stable enough to
    key client-side per-instance UI state (hide/isolate/selection) across a
    single session, even though the same `part_id` might repeat elsewhere
    in the tree with a different path and a different `world_transform`.
    `part_id` names which `AssemblyBodyGeometry` entry's `bodies` this
    instance places. `world_transform` is already fully composed down from
    the root (`app.document.assembly.compose_chain`) - the client applies
    it directly, with no further composition of its own required."""

    occurrence_path: list[str]
    part_id: str
    world_transform: RigidTransformResponse
    hidden: bool = False
    # Bug report (assembly testing): the placed instance's own `"#RRGGBB"`
    # colour override, echoed straight from `Occurrence.color` - see that
    # field's own doc comment. `None` means "no override" (render with the
    # viewport's own default body colour), same as every pre-existing
    # instance before this field existed.
    color: str | None = None
    # The Appearance tool (`docs/appearance-tool-scope.md` V3): the instance's resolved appearance as seen from the
    # requested root (`app.document.appearance`, the rule the glb's materials use; only the fields something sets, `{}` =
    # nothing), and the faces whose appearance differs from it (`[{body_id, face_index, appearance}]`, face indices as in
    # the mesh's `face_ids`; empty when every face looks alike). `color` stays for older clients.
    appearance: dict = {}
    face_appearances: list[dict] = []


class AssemblyMeshResponse(BaseModel):
    """`GET /parts/{part_id}/assembly-mesh`'s full response: every unique
    Part's own local-space geometry (`geometry`) plus every placed instance
    referencing it (`instances`), including the requested root Part's own
    content as one instance with `occurrence_path=[]`. An Occurrence whose
    `part_id` hasn't been resolved yet (the client's multi-file compose
    step, `docs/assembly-scope.md` Phase 2, hasn't loaded that file into
    this session) is silently skipped rather than erroring the whole
    response - there is no geometry to show for it yet, but every sibling
    that *is* resolved still renders."""

    geometry: list[AssemblyBodyGeometry]
    instances: list[AssemblyOccurrenceInstance]


class OccurrenceResponse(BaseModel):
    """`GET /parts/{part_id}/occurrences`'s per-entry shape - the live,
    editable counterpart to `AssemblyOccurrenceInstance` above (which is
    geometry-fetch-only, read-only, and world-transform-already-composed).
    This is `app.document.models.Occurrence` itself: the Assembly tree's
    own "components" list reads straight from this, one row per entry.
    `resolved_part_id` mirrors `Occurrence.part_id` (see that field's own
    docstring for why it's session-local, `None` until something resolves
    it) - named `resolved_part_id` here, not `part_id`, so a client can't
    mistake it for a stable, always-present identity the way `id` is.
    `ref_part_id` is the placed file's root Part id (`Occurrence.placed_part_id`,
    `docs/moved-files-scope.md`): known even while unresolved, so a client can
    look a moved file up by it."""

    id: str
    external_ref: str | None = None
    resolved_part_id: str | None = None
    ref_part_id: str | None = None
    name_override: str | None = None
    transform: RigidTransformResponse
    suppressed: bool = False
    hidden: bool = False
    fixed: bool = False
    # Bug report (assembly testing): mirrors `Occurrence.color`'s own doc
    # comment - the Assembly tree's own colour-disc row reads this directly.
    color: str | None = None


class OccurrenceTransformUpdate(BaseModel):
    """`PATCH /parts/{part_id}/occurrences/{occurrence_id}`'s request body.
    Assembly support Phase 5 (`docs/assembly-scope.md`) originally added this
    for the Move/Rotate gizmo's own persistence call - `transform` reuses
    `RigidTransformResponse`'s own shape verbatim (identical either direction
    - a `RigidTransform` is a plain value, not something with its own
    partial-update semantics the way a Feature's `*Update` schemas need)
    rather than defining a parallel input type, and is a whole-value replace
    when given, not a partial delta - the gizmo always computes and sends its
    own full resulting transform (translation composed with rotation already
    applied), the same "client computes, server stores" split
    `Occurrence.transform` already has no other mutation path for.

    Phase 8 (`docs/assembly-scope.md` §2k) widened this to also accept
    `hidden` and made `transform` optional - the AI plan pipeline's
    `hide_component`/`isolate_component` steps need to persist `hidden`
    without also having to resupply a transform they never computed (closing
    the real gap §5's appendix item 1 documented: no mutation endpoint
    existed for `hidden` at all before this). Both fields are omitted-means-
    unchanged, the same optional-vs-omitted convention every other partial-
    update schema in this file already uses - a caller wanting only
    `transform` (the gizmo) or only `hidden` (an AI plan step) sends just
    that one field.

    Assembly testing bug fix: widened again to also accept `fixed`, the
    Component context menu's own Fix/Float toggle - same omitted-means-
    unchanged convention. Sending `transform` together with `fixed=true` (or
    against an Occurrence already `fixed`, when `fixed` itself is omitted)
    is rejected with a 422 by `update_occurrence_transform` itself, not
    validated here - see that endpoint's own docstring.

    Bug report (assembly testing): widened again to also accept `color`,
    the Assembly tree's own colour-disc row - same omitted-means-unchanged
    convention as `hidden`/`fixed`, with one wrinkle a plain `str | None`
    can't express on its own: omitting `color` entirely must leave the
    Occurrence's current override untouched, but the colour picker also
    needs a way to explicitly *clear* an override back to "no override" -
    both would otherwise serialize identically (`null`)/deserialize to the
    same `None`. `update_occurrence_transform` resolves this the same way
    `ComponentPatternUpdate.skip_indices` resolves its own analogous
    omitted-vs-explicitly-cleared ambiguity, just with the sentinel this
    field's own type actually affords: `None` (omitted) leaves the current
    override untouched; `""` (empty string) explicitly clears it back to
    `None`; anything else is stored verbatim, the same "opaque, client-owned
    string, never parsed or validated by this backend" convention
    `GearGroup.display_color` already establishes for a display colour.

    Save/project overhaul Phase 2 (`docs/save-project-overhaul-scope.md`
    §3.2): widened again to also accept `name_override`, the assembly
    tree's own Rename action - same `None`-omitted/`""`-clears/anything-
    else-stored-verbatim tri-state as `color` just above, for the same
    reason: renaming back to "whatever this Part/file is called" needs to
    be expressible as distinct from "don't touch the current override"."""

    transform: RigidTransformResponse | None = None
    hidden: bool | None = None
    fixed: bool | None = None
    color: str | None = None
    name_override: str | None = None


class OccurrenceCreate(BaseModel):
    """`POST /parts/{part_id}/occurrences`'s request body - restores a
    fully-known `Occurrence` onto `part_id`. Unlike `MateCreate`/
    `ComponentPatternCreate` (both server-generate their own `id` via
    `uuid.uuid4()` - nothing else in this app ever references a Mate/
    ComponentPattern by id), `id` here is **client-supplied and required**:
    this endpoint's own first and only caller is Assembly-lens "Undo" after
    an Occurrence delete (`docs/assembly-scope.md`) - the Mates/
    ComponentPatterns being restored alongside it were captured (client-
    side, before the delete) referencing this exact `occurrence_id`, so the
    restored Occurrence must keep the same id for those to correctly
    re-point at it once they're independently re-created via the ordinary
    `POST .../mates`/`POST .../component-patterns` endpoints (which mint
    their own fresh ids - harmless, since nothing references a Mate/Pattern
    by id). `create_occurrence` (`router.py`) 409s if `id` already names an
    Occurrence on this Part - restoring is expected to target a fresh id
    (whatever was just deleted), never to silently overwrite an existing
    one. Every other field mirrors `OccurrenceResponse`'s own shape
    verbatim (this is genuinely a full round-trip restore, not a narrower
    "insert a new component" shape - compare `add_component.dart`'s own
    `mergeComponentIntoDocument`, which goes through a full `import_native`
    instead and is untouched by this endpoint).

    Bug fix (assembly testing: "delete a part, then undo the deletion - the
    file could not be found, even though it hadn't moved and was available"):
    `resolved_part_id` closes the gap that caused this - the pre-delete
    `Occurrence.part_id` cross-reference used to be dropped entirely on
    restore (never part of this schema, so the client had nothing to send it
    with even though it still had the value from right before the delete),
    leaving the restored Occurrence's own `part_id` stuck at `None` until an
    unrelated full project reopen re-resolved it - `AssemblyTreePanel` reads
    that as "Missing file" (`resolvedPartId == null`), even though the
    referenced file was never actually moved or missing. `create_occurrence`
    only ever trusts this when it names a `Part` already present in
    `document.parts` (the same validation rule `import_native`'s own
    cross-reference resolution already applies for this exact field -
    `Occurrence.part_id`'s own docstring), so a stale or fabricated id here
    can't resurrect a reference to a Part that doesn't (or no longer) exist."""

    id: str
    external_ref: str | None = None
    name_override: str | None = None
    transform: RigidTransformResponse | None = None
    suppressed: bool = False
    hidden: bool = False
    fixed: bool = False
    color: str | None = None
    resolved_part_id: str | None = None
    # Finding moved files (`docs/moved-files-scope.md`): the deleted Occurrence's `ref_part_id`, restored as it was
    # (stored whether or not `resolved_part_id` resolves).
    ref_part_id: str | None = None
    # User folders (assembly tree spec section 15, D1): the restored occurrence goes back into this folder of `part_id` (the undo of a
    # delete, which took it out). A folder the Part no longer has, or "", is ignored: the occurrence is restored in no folder.
    folder_id: str | None = None
    # D1-9 (tree overhaul 14.8): the restored occurrence goes back just before this occurrence of `part_id` (the undo of a delete
    # sends the occurrence that followed it), so a level's order, and a folder's place in it, come back. Absent, or an id the Part no
    # longer has: at the end, as before.
    before: str | None = None


class MidplaneRefSchema(BaseModel):
    """`MidplaneRef` on the wire: two parallel plane-like refs; `b_occurrence_id` null = same occurrence as the owning ref."""

    a: PlaneRefSchema
    b: PlaneRefSchema
    b_occurrence_id: str | None = None


class MateEntityRefResponse(BaseModel):
    """One side of a `MateResponse` - see `app.document.models.
    MateEntityRef`'s own docstring. Exactly one of `subshape_ref`/
    `plane_ref`/`point_ref`/`midplane`/`axis_ref` is ever set."""

    occurrence_id: str
    subshape_ref: SubShapeRefSchema | None = None
    plane_ref: PlaneRefSchema | None = None
    point_ref: PointRefSchema | None = None
    midplane: MidplaneRefSchema | None = None
    # An axis (`docs/origin-scope.md` section 4.2): an Origin axis, an edge, a cylinder or a Sketch Line.
    axis_ref: AxisRefSchema | None = None


class BranchChangeRequest(BaseModel):
    """A branch change the user was shown and confirmed (`MateSolvePreviewResponse.branch_changes`): move the `field`
    (`alignment` / `secondary_flip`) of the earlier mate `mate_id` to `to`. Only mates whose branch the program chose
    (`branch_source == "auto"`) are accepted."""

    mate_id: str
    field: Literal["alignment", "secondary_flip"]
    to: str | bool


class BranchChangeResponse(BaseModel):
    """One earlier mate a new mate needs on its other branch: `from` -> `to` of `field`, in the convention the mate is stored in."""

    model_config = ConfigDict(populate_by_name=True)

    mate_id: str
    field: Literal["alignment", "secondary_flip"]
    from_value: str | bool = Field(alias="from")
    to: str | bool


class MateResponse(BaseModel):
    """`GET /parts/{part_id}/mates`'s per-entry shape - `app.document.
    models.Mate` itself, the Assembly tree's own Mates list."""

    id: str
    type: Literal["coincident", "concentric", "parallel", "distance", "angle", "gear", "rack_pinion", "screw", "limit_distance", "limit_angle"]
    references: list[MateEntityRefResponse]
    value: float | None = None
    flipped: bool = False
    suppressed: bool = False
    # Test report item 4: `Mate.allow_rotation`'s own wire form - see that
    # field's own docstring. Defaults `True` (free spin) so a pre-existing
    # Mate round-trips through this response unchanged.
    allow_rotation: bool = True
    # The branch the mate stands for (`Mate.alignment` / `Mate.secondary_flip`; `None` = Closest, not resolved yet). `flipped`
    # above is their deprecated single-flag form, kept in step. `branch_source` says who chose it: "auto" (Closest, or a default)
    # or "user" (set explicitly); only "auto" branches may be offered for an automatic change.
    alignment: Literal["aligned", "anti_aligned"] | None = None
    secondary_flip: bool | None = None
    branch_source: Literal["auto", "user"] = "auto"
    # Limit mates only (mm, or degrees for `limit_angle`): the measured value stays within [limit_min, limit_max]; either may be null.
    limit_min: float | None = None
    limit_max: float | None = None
    # Limit mates only: the measured value at the stored poses (mm / degrees), so a range can be typed against where the parts are now.
    limit_value: float | None = None
    # COMPUTED at every listing, never stored (`app.document.mate_status`): `broken` when the mate's residual at the stored poses is
    # above tolerance (a pattern edit it could not follow, a part file edited under it, an over-constrained import), a limit mate's
    # value is outside its range, or a reference no longer resolves. Suppressed mates and couplers are `ok`.
    # B1 (`app.document.mate_tolerance`): `near` is a mate that misses by a hair (within 0.01 mm at the far end of its parts and 1e-4 rad)
    # because the mates over-define the parts and disagree slightly (typically rounded AI coordinates): nothing is stored or changed
    # for it, it is only flagged. `status_residual_mm` / `status_residual_deg` give the miss of a `near` mate (null otherwise).
    status: Literal["ok", "near", "broken"] = "ok"
    status_residual_mm: float | None = None
    status_residual_deg: float | None = None
    # M1 (`app.document.rigid_sets`), COMPUTED by the listing only (null in every other answer): the rigid set this mate lies inside
    # (both of its sides on members of one set that moves; the id is the set's first occurrence in the Part's order), null otherwise.
    rigid_set: str | None = None
    # N1b (`app.document.subshape_identity.refresh_mate_references`, docs/mates-storage-sessions-plan-2026-11-12.md "N1 plan"): reference identity, the Feature
    # response's own names. Paths run `references[0].subshape_ref`, `references[0].plane_ref.face_ref`, `references[1].point_ref.vertex_ref`,
    # `references[1].midplane.b.face_ref`, ... `lost_references`: the face is gone or cannot be told from its twins (the mate is `broken`). `moved_references`:
    # bound on weak evidence, or (an old file's) unsigned and not confirmed by the stored placement; the listed `index` is the face it would take. `followed_references`:
    # re-found at a new index (already persisted; informational). `reference_reasons`: path to reason (`no_match`, `ambiguous`, `body_missing`,
    # `unique_fingerprint_far`, `nearest_of_identical_vertices`, `unconfirmed`, `exact_place_among_twins`, ...).
    lost_references: list[str] = []
    moved_references: list[str] = []
    followed_references: list[str] = []
    reference_reasons: dict[str, str] = {}
    # True while some reference is in `moved_references`: the mate is HELD out of every solve (a drag, mate-motion, the solve button) until the user confirms it
    # (`MateUpdate.confirm_references`). `status` keeps its three values (a held mate reads whatever its bound faces give). A LOST mate is `broken`, left
    # out of solves too, but not `held`: there is nothing to confirm; re-pick the face.
    held: bool = False


class MateCreate(BaseModel):
    """Phase 6 (`docs/assembly-scope.md` §3): `POST /parts/{part_id}/mates`'s
    request body. `references` reuses `MateEntityRefResponse` verbatim
    rather than a parallel `MateEntityRefCreate` - the wire shape (an
    `occurrence_id` plus exactly one of `subshape_ref`/`plane_ref`/
    `point_ref`) is identical in both directions, the same "one schema,
    both directions" precedent `SubShapeRefSchema` itself already
    establishes elsewhere in this file. Exactly 2 entries, each with
    exactly one ref field set, and `value` required for `distance`/`angle` -
    all checked by `app.document.router._validate_mate_create`, not here
    (payload shape here, referential/geometric validity in the router/
    resolver, this codebase's standing split)."""

    # M4 (`docs/mates-storage-sessions-plan-2026-11-12.md`): two more values, never sent by an older client. `auto` is for
    # `preview-mate-solve` only (a create refuses it with 422): the backend picks the type from the two picks
    # (`app.document.mate_suggest`) and answers with `suggested_type` and the solve of that suggestion. `peg_in_hole` (two circular
    # edges, each on a flat face) is Concentric on the edges plus Coincident on the flat faces they lie on, previewed and created as
    # one action (a create stores the two mates together, atomically with `solve=`).
    type: Literal["coincident", "concentric", "parallel", "distance", "angle", "gear", "rack_pinion", "screw", "limit_distance", "limit_angle", "auto", "peg_in_hole"]
    references: list[MateEntityRefResponse]
    value: float | None = None
    flipped: bool = False
    # Test report item 4: only meaningful for `type == "concentric"` -
    # ignored (but still stored) for every other type, mirroring `value`'s
    # own "meaningful for a subset of types" convention. Defaults `True`
    # (free spin), `Mate.allow_rotation`'s own default.
    allow_rotation: bool = True
    # The branch (`Mate.alignment` / `Mate.secondary_flip`). Left out, the deprecated `flipped` is read into them
    # (COINCIDENT plane-plane: True = aligned; ANGLE: the supplement) and every other branch is Closest; sent (even as null =
    # Closest) they win over `flipped`. A new DISTANCE that leaves `secondary_flip` out goes outside a facing face (`_phase4_default`);
    # sent as null it keeps the side the parts are on now. A DISTANCE `value` is never negative: the side is `secondary_flip`.
    alignment: Literal["aligned", "anti_aligned"] | None = None
    secondary_flip: bool | None = None
    # Earlier mates to move to their other branch - exactly the `branch_changes` of the preview the user confirmed. Only read
    # by `POST /mates?solve=` (never by the preview, which proposes them).
    branch_changes: list[BranchChangeRequest] = []
    limit_min: float | None = None  # limit mates only, see `MateResponse`
    limit_max: float | None = None
    # M4: where on each picked entity the pick landed, in `references` order, each LOCAL to its own occurrence (mm; null for a side
    # with no pick point), and (flat app only) the view direction at the pick, world space. Accepted and checked, but NOT USED by any
    # solve: no pick-point tie-break met the M4 benchmark's standard (the plan's "M4 results"), so the answer is the same with or
    # without them. Sent so a later rule needs only a backend change.
    pick_points: list[list[float] | None] | None = None
    view_direction: list[float] | None = None
    # M4.1: preview only. A DISTANCE sent with this and NO `value` is previewed at the distance its two picks are apart now (measured at
    # the stored poses, `app.document.mate_measure`), on the side the part is on now; the answer carries it as `measured_value`. Without
    # it a distance with no value is `converged: false`, as before.
    measure_value: bool = False

    @field_validator("pick_points")
    @classmethod
    def _two_local_points(cls, value):
        if value is None:
            return value
        if len(value) != 2 or any(p is not None and (len(p) != 3 or not all(math.isfinite(x) for x in p)) for p in value):
            raise ValueError("pick_points: one entry per reference, each null or three finite numbers (mm, local to its occurrence)")
        return value

    @field_validator("view_direction")
    @classmethod
    def _a_direction(cls, value):
        if value is None:
            return value
        if len(value) != 3 or not all(math.isfinite(x) for x in value) or math.sqrt(sum(x * x for x in value)) < 1e-12:
            raise ValueError("view_direction: three finite numbers, not all zero")
        return value


class MateUpdate(BaseModel):
    """`PATCH /parts/{part_id}/mates/{mate_id}`'s request body - `value`/
    `flipped`/`suppressed`/`allow_rotation` only (never `type`/`references`;
    changing what a Mate actually references is a new Mate, not an edit of
    this one, the same "narrow mutation surface" `OccurrenceTransformUpdate`
    itself already accepts for `Occurrence`). Omitted (`None`) means "leave
    this field as it currently is" - these are themselves booleans, so
    `None` (not `False`) is what "omitted" has to mean here, the same
    optional-vs-omitted convention every other partial-update schema in this
    file already uses."""

    value: float | None = None
    flipped: bool | None = None
    suppressed: bool | None = None
    allow_rotation: bool | None = None
    # `alignment` / `secondary_flip`: sent as a value they set the branch, sent as null they reset it to Closest (the
    # endpoint reads `model_fields_set`, so omitted still means "leave"). `flipped` is the deprecated alias of them.
    alignment: Literal["aligned", "anti_aligned"] | None = None
    secondary_flip: bool | None = None
    # As `MateCreate.branch_changes`: earlier mates the user confirmed moving so this edit can be met.
    branch_changes: list[BranchChangeRequest] = []
    # Limit mates only: sent as a number they set the bound, sent as null they remove it (the endpoint reads `model_fields_set`).
    limit_min: float | None = None
    limit_max: float | None = None
    # N1b: true = take the faces the mate is bound to as right (a held mate's `moved_references`): they are re-stamped (index and signature) and the hold is
    # cleared. Does nothing for a reference that is lost; allowed on every mate type, with or without `solve=`.
    confirm_references: bool = False


class MateMotionReferencePose(BaseModel):
    occurrence_id: str
    transform: RigidTransformResponse


class MateMotionRequest(BaseModel):
    """`POST .../occurrences/{occurrence_id}/mate-motion`'s body
    (`docs/constrained-drag-implementation-plan.md` §3). `occurrence_id` is the
    GRABBED occurrence; `transform` is the pose wanted for it (null = its
    stored pose); `lever_arm` (mm) is the rotation weight of the retraction
    metric (default: the grabbed occurrence's bounding radius); `commit`
    persists the solved group atomically."""

    transform: RigidTransformResponse | None = None
    lever_arm: float | None = Field(default=None, gt=0)
    commit: bool = False
    # Warm start (smoothness): the poses the client last accepted/showed for the members. The solve treats them as the
    # members' current poses (seed, nearest-solution reference, free-motion analysis, `jump`) instead of the stored ones, so
    # consecutive anchors of one drag are measured from each other and the freedoms nothing pins down (a follower's
    # spin, a bolt's slide) do not jump back to the grab-time values. Null = the stored poses (the old behaviour).
    reference: list[MateMotionReferencePose] | None = None
    # The resolved mate geometry (`constraint_model` in the response) is static during a drag: a client that already holds it
    # for this group asks for it once and sends false afterwards.
    include_constraint_model: bool = True


class MateMotionMember(BaseModel):
    occurrence_id: str
    transform: RigidTransformResponse
    mobility: int


class MateMotionChart(BaseModel):
    kind: Literal["se3_owner_frame"] = "se3_owner_frame"
    lever_arm: float


class FreeMotion(BaseModel):
    """One motion an under-constrained occurrence can still make, in the occurrence's OWN part frame (the frame its
    `face_selector`s use). A list of these is a basis of the free space: any mix of them is free too. See
    `assembly_group.free_motions_for_member`."""

    kind: Literal["slide", "spin", "screw"]
    direction: list[float] | None = None  # slide: unit direction
    axis: list[float] | None = None  # spin / screw: unit axis
    through: list[float] | None = None  # spin / screw: the point on the axis nearest the part origin (mm)
    pitch_per_turn: float | None = None  # screw: mm advanced along the axis per full turn


class ConstraintStatusEntry(BaseModel):
    """One occurrence's row of `GET /parts/{id}/constraint-status`."""

    status: Literal["fixed", "fully_constrained", "under_constrained", "over_constrained"]
    dof: int  # the occurrence's own mobility (0 for fixed / fully constrained)
    # Only for `under_constrained`: what it can still do (empty for every other status).
    free_motions: list[FreeMotion] = []
    # M1 (`app.document.rigid_sets`): the rigid set the occurrence belongs to - members the mates lock to each other move as one
    # body. Every member of a set carries the same id (the set's first occurrence in the Part's order); null for an occurrence in
    # no set, and for a set locked to a fixed part (nothing in it moves: its members read `fully_constrained`).
    rigid_set: str | None = None


class AssemblyTreeConstraint(BaseModel):
    """`GET /parts/{id}/assembly-tree`: what `constraint-status` reports for an occurrence within its parent Part (`status`, `dof`,
    `rigid_set`; `free_motions` are left out), plus how many of the parent's unsuppressed mates touching it are `broken` / `near`
    (the `mates` listing's status, counted by the mate's top-level occurrences)."""

    status: Literal["fixed", "fully_constrained", "under_constrained", "over_constrained"]
    dof: int
    rigid_set: str | None = None
    broken_mates: int = 0
    near_mates: int = 0


class AssemblyTreeMates(BaseModel):
    """The mates of one assembly level. `broken` / `near` / `held` / `lost` are null when the call was made without `status`."""

    count: int
    suppressed: int
    broken: int | None = None
    near: int | None = None
    held: int | None = None
    lost: int | None = None


class AssemblyTreePatterns(BaseModel):
    """The component patterns of one assembly level (their copies are not nodes)."""

    count: int
    suppressed: int


class AssemblyTreeProblems(BaseModel):
    """Rolled-up problems of an assembly's subtree (`docs/assembly-tree/spec.md`, "Problem counts"): missing-file and cycle rows,
    broken mates, over-constrained rows (state slot `over_constrained`) and near mates, over every level below and including this
    one, skipping suppressed subtrees. `broken` / `over_constrained` / `near` are null without `status`."""

    missing: int
    cycles: int
    broken: int | None = None
    over_constrained: int | None = None
    near: int | None = None


class AssemblyTreeFolder(BaseModel):
    """One user folder of an assembly level (`docs/assembly-tree/spec.md` section 15): `occurrence_ids` in the Part's occurrence
    order, only ids that are among the Part's occurrences."""

    id: str
    name: str
    occurrence_ids: list[str]


class AssemblyTreeNode(BaseModel):
    """One placed occurrence in `GET /parts/{id}/assembly-tree` (`docs/assembly-tree/spec.md`, "Node")."""

    occurrence_id: str
    path: list[str]
    external_ref: str | None = None
    ref_part_id: str | None = None
    resolved_part_id: str | None = None
    part_name: str | None = None
    name_override: str | None = None
    kind: Literal["assembly", "part", "missing"]
    fixed: bool = False
    hidden: bool = False
    suppressed: bool = False
    color: str | None = None
    constraint: AssemblyTreeConstraint | None = None
    feature_count: int | None = None
    placements: int | None = None
    cycle: bool = False
    truncated: bool = False
    # With `status`: this assembly level's status could not be computed (logged on the server); its `mates` status counts and
    # its children's `constraint` are null, and it adds nothing of its own to `problems`. Always false without `status`.
    status_failed: bool = False
    mates: AssemblyTreeMates | None = None
    patterns: AssemblyTreePatterns | None = None
    problems: AssemblyTreeProblems | None = None
    # User folders of the placed Part's level (section 15) on a walked assembly node; `[]` on parts, missing, cycle and
    # depth-truncated nodes.
    folders: list[AssemblyTreeFolder] = []
    children: list["AssemblyTreeNode"] = []


class AssemblyTreeResponse(BaseModel):
    """`GET /parts/{part_id}/assembly-tree`: the root Part and its whole hierarchy (`docs/assembly-tree/spec.md`, "Response")."""

    part_id: str
    part_name: str
    kind: Literal["assembly", "part"]
    feature_count: int
    status_included: bool
    truncated: bool = False
    status_failed: bool = False  # the root's own level (as on a node)
    mates: AssemblyTreeMates | None = None
    patterns: AssemblyTreePatterns | None = None
    problems: AssemblyTreeProblems | None = None
    folders: list[AssemblyTreeFolder] = []  # the root's own level (section 15); `[]` when `kind` is `part`
    children: list[AssemblyTreeNode] = []
    node_count: int
    max_depth: int
    max_nodes: int
    truncated_depth: bool = False
    truncated_nodes: bool = False
    status_incomplete: bool = False  # some level anywhere has `status_failed`


class MateMotionQuality(BaseModel):
    residual_inf: float
    sigma_min: float | None = None  # null at rank 0
    sigma_gap: float | None = None  # null at rank 0
    max_step: float | None = None  # weighted mm the first-order screw model is trusted for; null = no curvature seen (docs/motion/projector-spec.md)
    jump: float | None = None


class MateMotionDiagnostics(BaseModel):
    solve_ms: float


class MateMotionResponse(BaseModel):
    """The nearest mate-satisfying configuration of the grabbed occurrence's whole
    mate-graph component (never stored unless `commit`), and its free motion.
    `dof` is the GROUP dof (`6k - rank(J)`); `members` order defines the column order
    of `basis` (rows: orthonormal in the lever-arm metric, `[dx dy dz rx ry rz]` per
    member). `converged: false` carries NO basis, dof or members - clients must not
    read that as "all free"."""

    converged: bool
    dof: int | None = None
    grounded: bool | None = None
    members: list[MateMotionMember] = []
    basis: list[list[float]] | None = None
    chart: MateMotionChart | None = None
    quality: MateMotionQuality | None = None
    diagnostics: MateMotionDiagnostics | None = None
    committed: bool = False
    # N1b (plan N-6): the mates of this group left out of the solve because a reference of theirs is held or lost (ids; see `MateResponse.held`). Left out of the
    # answer when none, so every older answer stays as it was.
    held_mate_ids: list[str] = []
    # Resolved mate geometry for the client's local nearest-point retraction (docs/motion/projector-spec.md section 4b): `version`,
    # `members` (occurrence ids, the basis order) and `mates` (type, value, allow_rotation, sides a/b with `member` index or -1 +
    # optional `frozen` {r, t} + local point / axis_origin / direction / perp / plane {origin, normal}). Null = not available
    # (not converged, or a mate the client cannot evaluate): the client keeps projecting.
    constraint_model: dict[str, Any] | None = None

    @model_serializer(mode="wrap")
    def _held_only_when_present(self, handler):
        data = handler(self)
        if isinstance(data, dict) and not self.held_mate_ids:
            data.pop("held_mate_ids", None)
        return data


class MateSolvePreviewMember(BaseModel):
    occurrence_id: str
    transform: RigidTransformResponse


class MateBranchValues(BaseModel):
    alignment: Literal["aligned", "anti_aligned"] | None = None
    secondary_flip: bool | None = None


class MateSolveAlternative(BaseModel):
    """One converged placement of the new mate: the branch values that produce it, the members it moves (as in
    `MateSolvePreviewResponse.members`, the driven occurrence first) and how far it moves them (`movement_cost`: the weighted
    pose distance from the start, mm + lever-arm-scaled radians; only the order matters)."""

    alignment: Literal["aligned", "anti_aligned"] | None = None
    secondary_flip: bool | None = None
    members: list[MateSolvePreviewMember]
    movement_cost: float


class MateSolvePreviewResponse(BaseModel):
    """Test report item 3 (New Mate ghost preview): `POST /parts/{part_id}/
    occurrences/{occurrence_id}/preview-mate-solve`'s response - a dry-run
    counterpart to `OccurrenceResponse` (`solve_for_occurrence`'s own
    success shape). `transform` is `None` whenever `converged` is `False`
    (an in-progress, not-yet-fully-specified, or geometrically invalid
    payload - all expected, frequent states while the user is still
    picking/adjusting a Mate's type/value/flip, never reported as an error
    the way `solve_for_occurrence`'s own 422 is for an *already-created*
    Mate)."""

    converged: bool
    transform: RigidTransformResponse | None = None
    # Which solve produced `transform`: "minimal" (only the driven occurrence moves) or "group" (neighbours follow too).
    # Null when not converged.
    movement_used: Literal["group", "minimal"] | None = None
    # Every member whose pose the preview moves: the driven occurrence first (always listed, its pose is `transform`), then each
    # follower that changed. A client ghosts all of them, so what it shows is what Confirm will store. Empty when not converged.
    members: list[MateSolvePreviewMember] = []
    # The new mate is only met if these EARLIER mates move to their other branch (`docs/mate-solution-choice-plan.md` Phase 2b): the
    # ghost already shows that placement, and Confirm must send exactly these back (`MateCreate.branch_changes`). Empty when nothing
    # has to move. Only mates whose branch the program chose are ever listed.
    branch_changes: list[BranchChangeResponse] = []
    # `converged: false` because mates the USER set explicitly stand in the way (their other branch would have worked): change one of
    # them to allow this mate. Never moved automatically.
    blocked_by: list[str] = []
    # `converged: false` and no branch combination works: the existing mates this one fights with (each, suppressed, lets it converge).
    conflicting: list[str] = []
    # Phase 3: the branch the ghost shows (restricted to `controls`; `None` for a field the geometry does not use), in the convention
    # `MateCreate.alignment` / `secondary_flip` take - a client that lets the user pick one sends these back as they are.
    resolved: MateBranchValues | None = None
    # The branch fields that mean something for the picked geometry (`"alignment"`, `"secondary_flip"`): the client shows exactly these
    # controls and never works out geometry kinds itself. Empty for a mate with no branch (point-point, point-plane COINCIDENT, ...).
    controls: list[Literal["alignment", "secondary_flip"]] = []
    # Every combination of the new mate's controls that converges (the other mates keep their persisted branches), nearest to the
    # start first: "Next solution" steps through these. Empty when the mate has no controls or nothing else converges.
    alternatives: list[MateSolveAlternative] = []
    # A gear / rack and pinion / screw mate: the ratio, travel per turn or lead it would be made with (the typed one, or the one read
    # from the parts' gear features); null for every other mate.
    coupler_value: float | None = None
    limit_value: float | None = None  # a limit mate preview: the measured value at the current poses
    # M1.1: the preview ran out of its time budget (`assembly_group.PREVIEW_SECONDS`) before it tried everything: `alternatives`,
    # `branch_changes`, `blocked_by` or `conflicting` may be shorter than with no clock. Each step still had its minimum solves.
    budget_exhausted: bool = False
    # N1b (plan N-6): mates of the group left out of this preview because a reference of theirs is held or lost (ids). Left out of the answer when none.
    held_mate_ids: list[str] = []
    # M4: the type the two picks suggest (`app.document.mate_suggest`): "coincident", "concentric", "peg_in_hole", or null for no
    # suggestion. ONLY in the answer to a `type: "auto"` request (left out of every other answer, so an older client's answers stay
    # byte-identical); with a suggestion the rest of the answer is the solve of that type, with none it is `converged: false`.
    suggested_type: Literal["coincident", "concentric", "peg_in_hole"] | None = None
    type_was_auto: bool = Field(default=False, exclude=True)
    # M4.1: the distance the preview was solved with when the request asked for it (`MateCreate.measure_value`, no value): the client shows
    # it in its value box. ONLY in the answer to such a request (null = the picks cannot be measured as a distance).
    measured_value: float | None = None
    measure_asked: bool = Field(default=False, exclude=True)

    @model_serializer(mode="wrap")
    def _suggestion_only_when_asked(self, handler):
        data = handler(self)
        if isinstance(data, dict):
            if not self.type_was_auto:
                data.pop("suggested_type", None)
            if not self.measure_asked:
                data.pop("measured_value", None)
            if not self.held_mate_ids:
                data.pop("held_mate_ids", None)  # N1b: only present when a mate was left out, so every older answer stays as it was
        return data


class ComponentPatternAxisSchema(BaseModel):
    """The wire form of `app.document.models.ComponentPatternAxis` - a free
    world-space origin + direction, reused verbatim both directions (create
    and response), the same "one schema, both directions" precedent
    `MateEntityRefResponse` already establishes."""

    origin: tuple[float, float, float] = (0.0, 0.0, 0.0)
    direction: tuple[float, float, float] = (0.0, 0.0, 1.0)


class ComponentPatternResponse(BaseModel):
    """`GET /parts/{part_id}/component-patterns`'s per-entry shape -
    `app.document.models.ComponentPattern` itself."""

    id: str
    source_occurrence_ids: list[str]
    pattern_type: Literal["linear", "circular"]
    direction: tuple[float, float, float] = (1.0, 0.0, 0.0)
    count: int = 1
    spacing: float = 0.0
    reverse: bool = False
    # Bug report (assembly testing): the optional second direction - see
    # `app.document.models.ComponentPattern`'s own doc comment on these four
    # fields.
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
    suppressed: bool = False


class ComponentPatternUpdateResponse(ComponentPatternResponse):
    """`PATCH .../component-patterns/{id}`'s response: the stored pattern plus the mates this edit left unsatisfied (the edit is
    always stored; a mate on one of the pattern's copies that the mated part could not follow is left `broken`)."""

    broken_mate_ids: list[str] = []


class ComponentPatternDissolveResponse(BaseModel):
    """`POST .../component-patterns/{id}/dissolve`'s response: the new occurrences (tree order: each right after its source, in
    index order) and `renamed`, every old copy segment (`<source>#pattern:<pattern id>:<index>`) -> the new occurrence's id."""

    occurrences: list[OccurrenceResponse]
    renamed: dict[str, str]


class ComponentPatternCreate(BaseModel):
    """Phase 7 (`docs/assembly-scope.md` §3 item 7): `POST /parts/
    {part_id}/component-patterns`'s request body - creates a `ComponentPattern`
    repeating every top-level Occurrence named in `source_occurrence_ids`,
    either Linear (`pattern_type="linear"`, the default) - along `direction`
    (`count` instances, `spacing` apart), optionally crossed with a second
    `direction_2` (`count_2` instances, `spacing_2` apart) for a 2D grid once
    `count_2 > 1` - or Circular (`pattern_type="circular"`) - `count_angular`
    instances spaced evenly across `angle_total` degrees around `axis`. Which
    field group is actually required depends on `pattern_type` (see
    `app.document.router._validate_component_pattern_create`), the same
    "payload shape validated by the API layer, not the schema" split
    `PatternFeatureCreate` already uses for its own two construction
    methods."""

    source_occurrence_ids: list[str]
    pattern_type: Literal["linear", "circular"] = "linear"
    direction: tuple[float, float, float] = (1.0, 0.0, 0.0)
    count: int = 1
    spacing: float = 0.0
    reverse: bool = False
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


class ComponentPatternUpdate(BaseModel):
    """Partial update, the omitted-vs-current-value convention
    `PatternFeatureUpdate` already establishes. `pattern_type` is never
    changed by an update - mirrors `PatternFeatureUpdate`'s identical
    "construction method itself never changes" convention (switching
    Linear <-> Circular is a delete+recreate, not an edit).

    `skip_indices` (Phase 11, mirroring `PatternFeatureUpdate`'s own
    identical field) needs the same omitted-vs-explicitly-cleared
    distinction: `None` leaves the pattern's current skip set untouched,
    `[]` explicitly un-skips every previously-skipped instance."""

    source_occurrence_ids: list[str] | None = None
    direction: tuple[float, float, float] | None = None
    count: int | None = None
    spacing: float | None = None
    reverse: bool | None = None
    direction_2: tuple[float, float, float] | None = None
    count_2: int | None = None
    spacing_2: float | None = None
    reverse_2: bool | None = None
    axis: ComponentPatternAxisSchema | None = None
    count_angular: int | None = None
    angle_total: float | None = None
    reverse_angular: bool | None = None
    skip_indices: list[int] | None = None
    orient_with_rotation: bool | None = None
    suppressed: bool | None = None


class SceneOverrideSchema(BaseModel):
    """Scenes (`docs/scenes-scope.md` section 4): what one scene changes about one placed instance (`models.SceneOverride`).
    `path` is an occurrence path from the scene's Part (`#pattern:` copies allowed; "" = the Part's own bodies, appearance only);
    `transform` is the node's local transform at its own level (mm); `body_id` / `face` narrow an `appearance` to a body / face
    (never a transform or `hidden`). At least one of transform / hidden / appearance."""

    path: str = ""
    body_id: str | None = None
    face: SubShapeRefSchema | None = None
    transform: RigidTransformResponse | None = None
    hidden: bool | None = None
    appearance: dict | None = None


class SceneViewpointSchema(BaseModel):
    eye: tuple[float, float, float]
    target: tuple[float, float, float]
    up: tuple[float, float, float] = (0.0, 1.0, 0.0)


class TreeFolderCreate(BaseModel):
    """POST /parts/{id}/tree-folders (spec section 15): the server mints the id. `name` is trimmed, 1..80 characters."""

    name: str
    occurrence_ids: list[str] = []


class TreeFolderUpdate(BaseModel):
    """PATCH /parts/{id}/tree-folders/{folder_id}: omitted = unchanged; `occurrence_ids` replaces the whole member list."""

    name: str | None = None
    occurrence_ids: list[str] | None = None


class TreeFolderResponse(BaseModel):
    """A stored user folder: `occurrence_ids` in the Part's occurrence order."""

    id: str
    name: str
    occurrence_ids: list[str]


class SceneCreate(BaseModel):
    """POST /parts/{id}/scenes. `section_planes` is the flat app's SectionPlane JSON, stored as given."""

    name: str
    overrides: list[SceneOverrideSchema] = []
    section_planes: list[dict] = []
    viewpoint: SceneViewpointSchema | None = None


class SceneUpdate(BaseModel):
    """PATCH /parts/{id}/scenes/{scene_id} (Update scene / rename): omitted = unchanged; a given list replaces the whole list;
    an explicit `viewpoint: null` removes the viewpoint."""

    name: str | None = None
    overrides: list[SceneOverrideSchema] | None = None
    section_planes: list[dict] | None = None
    viewpoint: SceneViewpointSchema | None = None


class SceneUnresolved(BaseModel):
    """An override whose target can't be found in the assembly as it is now (D8: kept, ignored, listed). `reason` is one of
    "occurrence_not_found", "pattern_copy_not_found", "part_not_resolved", "body_not_found", "no_match", "ambiguous"."""

    path: str
    body_id: str | None = None
    reason: str


class SceneResponse(BaseModel):
    id: str
    name: str
    overrides: list[SceneOverrideSchema] = []
    section_planes: list[dict] = []
    viewpoint: SceneViewpointSchema | None = None
    unresolved: list[SceneUnresolved] = []


class OccurrenceMoveRequest(BaseModel):
    """POST /parts/{root}/occurrence-moves (`docs/assembly-tree/spec.md` section 16, tree overhaul D2): one call for a reorder and a
    restructure. `from`: the moved occurrence's path from the document's root Part, as a list of occurrence ids (the mate path's
    segments); `to_parent`: the target assembly occurrence's path (`[]`: the root's own level); `before`: an occurrence of the target
    level to land just before (null: at the end); `folder_id`: a user folder of the target level to put it in (null: none)."""

    model_config = ConfigDict(populate_by_name=True)

    from_: list[str] = Field(alias="from")
    to_parent: list[str] = []
    before: str | None = None
    folder_id: str | None = None


class OccurrenceMoveMateRewritten(BaseModel):
    part_id: str
    mate_id: str


class OccurrenceMoveMateMoved(BaseModel):
    """A mate carried to another level: it gets a new id there (`new_id`, in `new_part_id`)."""

    old_part_id: str
    old_id: str
    new_part_id: str
    new_id: str


class OccurrenceMoveMateDropped(BaseModel):
    """A mate the move cannot carry (it reached the moved occurrence through another placement of its old parent Part), in full."""

    part_id: str
    mate: MateResponse


class OccurrenceMoveUndoPart(BaseModel):
    """One Part as it was before the move (`before`) and just after it (`after`, to tell a later change), the native file's shapes."""

    part_id: str
    before: dict
    after: dict


class OccurrenceMoveUndo(BaseModel):
    """The move's undo: sent back unchanged to POST /parts/{root}/occurrence-moves/undo."""

    parts: list[OccurrenceMoveUndoPart]


class OccurrenceMoveResponse(BaseModel):
    """What the move did (or, with `dry_run=true`, would do). `kind`: `reorder` (same Part: the order only), `restructure` (another
    Part) or `none` (a no-op). `occurrence_id` / `path`: the moved occurrence's id (a new one when the target already had its id) and
    its new path from the root. `changed_part_ids`: every Part whose file the move changes (a client marks them unsaved).
    `old_parent_placements` / `target_placements`: how many times the tree places each of the two Parts (1 for the root): above 1,
    the move changes every placement. `undo`: null on a dry run or a no-op."""

    dry_run: bool
    kind: str
    changed: bool
    occurrence_id: str
    path: list[str]
    old_parent_part_id: str
    target_part_id: str
    old_parent_placements: int
    target_placements: int
    mates_rewritten: list[OccurrenceMoveMateRewritten] = []
    mates_moved: list[OccurrenceMoveMateMoved] = []
    mates_dropped: list[OccurrenceMoveMateDropped] = []
    appearance_overrides_dropped: int = 0
    scene_overrides_dropped: int = 0
    changed_part_ids: list[str] = []
    undo: OccurrenceMoveUndo | None = None


class OccurrenceMoveUndoResponse(BaseModel):
    restored_part_ids: list[str]
