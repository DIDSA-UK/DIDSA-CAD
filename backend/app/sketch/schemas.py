import unicodedata
from typing import Annotated, Literal, Union

from pydantic import AfterValidator, BaseModel, ConfigDict, Field, model_validator

from app.sketch.models import Plane
from app.sketch.profile import ProfileStatus
from app.sketch.text_fonts import DEFAULT_FONT, FONT_ALLOWLIST
from app.sketch.text_layout import MAX_SIZE, MIN_SIZE


class _NumberedCreate(BaseModel):
    """Parity follow-ups F4 / A1: a create route may carry the `number` the thing had before (an undo that re-creates a deleted thing passes it so the name
    comes back). Ignored when another thing of the same kind has that number (see `app.sketch.numbering.set_number`)."""

    number: int | None = Field(default=None, ge=1)


class _NumberedResponse(BaseModel):
    """Every point / entity / constraint / reference-dimension response carries its backend `number` (null only for the sketch's origin Point, which is just
    `Origin`). The name is built from it: `Line 3`, `Point 12`, `D4` (dimensions share one counter), `(D5)` (reference dimensions), `Coincident 2`
    (relations by type), `Part corner 2` / `Hole centre 1` (points that track the part). See `app.sketch.numbering`."""

    number: int | None = None


class SketchCreate(BaseModel):
    plane: Plane
    # Sketcher-roadmap Phase 5 - see app.sketch.models.Sketch's own
    # docstring for what these mean; ignored (never applied) for a
    # None-plane Sketch, but this endpoint always creates a fixed-plane one.
    flip: bool = False
    rotation_quarter_turns: int = 0


class SketchResponse(BaseModel):
    id: str
    # C3: null for a Sketch anchored to a custom CreatePlaneFeature via the
    # Document layer (see app.sketch.models.Sketch's own docstring) - always
    # populated for a Sketch created through the standalone /sketch API.
    plane: Plane | None
    origin_point_id: str
    flip: bool = False
    rotation_quarter_turns: int = 0
    # docs/origin-scope.md 5.2 (O2): world axis ("x" / "y" / "z") -> the id of the locked construction Line standing for it (from the origin Point to a
    # pinned tip; drawn infinite by the clients, the tip never shown). Only the axes parallel to the sketch plane; empty for a bare `/sketch` Sketch.
    # The Lines and tips are in the ordinary lines / points. Additive: an older client draws them as short construction lines and cannot move them.
    world_axis_lines: dict[str, str] = {}


class MergePointsRequest(BaseModel):
    """`POST /sketches/{id}/points/merge`: two or more distinct Point ids, in selection order (the order breaks ties for which Point is kept)."""

    point_ids: list[str]


class MergePointsResponse(BaseModel):
    kept_id: str
    absorbed_ids: list[str]
    dropped_constraint_ids: list[str]
    dropped_reference_dimension_ids: list[str]
    converged: bool
    # The whole Sketch before the merge, as a JSON *string* (`json.dumps(sketch_to_dict(...))`), so a client sends it back byte for byte to
    # `PUT /sketches/{id}/state` to undo: a client that parsed and re-serialised it could turn `rotation_quarter_turns: 0` into `0.0` (Godot reads every
    # JSON number as a float), which the backend refuses.
    before: str


class ReferenceDimensionRef(BaseModel):
    """One thing a reference dimension measures: a Point, Line, Circle or Arc of the Sketch."""

    type: Literal["point", "line", "circle", "arc"]
    id: str


class ReferenceDimensionCreate(_NumberedCreate):
    """DIDSA-VR plan, phase 3: `POST .../reference-dimensions`. See `app.sketch.models.ReferenceDimension` for which kinds take which entities."""

    kind: Literal["distance", "horizontal", "vertical", "radius", "diameter", "angle", "arc_length", "horizontal_angle", "point_angle", "min_distance", "max_distance"]
    refs: list[ReferenceDimensionRef]


class ReferenceDimensionUpdate(BaseModel):
    """`PATCH .../reference-dimensions/{id}`: a new kind and / or new entities (what is not sent stays)."""

    kind: Literal["distance", "horizontal", "vertical", "radius", "diameter", "angle", "arc_length", "horizontal_angle", "point_angle", "min_distance", "max_distance"] | None = None
    refs: list[ReferenceDimensionRef] | None = None


class ReferenceDimensionResponse(_NumberedResponse):
    id: str
    kind: str
    refs: list[ReferenceDimensionRef]
    # Computed from where the Points are now (null when the geometry has no such value: two lines that are not parallel have no distance between them).
    # Millimetres, or degrees for an angle. Follows the part when the part is edited, because what it measures does.
    value: float | None = None


class SketchOrientationUpdate(BaseModel):
    """Sketcher-roadmap Phase 5: the request body for `PATCH .../orientation`
    - both fields required (not optional-and-partial like most other PATCH
    bodies in this file) since flip/rotation are only ever meaningful set
    together as a single new orientation, not independently patched."""

    flip: bool
    rotation_quarter_turns: int


class PointCreate(_NumberedCreate):
    x: float
    y: float


class PointUpdate(BaseModel):
    x: float
    y: float


class PointPlacement(BaseModel):
    """One point's wished position, carried by SolveRequest.point_updates."""

    id: str
    x: float
    y: float


class PointResponse(_NumberedResponse):
    id: str
    x: float
    y: float
    # On-device feedback ("converted edges... all the converted lines are
    # completely mobile... the converted entities should be projected onto
    # the sketch plane and locked at that projection point"): whether this
    # Point must be treated as immobile - a live-tracked `Sketch.external_
    # references` Point or one covered by a user-authored `FixedConstraint`
    # alike (see `Sketch.is_point_locked`, the single canonical predicate
    # for this). The client uses this to exclude such a Point from drag
    # targeting, the same way it already excludes the sketch origin.
    is_locked: bool = False
    # DIDSA-VR plan, phase 2: a Point made only to point the sketch at the part's own geometry (`Sketch.reference_ids`). Clients draw it quietly and do not offer it for
    # selection or deletion. Additive: older clients ignore it.
    is_reference: bool = False


class DeleteEntityResponse(BaseModel):
    """On-device feedback ("when deleting lines, curves, trimming I end up
    with floating, redundant points"): the shared response shape for every
    `DELETE .../lines|circles|arcs|ellipses|polygons|splines|texts/{id}`
    endpoint - was a bare `204 No Content` before this, since deleting an
    entity never used to have anything else to report. Now it always might:
    `Sketch.delete_line`/`delete_circle`/etc. auto-prune whichever of the
    deleted entity's own defining Points nothing else references anymore
    (see `Sketch._prune_orphaned_points`) - `pruned_point_ids` is exactly
    that list (possibly empty), so the client can drop them from its own
    local cache too, not just the entity it explicitly asked to delete."""

    pruned_point_ids: list[str] = []


class LineCreate(_NumberedCreate):
    """Create a line from an existing start Point, plus either an existing
    end Point's id (explicit sharing - no coordinate-matching/auto-merge)
    or a length and direction angle (radians from the +x axis), which
    creates a new end Point."""

    start_point_id: str
    end_point_id: str | None = None
    length: float | None = None
    angle: float | None = None
    construction: bool = False

    @model_validator(mode="after")
    def check_creation_mode(self) -> "LineCreate":
        if self.end_point_id is not None:
            if self.length is not None or self.angle is not None:
                raise ValueError("Provide either 'end_point_id', or 'length' and 'angle', not both")
        elif self.length is None or self.angle is None:
            raise ValueError("Provide either 'end_point_id', or both 'length' and 'angle'")
        return self


class LineUpdate(BaseModel):
    """Update a line's length and/or its construction flag. `length` moves
    the end Point along the existing direction (see PATCH .../points/{id}
    to move an endpoint directly). `construction` is optional so the
    client can toggle Make-Construction/Make-Solid without also resending
    a length - omitted fields are left unchanged."""

    length: float | None = None
    construction: bool | None = None


# `type` is a discriminator so that when Circle/Arc entities are added,
# the entity collection response becomes Union[LineResponse, CircleResponse, ...]
# without restructuring the API layer.
class LineResponse(_NumberedResponse):
    type: Literal["line"] = "line"
    id: str
    start_point_id: str
    end_point_id: str
    length: float
    construction: bool = False
    is_reference: bool = False  # see PointResponse.is_reference


class LineTrimRequest(BaseModel):
    """Sketcher-roadmap Phase 11: which of the Line's own two endpoints the
    client is adjusting - see `Sketch.trim_or_extend_line`'s own doc
    comment for what happens next. The *other* end (whichever
    `moved_point_id` isn't) stays fixed and anchors the search direction;
    the client resolves this from wherever the user tapped nearest, the
    same "which end is closer to the tap" the scope doc's own client-tool
    section describes."""

    moved_point_id: str


class LineTrimResponse(BaseModel):
    """`line` already reflects the new endpoint (`start_point_id`/
    `end_point_id` repointed if a fresh Point was created, unchanged ids
    with a moved (x, y) otherwise - see `created_new_point`).
    `moved_point` is always a real, current Point at the new position;
    `created_new_point` tells the client whether that's a brand new Point
    it needs to add to its own local cache (True) or an existing one it
    already has and just needs to re-fetch/update in place (False) - see
    `Sketch.trim_or_extend_line`'s own doc comment for why this distinction
    exists (a shared endpoint is never moved in place)."""

    line: LineResponse
    moved_point: PointResponse
    created_new_point: bool


class OffsetRequest(BaseModel):
    """Sketcher-roadmap Phase 9 v1 (Offset Entities): shared payload for
    `POST .../lines/{id}/offset`, `.../circles/{id}/offset`, and
    `.../arcs/{id}/offset` - see `Sketch.offset_line`/`offset_circle`/
    `offset_arc`'s own doc comments for the sign convention and what a
    negative `distance` means for each entity kind."""

    distance: float
    construction: bool = False
    # Bug report 2026-12-16 W1: keep the result tied to its source by one signed distance (a `SketchOffsetGroup`, returned as `offset_group`).
    # False makes the frozen copy offsets always made before. Default True: an older client that sends nothing gets the linked offset.
    linked: bool = True


class OffsetGroupResponse(BaseModel):
    """Bug report 2026-12-16 W1: a linked offset group (`app.sketch.models.SketchOffsetGroup`). `number` is its dimension's `D` number (it
    shares the dimensions' counter); `distance` is the signed value the dimension shows and `PATCH .../offset-groups/{id}` sets; `side[i]` and
    `source_entity_ids[i]` belong to `offset_entity_ids[i]`. `tangent_point_ids`: the offset corners where the members meet smoothly."""

    id: str
    number: int | None = None
    source_entity_ids: list[str]
    offset_entity_ids: list[str]
    distance: float
    side: list[int]
    tangent_point_ids: list[str] = []


class OffsetGroupUpdate(BaseModel):
    """`PATCH .../offset-groups/{id}`: the group's new signed distance (not 0; a sign change moves every member to the other side)."""

    distance: float


class OffsetLineResponse(BaseModel):
    """`Sketch.offset_line` always creates two brand-new Points (or reuses
    existing ones via `add_or_reuse_point`) that the client has no other
    way to learn the coordinates of - bundled here the same way
    `ExternalEdgeReferenceResponse`/`LineTrimResponse` already bundle
    whatever new Point data their own callers need, in one round trip."""

    line: LineResponse
    start_point: PointResponse
    end_point: PointResponse
    offset_group: OffsetGroupResponse | None = None  # W1: the linked offset's group (None when `linked` was False)


class OffsetChainRequest(BaseModel):
    """Offset Entities v2 (on-device feedback: "offset should allow the
    selection of multiple entities and should operate intuitively... if
    the origin lines are connected, the offset lines should be connected
    effectively trimming or extending the new lines to their intersect"):
    `entity_ids` may be any mix of Line and Arc ids (not Circle - see
    `Sketch.offset_chain`'s own doc comment for why). `distance`/
    `construction` carry the exact same meaning as `OffsetRequest`, just
    applied to every listed entity at once, with every connected chain kept
    on one side: `distance` is signed by the chain's first Line in
    `entity_ids` (else its first Arc), see `offset_chain`."""

    entity_ids: list[str]
    distance: float
    construction: bool = False
    linked: bool = True  # see OffsetRequest.linked

# `OffsetChainResponse` (referencing `LineResponse`/`ArcResponse`) lives
# further down this file, right after `OffsetArcResponse` - same forward-
# reference pitfall as `OffsetCircleResponse`/`OffsetArcResponse` below
# (`ArcResponse` isn't defined yet at this point in the file).

# `OffsetCircleResponse`/`OffsetArcResponse` (referencing `CircleResponse`/
# `ArcResponse`) live further down this file, right after those two are
# defined - Pydantic evaluates field type annotations at class-definition
# time (no `from __future__ import annotations` here), so a forward
# reference to a not-yet-defined class raises `NameError` at import, same
# pitfall `SketchEntityRefSchema`'s own doc comment already documents for
# this exact file.


class LineSplitTrimRequest(BaseModel):
    """On-device feedback follow-up: where on the Line the user actually
    clicked (sketch-space coordinates, not necessarily exactly on the Line
    itself) - see `Sketch.split_trim_line`'s own doc comment for how this
    is resolved into which segment gets removed. A 422 (see
    `app.sketch.router`'s endpoint) means the click wasn't bracketed by two
    interior crossings - the caller should fall back to `POST .../trim`
    (`LineTrimRequest`) instead, exactly as before this endpoint existed."""

    click_x: float
    click_y: float


class LineSplitTrimResponse(BaseModel):
    """The two Lines the original was split into - `line1` runs from the
    original start Point to the nearer-of-two crossing, `line2` from the
    farther crossing to the original end Point (see `split_trim_line`'s own
    doc comment). The original Line id no longer exists."""

    line1: LineResponse
    line2: LineResponse


class CircleCreate(_NumberedCreate):
    """Create a circle from an existing center Point, plus one of three
    ways to define the radius Point: an existing Point's id (explicit
    sharing), a radius and angle (radians from the +x axis) which creates a
    new Point at that position, or - the centre-point circle tool's own
    mode - a bare radius with no angle at all, which creates the new Point
    as the circle's own north cardinal point (vertically above centre) -
    see `Sketch.add_circle`'s own doc comment."""

    center_point_id: str
    radius_point_id: str | None = None
    radius: float | None = None
    angle: float | None = None
    construction: bool = False

    @model_validator(mode="after")
    def check_creation_mode(self) -> "CircleCreate":
        if self.radius_point_id is not None:
            if self.radius is not None or self.angle is not None:
                raise ValueError("Provide either 'radius_point_id', or 'radius' (optionally with 'angle'), not both")
        elif self.radius is None:
            raise ValueError("Provide either 'radius_point_id', or 'radius' (optionally with 'angle')")
        return self


class CircleResponse(_NumberedResponse):
    type: Literal["circle"] = "circle"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    center_point_id: str
    radius_point_id: str
    radius: float
    construction: bool = False
    is_reference: bool = False  # see PointResponse.is_reference
    # [north, east, south, west] - see the backend's Circle.cardinal_point_ids
    # docstring for how each is solver-locked.
    cardinal_point_ids: list[str]
    # On-device feedback ("converted edges... are not constrained to their
    # parent edge"): `radius`'s own backing DistanceConstraint id (see
    # `Sketch.add_circle`'s own doc comment) - lets a caller that creates a
    # Circle outside the normal draw-then-confirm flow (`app.document.
    # router.convert_body_edge`) explicitly confirm this constraint's own
    # `provisional` flag via the existing PATCH .../constraints/{id}
    # endpoint, the same "any explicit value PATCH clears provisional"
    # mechanism the ghost-dimension confirm flow already uses.
    radius_constraint_id: str


class CircleUpdate(BaseModel):
    """Update a circle's construction flag - mirrors LineUpdate. There is
    no radius field here: a circle's radius is driven by its
    DistanceConstraint (see Sketch.add_circle), not edited directly."""

    construction: bool | None = None


class ArcCreate(_NumberedCreate):
    """Create an arc from an existing center Point and an existing start
    Point (together fixing the radius), plus either an existing end
    Point's id (explicit sharing) or an end angle (radians from the +x
    axis), which creates a new end Point on the same circle - mirroring
    CircleCreate's existing-vs-computed-point pattern, one Point further
    along."""

    center_point_id: str
    start_point_id: str
    end_point_id: str | None = None
    end_angle: float | None = None
    construction: bool = False

    @model_validator(mode="after")
    def check_creation_mode(self) -> "ArcCreate":
        if self.end_point_id is not None:
            if self.end_angle is not None:
                raise ValueError("Provide either 'end_point_id' or 'end_angle', not both")
        elif self.end_angle is None:
            raise ValueError("Provide either 'end_point_id' or 'end_angle'")
        return self


class ArcResponse(_NumberedResponse):
    type: Literal["arc"] = "arc"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    center_point_id: str
    start_point_id: str
    end_point_id: str
    radius: float
    construction: bool = False
    is_reference: bool = False  # see PointResponse.is_reference
    # See CircleResponse.radius_constraint_id's own doc comment.
    radius_constraint_id: str


class OffsetCircleResponse(BaseModel):
    """Offset Entities' Circle-shaped sibling to `OffsetLineResponse` (see
    that class's own doc comment for why this lives here, after
    `CircleResponse`, rather than back with `OffsetRequest`/
    `OffsetLineResponse`) - `Sketch.offset_circle` always reuses the
    *same* center Point (concentric is unambiguous), so only
    `radius_point` is ever new and needs bundling here."""

    circle: CircleResponse
    radius_point: PointResponse
    offset_group: OffsetGroupResponse | None = None  # see OffsetLineResponse.offset_group


class OffsetArcResponse(BaseModel):
    """Offset Entities' Arc-shaped sibling to `OffsetCircleResponse` (same
    "lives after `ArcResponse`" reasoning) - the center Point is reused
    unchanged, but the start/end Points are always fresh."""

    arc: ArcResponse
    start_point: PointResponse
    end_point: PointResponse
    offset_group: OffsetGroupResponse | None = None  # see OffsetLineResponse.offset_group


class OffsetChainResponse(BaseModel):
    """`Sketch.offset_chain`'s response - the resulting Lines and Arcs
    (each entity id in the request produces exactly one of these, in the
    same kind as its source), plus every new/reused Point either
    referenced (deduplicated: a Point shared at a joined corner appears
    here once, not once per entity that references it - the client should
    upsert by id, same as everywhere else in this API)."""

    lines: list[LineResponse] = []
    arcs: list[ArcResponse] = []
    points: list[PointResponse] = []
    offset_group: OffsetGroupResponse | None = None  # see OffsetLineResponse.offset_group


class ArcUpdate(BaseModel):
    """Update an arc's construction flag - mirrors CircleUpdate. There is
    no radius field here either: an arc's radius is driven by its two
    DistanceConstraints (see Sketch.add_arc), not edited directly."""

    construction: bool | None = None


class ArcTrimRequest(BaseModel):
    """`Sketch.trim_or_extend_arc`'s own request shape - identical contract
    to `LineTrimRequest`, just for an Arc's start/end Point instead of a
    Line's."""

    moved_point_id: str


class ArcTrimResponse(BaseModel):
    """Mirrors `LineTrimResponse` exactly, for an Arc instead of a Line."""

    arc: ArcResponse
    moved_point: PointResponse
    created_new_point: bool


class CircleTrimRequest(BaseModel):
    """`Sketch.trim_circle`'s own request shape - a Circle has no endpoint
    to name, so the click position itself (sketch-space coordinates)
    determines which segment is excluded from the resulting Arc - see that
    method's own doc comment."""

    click_x: float
    click_y: float


class CircleTrimResponse(BaseModel):
    """The Circle no longer exists (converted, not just modified) - `arc`
    is the new entity replacing it, spanning every angle except the
    clicked segment. `pruned_point_ids` (see `DeleteEntityResponse`'s own
    doc comment) - the old Circle's own `radius_point_id`/
    `cardinal_point_ids` are prime examples of exactly the "floating,
    redundant points" this auto-prunes, since the new Arc only ever
    reuses the old Circle's *center* Point."""

    arc: ArcResponse
    pruned_point_ids: list[str] = []


class EllipseCreate(_NumberedCreate):
    """Create an ellipse from an existing center Point, plus either an
    existing major-axis Point's id (explicit sharing) or a major radius
    and angle (radians from the +x axis), which creates a new major-axis
    Point - mirrors CircleCreate's existing-vs-computed-point pattern.
    `minor_radius` always places a brand-new minor-axis Point exactly
    perpendicular to the major axis (see the backend's
    `app.sketch.models.Ellipse` docstring - there is no existing-minor-
    Point sharing option, since a minor-axis Point can only ever come from
    an Ellipse's own creation) and must not exceed the major radius."""

    center_point_id: str
    major_point_id: str | None = None
    major_radius: float | None = None
    angle: float | None = None
    minor_radius: float
    construction: bool = False

    @model_validator(mode="after")
    def check_creation_mode(self) -> "EllipseCreate":
        if self.major_point_id is not None:
            if self.major_radius is not None or self.angle is not None:
                raise ValueError("Provide either 'major_point_id', or 'major_radius' and 'angle', not both")
        elif self.major_radius is None or self.angle is None:
            raise ValueError("Provide either 'major_point_id', or both 'major_radius' and 'angle'")
        return self


class EllipseResponse(_NumberedResponse):
    type: Literal["ellipse"] = "ellipse"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    center_point_id: str
    major_point_id: str
    major_point_neg_id: str
    minor_point_id: str
    minor_point_neg_id: str
    major_axis_line_id: str
    minor_axis_line_id: str
    major_radius: float
    minor_radius: float
    rotation: float
    construction: bool = False
    is_reference: bool = False  # a helper made by a reference convert (reference-overhaul R-F)
    # `major_radius`/`minor_radius`'s own backing DistanceConstraint ids
    # (`Sketch.add_ellipse`'s own doc comment) - CircleResponse.
    # radius_constraint_id's Ellipse-shaped sibling, added alongside AI
    # Modelling's dimension-driven-sketches workstream so a caller (the AI
    # plan translator, or any future caller) can confirm either provisional
    # size constraint via the existing PATCH .../constraints/{id} endpoint,
    # the same "any explicit value PATCH clears provisional" mechanism
    # Circle/Arc/Polygon/Slot's own radius_constraint_id already exposes.
    major_constraint_id: str
    minor_constraint_id: str


class EllipseArcCreate(_NumberedCreate):
    """Create a partial ellipse from an existing centre Point and an
    existing major-axis Point (together fixing the major radius and
    rotation, same as ArcCreate's own existing start Point fixing a
    circular Arc's radius), plus a minor radius and a start/end angle pair
    (radians in the ellipse's own parametric frame - see the backend's
    `app.sketch.models.EllipseArc.local_angle` docstring) used to place
    new start/end Points exactly on that ellipse's curve. No existing-
    point-sharing option for start/end, unlike Arc's own optional
    `end_point_id` - both are always freshly placed, since a partial
    ellipse's whole point is to trace a specific sweep between two angles
    a caller chooses, not to reuse an already-existing curve Point."""

    center_point_id: str
    major_point_id: str
    minor_radius: float
    start_angle: float
    end_angle: float
    construction: bool = False


class EllipseArcResponse(_NumberedResponse):
    type: Literal["ellipse_arc"] = "ellipse_arc"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    center_point_id: str
    major_point_id: str
    minor_point_id: str
    start_point_id: str
    end_point_id: str
    major_axis_line_id: str
    minor_axis_line_id: str
    major_radius: float
    minor_radius: float
    rotation: float
    construction: bool = False
    is_reference: bool = False  # a helper made by a reference convert (bug report 2026-11-18 part C)


class EllipseTrimRequest(BaseModel):
    """`Sketch.trim_ellipse`'s own request shape - mirrors
    `CircleTrimRequest` exactly: an Ellipse has no endpoint to name either,
    so the click position itself determines which segment is excluded from
    the resulting EllipseArc."""

    click_x: float
    click_y: float


class EllipseTrimResponse(BaseModel):
    """Mirrors `CircleTrimResponse` exactly, for an Ellipse converting into
    an EllipseArc instead of a Circle converting into an Arc - the Ellipse
    no longer exists (converted, not just modified); `pruned_point_ids`
    covers its own now-orphaned negative axis-tip Points, which the new
    EllipseArc never reuses (EllipseArc has no negative tips of its own -
    see that class's own docstring)."""

    ellipse_arc: EllipseArcResponse
    pruned_point_ids: list[str] = []


class EllipseUpdate(BaseModel):
    """Update an ellipse's construction flag. There is no radius field
    here: like Circle/Arc, both of an Ellipse's radii are now driven by
    real DistanceConstraints (see the Ellipse class docstring) - PATCH
    `major_constraint_id`/`minor_constraint_id` via the ordinary
    `/constraints/{id}` endpoint instead."""

    construction: bool | None = None


class EllipseArcUpdate(BaseModel):
    """Update an ellipse arc's construction flag - mirrors EllipseUpdate.
    Neither radius here either, same reasoning; start/end angle aren't
    stored at all (see EllipseArc's own docstring) - drag the start/end
    Points directly to change the sweep."""

    construction: bool | None = None


class PolygonCreate(_NumberedCreate):
    """Create a regular Polygon from an existing center Point and an
    existing first-vertex Point (together fixing the circumradius and
    rotation), plus a side count - see the backend's
    `app.sketch.models.Sketch.add_polygon` docstring for what this creates.
    Unlike Arc/Ellipse there is no "computed point" alternative for the
    first vertex - the client always places/snaps it as a real Point
    first, exactly as it always has for the Polygon tool's own first tap."""

    center_point_id: str
    first_vertex_point_id: str
    sides: int = Field(ge=3)
    construction: bool = False
    # On-device feedback ("the 2 construction circles should be drawn and
    # visible to the user to dimension and use in the sketch") - see
    # `Sketch.add_polygon`'s own `reference_circles` doc comment.
    reference_circles: bool = False


class PolygonResponse(_NumberedResponse):
    type: Literal["polygon"] = "polygon"
    id: str
    center_point_id: str
    vertex_point_ids: list[str]
    line_ids: list[str]
    # One real construction Line per vertex (center to that vertex) - never
    # user-facing, same "always-on, auto-created" precedent as
    # EllipseResponse's own major_axis_line_id/minor_axis_line_id. See
    # `app.sketch.models.Polygon.radial_line_ids`'s own doc comment for why
    # these exist at all.
    radial_line_ids: list[str]
    radius: float
    sides: int
    construction: bool = False
    circumscribed_circle_id: str | None = None
    inscribed_circle_id: str | None = None
    # `radius`'s own backing DistanceConstraint id (`Sketch.add_polygon`'s
    # own doc comment) - CircleResponse.radius_constraint_id's Polygon-
    # shaped sibling, added alongside AI Modelling's dimension-driven-
    # sketches workstream. Same "confirm via PATCH .../constraints/{id}"
    # mechanism.
    radius_constraint_id: str
    # Every constraint the polygon (and its reference circles) own purely to hold
    # the regular shape: radius, equal-radius ties, central angles, the inscribed
    # tangency and the reference circles' own radius/cardinal pins. Anything else
    # touching the polygon is a user constraint the client must not bypass when
    # dragging.
    structural_constraint_ids: list[str] = []


class PolygonUpdate(BaseModel):
    """Update a polygon's construction flag - mirrors ArcUpdate/EllipseUpdate.
    There is no radius field here either: a polygon's radius is driven by
    its own DistanceConstraint (see Sketch.add_polygon), not edited
    directly."""

    construction: bool | None = None


class SlotCreate(_NumberedCreate):
    """Create a Slot from two existing centre Points and a radius - see the
    backend's `app.sketch.models.Sketch.add_slot` docstring for what this
    creates. Unlike Arc/Ellipse there is no "computed point" alternative
    for either centre - the client always places/snaps both as real Points
    first, exactly as it always has for the Slot tool's own first two
    taps."""

    center1_point_id: str
    center2_point_id: str
    radius: float = Field(gt=0)
    construction: bool = False


class SlotResponse(_NumberedResponse):
    type: Literal["slot"] = "slot"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    center1_point_id: str
    center2_point_id: str
    centerline_id: str
    arc1_id: str
    arc2_id: str
    line1_id: str
    line2_id: str
    a_point_id: str
    b_point_id: str
    c_point_id: str
    d_point_id: str
    radius: float
    construction: bool = False
    # `radius`'s own backing DistanceConstraint id - reuses arc1's own
    # `radius_constraint_id` (`Sketch.add_slot`'s own doc comment: the
    # slot's one real, independently-editable radius dimension, every other
    # radius tied to it via `equal_radius_constraint_ids`). CircleResponse.
    # radius_constraint_id's Slot-shaped sibling, added alongside AI
    # Modelling's dimension-driven-sketches workstream.
    radius_constraint_id: str
    # The construction chords across the end caps (a-b and c-d) that hold the slot's shape (plan
    # docs/bug-report-2026-12-03-sketch-dof-plan.md, 4d; see `Slot`). Part of the slot like
    # `centerline_id`. Added in 4d; an older backend sends neither.
    chord1_id: str
    chord2_id: str


class SlotUpdate(BaseModel):
    """Update a slot's construction flag - mirrors PolygonUpdate. There is
    no radius field here either: a slot's radius is driven by its own
    DistanceConstraint (see Sketch.add_slot), not edited directly."""

    construction: bool | None = None


class RectangleCreate(_NumberedCreate):
    """Create a Rectangle from four existing corner Points, in order
    (corner0 -> corner1 -> corner2 -> corner3 -> corner0) - see the
    backend's `app.sketch.models.Sketch.add_rectangle` docstring for what
    this creates. Unlike Arc/Ellipse/Slot there is no "computed point"
    alternative for any corner - the client always resolves/places all
    four as real Points first, exactly as it always has for the Rectangle
    tool's own corner taps."""

    corner_point_ids: list[str] = Field(min_length=4, max_length=4)
    axis_aligned: bool = True
    construction: bool = False


class RectangleResponse(_NumberedResponse):
    type: Literal["rectangle"] = "rectangle"
    id: str
    # The constraints that only hold this shape together (see `_structural_constraint_ids`);
    # anything else touching it is a user constraint a drag must honour.
    structural_constraint_ids: list[str] = []
    corner_point_ids: list[str]
    line_ids: list[str]
    axis_aligned: bool
    center_point_id: str | None = None
    diagonal_line_id: str | None = None
    diagonal2_line_id: str | None = None
    construction: bool = False


class RectangleUpdate(BaseModel):
    """Update a rectangle's construction flag - mirrors PolygonUpdate/
    SlotUpdate. There is no corner-position field here either: a
    rectangle's geometry is driven by its own Points/Lines/constraints
    (see Sketch.add_rectangle), not edited directly."""

    construction: bool | None = None


class SplineCreate(_NumberedCreate):
    """Create a spline through 2+ existing Points, in order - see the
    backend's `app.sketch.models.Spline` docstring for what this creates
    alongside the Spline itself (2 control-handle Points per segment, plus
    a `SplineTangentConstraint` per interior through-point). Unlike
    Circle/Arc/Ellipse, there is no existing-vs-computed-point choice
    here: every through-point must already exist (created via the
    ordinary `/points` endpoint first), mirroring how a Line chain's own
    Points are each placed individually before the Line connecting them is
    created."""

    through_point_ids: list[str]
    construction: bool = False

    @model_validator(mode="after")
    def check_point_count(self) -> "SplineCreate":
        if len(self.through_point_ids) < 2:
            raise ValueError("A spline needs at least 2 through-points")
        return self


class SplineResponse(_NumberedResponse):
    type: Literal["spline"] = "spline"
    id: str
    through_point_ids: list[str]
    control_point_ids: list[str]
    construction: bool = False
    is_reference: bool = False  # a helper made by a reference convert (bug report 2026-11-18 part C)


class SplineUpdate(BaseModel):
    """Update a spline's construction flag - mirrors ArcUpdate/CircleUpdate.
    There is no shape field here: a spline's shape is driven entirely by
    its through-points/control-handle Points' own positions and its
    SplineTangentConstraints, not edited directly."""

    construction: bool | None = None


def _check_text_content(content: str) -> str:
    if not content.strip():
        raise ValueError("Text content cannot be empty")
    if any(character != "\n" and unicodedata.category(character) in ("Cc", "Zl", "Zp") for character in content):
        raise ValueError("Text content cannot have control characters other than a line break")
    return content


def _check_text_font(font: str) -> str:
    if font not in FONT_ALLOWLIST:
        raise ValueError(f"Unknown font: {font!r}")
    return font


# The fields of a Text, and the values they may have.
# A new line starts at each "\n".
TextContent = Annotated[str, Field(min_length=1, max_length=500), AfterValidator(_check_text_content)]
TextFont = Annotated[str, AfterValidator(_check_text_font)]
# Millimetres: the height of a capital letter, the same in every font.
TextSize = Annotated[float, Field(ge=MIN_SIZE, le=MAX_SIZE)]
TextRotation = Annotated[float, Field(allow_inf_nan=False)]
# Which end of the text's box the anchor is at, and how its lines line up with each other.
TextAlign = Literal["left", "center", "right"]
# How high in the box the anchor is: the first line's baseline, the top of its capitals, half way up the box, or the last line's baseline.
TextVerticalAlign = Literal["baseline", "top", "middle", "bottom"]
# Extra room after each letter but the last, in % of the size.
TextLetterSpacing = Annotated[float, Field(ge=-50, le=500)]
# Times the font's own line height.
TextLineSpacing = Annotated[float, Field(ge=0.5, le=5)]
# The curves the text follows, each joined to the next: Lines, Arcs, Circles, Ellipses, EllipseArcs and Splines of the same sketch.
TextPathEntityIds = Annotated[list[str], Field(max_length=200)]


class TextCreate(_NumberedCreate):
    """Create a Text entity anchored to an existing Point - mirrors
    `SplineCreate`: unlike Circle/Arc/Ellipse's existing-vs-computed-point
    choice, the anchor Point must already exist (created via the ordinary
    `/points` endpoint first), since a Text entity has exactly one Point
    and no derived-from-radius placement to compute. `font` must be one
    of `app.sketch.text_fonts.FONT_ALLOWLIST`'s small backend-bundled set
    (see `app.sketch.models.TextEntity`'s own docstring for why).

    `mirrored` reverses the finished block left to right about the anchor, before `rotation_degrees` turns it; `align` means what it does
    without it. The router also refuses `bold` / `italic` where the font has no such cut, and characters no font has. The latter
    not with a `number`, which an undo sends: it brings back a text from a file, characters and all.

    With `path_entity_ids` the text follows those curves, from the first to the last (one alone: a Line or a Spline from its start to its
    end, any other clockwise). It is where they come nearest to the anchor, `align` says which end of it is there, and `rotation_degrees` is
    not used. `path_reversed`: the other way along, and so on the other side. `path_spread`: the letters evenly over the whole of it. The
    router refuses curves that are not joined, and with curves also `mirrored` and a line break."""

    content: TextContent
    anchor_point_id: str
    font: TextFont = DEFAULT_FONT
    size: TextSize = 10.0
    rotation_degrees: TextRotation = 0.0
    construction: bool = False
    bold: bool = False
    italic: bool = False
    align: TextAlign = "left"
    vertical_align: TextVerticalAlign = "baseline"
    letter_spacing: TextLetterSpacing = 0.0
    line_spacing: TextLineSpacing = 1.0
    mirrored: bool = False
    path_entity_ids: TextPathEntityIds = []
    path_reversed: bool = False
    path_spread: bool = False


class TextResponse(_NumberedResponse):
    """The fields are `TextCreate`'s."""

    type: Literal["text"] = "text"
    id: str
    content: str
    font: str
    size: float
    anchor_point_id: str
    rotation_degrees: float = 0.0
    construction: bool = False
    bold: bool = False
    italic: bool = False
    align: str = "left"
    vertical_align: str = "baseline"
    letter_spacing: float = 0.0
    line_spacing: float = 1.0
    mirrored: bool = False
    path_entity_ids: list[str] = []
    path_reversed: bool = False
    path_spread: bool = False


class TextUpdate(BaseModel):
    """Update any of a Text entity's own directly-editable fields -
    mirrors EllipseUpdate/SplineUpdate's "construction flag, plus
    whatever fields have no backing solver constraint of their own"
    shape. Every field here is a plain direct edit (see TextEntity's own
    docstring: none is solver-tracked) - omitted fields are left unchanged."""

    content: TextContent | None = None
    font: TextFont | None = None
    size: TextSize | None = None
    rotation_degrees: TextRotation | None = None
    construction: bool | None = None
    bold: bool | None = None
    italic: bool | None = None
    align: TextAlign | None = None
    vertical_align: TextVerticalAlign | None = None
    letter_spacing: TextLetterSpacing | None = None
    line_spacing: TextLineSpacing | None = None
    mirrored: bool | None = None
    path_entity_ids: TextPathEntityIds | None = None
    path_reversed: bool | None = None
    path_spread: bool | None = None


class TextFontResponse(BaseModel):
    """`bold` / `italic`: whether the font has that cut. One with both has the two together."""

    name: str
    group: Literal["simple", "technical", "decorative"]
    bold: bool
    italic: bool


class TextContourResponse(BaseModel):
    """One closed boundary (`outer`) plus its own inner holes
    (`holes`, e.g. the counter in "o"/"e"/"a"/"g") - both as sketch-local
    `(x, y)` polylines, already positioned/rotated per the owning Text
    entity's own anchor Point and `rotation_degrees` (the client draws
    these directly with its existing sketch-space rendering, no extra
    transform needed). Each polyline is closed but does not repeat its
    first point."""

    outer: list[tuple[float, float]]
    holes: list[list[tuple[float, float]]] = []


class TextPathPlaceResponse(BaseModel):
    """A place on the curve a text follows, and the curve it is on."""

    entity_id: str
    x: float
    y: float


class TextPreviewResponse(BaseModel):
    """A Text entity's full tessellated outline - one `TextContourResponse`
    per separate piece of a letter, or of letters that overlap (see `app.sketch.profile._text_profile`) - for client
    rendering only (see the Text tool's own scoping notes: no font-outline
    renderer belongs in Flutter, so the client fetches/caches/draws this
    real server-tessellated outline instead of approximating one).

    `box`: the corners of the block of text, placed and turned: bottom left, bottom right, top right, top left as the text reads (a mirrored
    text's "left" is on the right). As wide as the longest line, from the last line's baseline to the top of the first line's capitals.
    Null for a text that follows a curve.

    `path_place`: for such a text, where on the curve it is: the place nearest to its anchor. A client can put the anchor there."""

    contours: list[TextContourResponse]
    box: list[tuple[float, float]] | None
    path_place: TextPathPlaceResponse | None = None


SketchEntityResponse = Union[
    LineResponse, CircleResponse, ArcResponse, EllipseResponse, SplineResponse, TextResponse
]


class ProfileResponse(BaseModel):
    point_ids: list[str]
    line_ids: list[str]
    # C1: this profile's holes (nested closed loops), each itself a
    # ProfileResponse. Empty for a simple profile with no holes; only ever
    # one level deep (see ProfileStatus.INVALID_NESTING).
    inner_loops: list["ProfileResponse"] = []
    # The pieces of a Text standing in this profile's holes (the middle of an "o" cut in a plate). They come with it: not to be offered
    # as profiles to pick.
    islands: list["ProfileResponse"] = []
    # Bug fix: a Text-contour loop (`app.sketch.profile._text_profile`) has
    # no real Points to read `point_ids` from - its own tessellated (x, y)
    # polygon (`Profile.text_vertices`, already placed in sketch-local space)
    # was never round-tripped to the client at all, so the client's own
    # profile-detection/fill logic had no way to tell a Text loop apart from
    # a genuinely degenerate one (both showed up as `point_ids: []`) and
    # silently dropped every Text loop from the "ready to extrude" fill
    # overlay - see `sketch_canvas.dart`'s `_paintClosedProfileFill`/
    # `_addLoopBoundary`. `None` for every non-Text profile, same
    # None-means-"not a Text loop" convention `Profile.text_vertices` itself
    # already uses.
    text_vertices: list[tuple[float, float]] | None = None


class ProfileDetectionResponse(BaseModel):
    status: ProfileStatus
    detail: str
    profile: ProfileResponse | None = None
    branch_point_ids: list[str] = []
    loops: list[ProfileResponse] = []
    # True when the Sketch has no closed profile but exactly one open chain (`detect_open_chain` -> SINGLE_CHAIN): what a thin
    # Revolve can use (Flutter-testing feedback 2026-11-11, item 5). Always false while a closed profile exists.
    open_chain: bool = False
    # True when there is a closed profile and at least one open chain, which a thin Extrude, Sweep or Revolve then leaves out.
    open_chain_ignored: bool = False


class DistanceConstraintCreate(_NumberedCreate):
    # `type` defaults to "distance" (rather than being required) so existing
    # clients/tests that predate Stage 12 and never sent a `type` field keep
    # working unmodified - Pydantic's smart-mode union resolution (no
    # explicit `discriminator=`) falls back to this default when `type` is
    # absent from the request body. The three new constraint types below
    # have no sensible default (Vertical/Horizontal share an identical
    # `line_id`-only shape, so a `type` value is the only thing that tells
    # them apart) and so require it.
    type: Literal["distance"] = "distance"
    point_a_id: str
    point_b_id: str
    distance: float
    # "linear" (default) is plain Euclidean distance; "horizontal"/"vertical"
    # pin only the X/Y separation, leaving the other axis free. Optional
    # with a default so pre-Prompt-B clients/tests that never send this
    # field keep working unmodified.
    orientation: Literal["linear", "horizontal", "vertical"] = "linear"
    # See DistanceConstraint.provisional (constraints.py) for the full
    # rationale. Defaults False so ordinary user-created dimensions (the
    # vast majority of calls to this endpoint) behave exactly as before;
    # only the shape tools' own size-defining calls set this True.
    provisional: bool = False


class VerticalConstraintCreate(_NumberedCreate):
    type: Literal["vertical"]
    line_id: str


class HorizontalConstraintCreate(_NumberedCreate):
    type: Literal["horizontal"]
    line_id: str


class AngleConstraintCreate(_NumberedCreate):
    type: Literal["angle"]
    line1_id: str
    line2_id: str
    angle_degrees: float
    # Which of the four angles at the vertex (`AngleConstraint.quadrant`); omitted keeps the nearest-to-the-current-shape rule.
    quadrant: int | None = Field(default=None, ge=0, le=3)


class CoincidentConstraintCreate(_NumberedCreate):
    type: Literal["coincident"]
    point_a_id: str
    point_b_id: str


class ParallelConstraintCreate(_NumberedCreate):
    type: Literal["parallel"]
    line1_id: str
    line2_id: str


class PerpendicularConstraintCreate(_NumberedCreate):
    type: Literal["perpendicular"]
    line1_id: str
    line2_id: str


class EqualLengthConstraintCreate(_NumberedCreate):
    type: Literal["equal_length"]
    line1_id: str
    line2_id: str


class CollinearConstraintCreate(_NumberedCreate):
    type: Literal["collinear"]
    line1_id: str
    line2_id: str


class LineDistanceConstraintCreate(_NumberedCreate):
    type: Literal["line_distance"]
    line1_id: str
    line2_id: str
    distance: float


class PointLineDistanceConstraintCreate(_NumberedCreate):
    type: Literal["point_line_distance"]
    point_id: str
    line_id: str
    distance: float


class AtMidpointConstraintCreate(_NumberedCreate):
    type: Literal["at_midpoint"]
    point_id: str
    line_id: str


class TangentConstraintCreate(_NumberedCreate):
    type: Literal["tangent"]
    circle_or_arc_id: str
    line_id: str


class ConcentricConstraintCreate(_NumberedCreate):
    type: Literal["concentric"]
    entity1_id: str
    entity2_id: str


class CurveTangentConstraintCreate(_NumberedCreate):
    """Two Arcs meeting smoothly at a shared endpoint Point - see
    app.sketch.constraints.CurveTangentConstraint's own docstring for why
    this only ever takes two Arcs (never a Circle, which has no endpoint to
    share) and why TangentConstraintCreate's own circle_or_arc_id/line_id
    shape doesn't apply here."""

    type: Literal["curve_tangent"]
    entity1_id: str
    entity2_id: str
    shared_point_id: str


class EqualRadiusConstraintCreate(_NumberedCreate):
    type: Literal["equal_radius"]
    entity1_id: str
    entity2_id: str
    radius2_point_id: str | None = None


class EqualRadiusPointsConstraintCreate(_NumberedCreate):
    """The raw-Point counterpart to EqualRadiusConstraintCreate, for callers
    with no Circle/Arc entity id to pass - see
    Sketch.add_equal_radius_constraint_from_points."""

    type: Literal["equal_radius_points"]
    center1_point_id: str
    radius1_point_id: str
    center2_point_id: str
    radius2_point_id: str


class PointOnLineConstraintCreate(_NumberedCreate):
    """The "Line" half of the sketcher's "point coincident to line/curve"
    context-menu feature - see Sketch.add_point_on_line_constraint."""

    type: Literal["point_on_line"]
    point_id: str
    line_id: str


class PointOnCircleConstraintCreate(_NumberedCreate):
    """The curved-entity half of "point coincident to line/curve" - see
    Sketch.add_point_on_circle_constraint. Circle/Arc only (see that
    method's own doc comment for why Ellipse/Spline are out of scope)."""

    type: Literal["point_on_circle"]
    point_id: str
    circle_or_arc_id: str


class PointOnEllipseConstraintCreate(_NumberedCreate):
    """The ellipse half of "point coincident to line/curve" - see
    Sketch.add_point_on_ellipse_constraint (Trammel of Archimedes
    construction; spline remains out of scope, see that method's own doc
    comment)."""

    type: Literal["point_on_ellipse"]
    point_id: str
    ellipse_id: str


class ArcLengthConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: an Arc's length (see `ArcLengthConstraint`)."""

    type: Literal["arc_length"]
    arc_id: str
    length: float


class HorizontalAngleConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: a Line's angle to the horizontal (see `HorizontalAngleConstraint`)."""

    type: Literal["horizontal_angle"]
    line_id: str
    angle_degrees: float
    quadrant: int | None = Field(default=None, ge=0, le=3)


class PointAngleConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: the angle at a vertex Point between the rays to two others (see `PointAngleConstraint`)."""

    type: Literal["point_angle"]
    vertex_point_id: str
    point1_id: str
    point2_id: str
    angle_degrees: float
    quadrant: int | None = Field(default=None, ge=0, le=3)


class PointCircleDistanceConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: the nearest or farthest distance from a Point to a Circle or Arc."""

    type: Literal["point_circle_distance"]
    point_id: str
    circle_or_arc_id: str
    distance: float
    side: Literal["min", "max"] = "min"


class CircleCircleDistanceConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: the gap ("min") or overall size ("max") of two Circles / Arcs along their centre line."""

    type: Literal["circle_distance"]
    entity1_id: str
    entity2_id: str
    distance: float
    side: Literal["min", "max"] = "min"


class LineCircleDistanceConstraintCreate(_NumberedCreate):
    """Bug report 2026-11-18 part D: from a Line to a Circle's / Arc's tangent side ("min") or far side ("max")."""

    type: Literal["line_circle_distance"]
    line_id: str
    circle_or_arc_id: str
    distance: float
    side: Literal["min", "max"] = "min"


class FixedConstraintCreate(_NumberedCreate):
    """The sketcher's "Fix" constraint - deployable to any entity, not just
    a Point (see Sketch.add_fixed_constraint, which resolves entity_id to
    every Point that defines it)."""

    type: Literal["fixed"]
    entity_id: str


ConstraintCreate = Union[
    DistanceConstraintCreate,
    VerticalConstraintCreate,
    HorizontalConstraintCreate,
    AngleConstraintCreate,
    CoincidentConstraintCreate,
    ConcentricConstraintCreate,
    CurveTangentConstraintCreate,
    ParallelConstraintCreate,
    PerpendicularConstraintCreate,
    EqualLengthConstraintCreate,
    CollinearConstraintCreate,
    LineDistanceConstraintCreate,
    PointLineDistanceConstraintCreate,
    AtMidpointConstraintCreate,
    TangentConstraintCreate,
    EqualRadiusConstraintCreate,
    EqualRadiusPointsConstraintCreate,
    PointOnLineConstraintCreate,
    PointOnCircleConstraintCreate,
    PointOnEllipseConstraintCreate,
    FixedConstraintCreate,
    ArcLengthConstraintCreate,
    HorizontalAngleConstraintCreate,
    PointAngleConstraintCreate,
    PointCircleDistanceConstraintCreate,
    CircleCircleDistanceConstraintCreate,
    LineCircleDistanceConstraintCreate,
]


class _ConstraintResponseBase(_NumberedResponse):
    """What every constraint response carries beyond its own fields: the saved dimension-label placement, if the user moved the label
    (see `Sketch.label_placements`). Null for a constraint with no saved placement, which a client draws in its default place."""

    # The saved label record: the placement numbers (offset / along / angle / leg / radius) and, when the user chose how to read the dimension, `show`
    # ("radius" / "diameter" / "semi" / "full"). Null when there is neither.
    label: dict[str, float | str] | None = None


class LabelPlacementUpdate(BaseModel):
    """`PUT .../constraints/{id}/label`: where a dimension's label sits, in sketch units (camera-independent). Known keys only, finite numbers;
    which keys apply depends on the dimension (offset/along for the linear kinds, angle/leg for radius and diameter, radius/along for an angle)."""

    model_config = ConfigDict(extra="forbid")

    offset: float | None = Field(default=None, allow_inf_nan=False)
    along: float | None = Field(default=None, allow_inf_nan=False)
    angle: float | None = Field(default=None, allow_inf_nan=False)
    leg: float | None = Field(default=None, allow_inf_nan=False)
    radius: float | None = Field(default=None, allow_inf_nan=False)
    # Parity follow-ups F4 (decision 10): how the dimension is read. "radius" / "diameter" for a circle or arc size, "semi" / "full" for an ellipse axis. The
    # stored value never changes with it. May be sent alone (a toggle with no moved label).
    show: Literal["radius", "diameter", "semi", "full"] | None = None

    @model_validator(mode="after")
    def check_not_empty(self) -> "LabelPlacementUpdate":
        if not self.model_dump(exclude_none=True):
            raise ValueError("Provide at least one of 'offset', 'along', 'angle', 'leg', 'radius', 'show'")
        return self


class DistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["distance"] = "distance"
    id: str
    point_a_id: str
    point_b_id: str
    distance: float
    orientation: Literal["linear", "horizontal", "vertical"] = "linear"
    provisional: bool = False


class VerticalConstraintResponse(_ConstraintResponseBase):
    type: Literal["vertical"] = "vertical"
    id: str
    line_id: str
    point_a_id: str
    point_b_id: str


class HorizontalConstraintResponse(_ConstraintResponseBase):
    type: Literal["horizontal"] = "horizontal"
    id: str
    line_id: str
    point_a_id: str
    point_b_id: str


class AngleConstraintResponse(_ConstraintResponseBase):
    type: Literal["angle"] = "angle"
    id: str
    line1_id: str
    line2_id: str
    angle_degrees: float
    quadrant: int | None = None


class CoincidentConstraintResponse(_ConstraintResponseBase):
    type: Literal["coincident"] = "coincident"
    id: str
    point_a_id: str
    point_b_id: str


class ParallelConstraintResponse(_ConstraintResponseBase):
    type: Literal["parallel"] = "parallel"
    id: str
    line1_id: str
    line2_id: str


class PerpendicularConstraintResponse(_ConstraintResponseBase):
    type: Literal["perpendicular"] = "perpendicular"
    id: str
    line1_id: str
    line2_id: str


class EqualLengthConstraintResponse(_ConstraintResponseBase):
    type: Literal["equal_length"] = "equal_length"
    id: str
    line1_id: str
    line2_id: str


class CollinearConstraintResponse(_ConstraintResponseBase):
    type: Literal["collinear"] = "collinear"
    id: str
    line1_id: str
    line2_id: str


class LineDistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["line_distance"] = "line_distance"
    id: str
    line1_id: str
    line2_id: str
    distance: float


class PointLineDistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_line_distance"] = "point_line_distance"
    id: str
    point_id: str
    line_id: str
    distance: float


class AtMidpointConstraintResponse(_ConstraintResponseBase):
    type: Literal["at_midpoint"] = "at_midpoint"
    id: str
    point_id: str
    line_id: str


class SplineTangentConstraintResponse(_ConstraintResponseBase):
    type: Literal["spline_tangent"] = "spline_tangent"
    id: str
    spline_id: str
    segment_a_p0: str
    segment_a_p1: str
    segment_a_p2: str
    segment_a_p3: str
    segment_b_p0: str
    segment_b_p1: str
    segment_b_p2: str
    segment_b_p3: str


class TangentConstraintResponse(_ConstraintResponseBase):
    type: Literal["tangent"] = "tangent"
    id: str
    center_point_id: str
    radius_point_id: str
    line_id: str


class ConcentricConstraintResponse(_ConstraintResponseBase):
    type: Literal["concentric"] = "concentric"
    id: str
    entity1_id: str
    entity2_id: str
    center1_point_id: str
    center2_point_id: str


class CurveTangentConstraintResponse(_ConstraintResponseBase):
    type: Literal["curve_tangent"] = "curve_tangent"
    id: str
    entity1_id: str
    entity2_id: str
    center1_point_id: str
    center2_point_id: str
    shared_point_id: str


class EqualRadiusConstraintResponse(_ConstraintResponseBase):
    type: Literal["equal_radius"] = "equal_radius"
    id: str
    center1_point_id: str
    radius1_point_id: str
    center2_point_id: str
    radius2_point_id: str


class PointOnLineConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_on_line"] = "point_on_line"
    id: str
    point_id: str
    line_id: str


class PointOnCircleConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_on_circle"] = "point_on_circle"
    id: str
    point_id: str
    circle_or_arc_id: str
    # Captured at creation time, same as TangentConstraintResponse's own
    # center_point_id/radius_point_id - lets a client (e.g. the Dart local
    # solver port) dispatch this constraint directly without a second
    # lookup back to the Circle/Arc entity.
    center_point_id: str
    radius_point_id: str


class PointOnEllipseConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_on_ellipse"] = "point_on_ellipse"
    id: str
    point_id: str
    ellipse_id: str
    # Captured at creation time, same rationale as
    # PointOnCircleConstraintResponse's own center_point_id/radius_point_id
    # - lets the client (e.g. the Dart local-solver port) rebuild the
    # Trammel of Archimedes construction directly, no second lookup back to
    # the Ellipse entity needed.
    center_point_id: str
    major_point_id: str
    minor_point_id: str


class FixedConstraintResponse(_ConstraintResponseBase):
    type: Literal["fixed"] = "fixed"
    id: str
    # Every Point this Fix actually covers - not the single `entity_id` the
    # client passed to create it (a Line's own 2 endpoints, a Circle's
    # centre + radius + cardinal Points, etc. - see
    # Sketch.add_fixed_constraint). The client needs the resolved list to
    # know which Points to exclude from drag targeting/show locked.
    point_ids: list[str]


class ArcLengthConstraintResponse(_ConstraintResponseBase):
    type: Literal["arc_length"] = "arc_length"
    id: str
    arc_id: str
    # Captured at creation, so a client can draw and model it without looking the Arc up.
    center_point_id: str
    start_point_id: str
    end_point_id: str
    length: float


class HorizontalAngleConstraintResponse(_ConstraintResponseBase):
    type: Literal["horizontal_angle"] = "horizontal_angle"
    id: str
    line_id: str
    line_start_id: str
    line_end_id: str
    angle_degrees: float
    quadrant: int | None = None


class PointAngleConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_angle"] = "point_angle"
    id: str
    vertex_point_id: str
    point1_id: str
    point2_id: str
    angle_degrees: float
    quadrant: int | None = None


class PointCircleDistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["point_circle_distance"] = "point_circle_distance"
    id: str
    point_id: str
    circle_or_arc_id: str
    center_point_id: str
    radius_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"


class CircleCircleDistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["circle_distance"] = "circle_distance"
    id: str
    entity1_id: str
    center1_point_id: str
    radius1_point_id: str
    entity2_id: str
    center2_point_id: str
    radius2_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"


class LineCircleDistanceConstraintResponse(_ConstraintResponseBase):
    type: Literal["line_circle_distance"] = "line_circle_distance"
    id: str
    line_id: str
    line_start_id: str
    line_end_id: str
    circle_or_arc_id: str
    center_point_id: str
    radius_point_id: str
    distance: float
    side: Literal["min", "max"] = "min"


ConstraintResponse = Union[
    DistanceConstraintResponse,
    VerticalConstraintResponse,
    HorizontalConstraintResponse,
    AngleConstraintResponse,
    CoincidentConstraintResponse,
    ConcentricConstraintResponse,
    CurveTangentConstraintResponse,
    ParallelConstraintResponse,
    PerpendicularConstraintResponse,
    EqualLengthConstraintResponse,
    CollinearConstraintResponse,
    LineDistanceConstraintResponse,
    PointLineDistanceConstraintResponse,
    AtMidpointConstraintResponse,
    SplineTangentConstraintResponse,
    TangentConstraintResponse,
    EqualRadiusConstraintResponse,
    PointOnLineConstraintResponse,
    PointOnCircleConstraintResponse,
    PointOnEllipseConstraintResponse,
    FixedConstraintResponse,
    ArcLengthConstraintResponse,
    HorizontalAngleConstraintResponse,
    PointAngleConstraintResponse,
    PointCircleDistanceConstraintResponse,
    CircleCircleDistanceConstraintResponse,
    LineCircleDistanceConstraintResponse,
]


class ConstraintValueUpdate(BaseModel):
    """Updates a DistanceConstraint's `distance` or an AngleConstraint's
    `angle_degrees`. Vertical/Horizontal constraints have no numeric value
    and reject this with a 422 (see router.update_constraint_value)."""

    value: float
    # Angle only: which of the four angles at the vertex the value now is (`AngleConstraint.quadrant`). Omitted keeps the saved one.
    quadrant: int | None = Field(default=None, ge=0, le=3)


class SolveResultResponse(BaseModel):
    """A solve's outcome (`solver.SolveResult`). Freedom (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1c): `dof` is the
    exact count of the sketch's degrees of freedom with only its structural pins (origin, external references, Fixed points; never
    this request's drag anchors) unless `dof_is_lower_bound`, when the truth is at least `dof`. `free_point_ids` names every Point that
    can still move: an entity is fully defined when none of its defining Points is in it. It is null when the request opted out
    (`SolveRequest.freedom` false; keep the last answer) and every unpinned Point when the solve did not converge. Both fields are
    additive: a client that ignores them keeps working."""

    converged: bool
    dof: int
    result_code: int
    blamed_constraint_ids: list[str]
    solver_reported_failed_constraint_ids: list[str]
    detail: str
    dof_is_lower_bound: bool = False
    free_point_ids: list[str] | None = None


class SolveRequest(BaseModel):
    """Optional body for POST .../solve. `anchor_point_ids` are pinned for
    this one solve exactly like the sketch's own origin already is (see
    `solver.solve_sketch`'s doc comment) - drag-solve semantics: a Point the
    client just dragged (or, for a dragged Line, both its endpoints) stays
    at exactly the position it was dropped at, and the rest of the sketch
    settles around it, instead of every Point (including the one the user
    was just holding) being equally free to move. Never persisted - each
    solve call is independent, and omitting the body entirely (as every
    caller did before this field existed) is equivalent to an empty list.

    `point_updates` is the drag drop's *wish*: positions written to the
    sketch (all-or-nothing, as one atomic step) before the solve runs, so
    "sync every point the client moved, then solve" is one request instead
    of one PATCH per point plus the solve. The sketch origin cannot be
    placed (same rule as PATCH .../points/{id}).

    `freedom` (default true): analyse the sketch's freedom after a converged solve (exact `dof`, `free_point_ids`; see
    `SolveResultResponse`). It costs a few extra solves, so the throttled mid-drag solve sends false and keeps its last answer. Do
    not key it on anchors: a drag's end also sends anchors and must refresh the colours."""

    anchor_point_ids: list[str] = []
    point_updates: list[PointPlacement] = []
    freedom: bool = True


class SketchStateResponse(BaseModel):
    """Bundles the solve result with every Point/Constraint and the current
    profile detection - the common "just finished a mutation" case (Phase 0
    round-trip reduction) that would otherwise be a `solve` + `listPoints` +
    `listConstraints` + `getProfile` sequence of separate round trips.
    Returned by POST .../solve-and-refresh; each field's shape is identical
    to that separate endpoint's own response - this is response bundling
    only, no new solver behaviour."""

    solve: SolveResultResponse
    points: list[PointResponse]
    constraints: list[ConstraintResponse]
    profile: ProfileDetectionResponse
    # DIDSA-VR plan, phase 3: the persistent reference (driven) dimensions with their current values. Additive: an older client ignores it.
    reference_dimensions: list[ReferenceDimensionResponse] = []
    # Bug report 2026-12-16 W1: the linked offset groups, each one dimension. Additive: an older client ignores it.
    offset_groups: list[OffsetGroupResponse] = []


# --- Sketcher-roadmap Phase 7: 2D Pattern/Mirror ---------------------------


class SketchPatternDirectionSchema(BaseModel):
    """Mirrors `app.sketch.models.SketchPatternDirection`'s own "exactly one
    of two" shape - `line_id` (an existing Line in this same Sketch) or
    `fixed_axis` ("x"/"y")."""

    line_id: str | None = None
    fixed_axis: Literal["x", "y"] | None = None

    @model_validator(mode="after")
    def check_exactly_one(self) -> "SketchPatternDirectionSchema":
        if (self.line_id is None) == (self.fixed_axis is None):
            raise ValueError("Provide exactly one of 'line_id' or 'fixed_axis'")
        return self


class SketchPatternInstanceCreate(BaseModel):
    """On-device feedback ("allow pattern in two directions, check body
    pattern tool for UX"): `direction_2`/`count_2`/`spacing_2`/`reverse_2`
    mirror `app.document.schemas` `PatternFeatureCreate`'s own optional
    second-direction shape - `direction_1`/`count_1`/`spacing_1` required,
    `direction_2` required only once `count_2 > 1` (validated by `Sketch.
    add_pattern_instance`, not here - same "router/model split" convention
    every other cross-field Pattern/Mirror validation in this codebase
    already uses)."""

    source_entity_ids: list[str]
    direction_1: SketchPatternDirectionSchema
    count_1: int
    spacing_1: float
    reverse_1: bool = False
    direction_2: SketchPatternDirectionSchema | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False


class SketchPatternInstanceUpdate(BaseModel):
    """PATCH semantics: every field is optional and, when omitted, leaves
    the instance's current value unchanged - mirrors `LineUpdate`/
    `CircleUpdate`'s own convention. `clear_direction_2` is the explicit
    "unset direction_2 entirely" signal (mirrors `Sketch.update_pattern_
    instance`'s own omitted-vs-explicitly-cleared split, the same
    convention `PatternFeatureUpdate.skip_indices` already established for
    a field `None` alone can't disambiguate)."""

    source_entity_ids: list[str] | None = None
    direction_1: SketchPatternDirectionSchema | None = None
    count_1: int | None = None
    spacing_1: float | None = None
    reverse_1: bool | None = None
    direction_2: SketchPatternDirectionSchema | None = None
    clear_direction_2: bool = False
    count_2: int | None = None
    spacing_2: float | None = None
    reverse_2: bool | None = None


class SketchPatternInstanceResponse(BaseModel):
    id: str
    source_entity_ids: list[str]
    direction_1: SketchPatternDirectionSchema
    count_1: int
    spacing_1: float
    reverse_1: bool = False
    direction_2: SketchPatternDirectionSchema | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False


class SketchMirrorInstanceCreate(BaseModel):
    source_entity_ids: list[str]
    mirror_line_id: str


class SketchMirrorInstanceUpdate(BaseModel):
    source_entity_ids: list[str] | None = None
    mirror_line_id: str | None = None


class SketchMirrorInstanceResponse(BaseModel):
    id: str
    source_entity_ids: list[str]
    mirror_line_id: str


class DeletePatternMirrorInstanceResponse(BaseModel):
    """The shared response shape for `DELETE .../pattern-instances/{id}` and
    `.../mirror-instances/{id}` - unlike `DeleteEntityResponse`, there is
    never anything to prune: an instance owns no real Points/entities of
    its own (see `SketchPatternInstance`'s own docstring - its derived
    geometry is always transient, never persisted), so deleting one is
    always a plain, no-side-effect removal."""

    id: str
