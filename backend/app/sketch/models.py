import math
import uuid
from abc import ABC, abstractmethod
from collections.abc import Iterable
from dataclasses import dataclass, field, fields, replace
from enum import Enum
from typing import Literal

from app.sketch.constraints import (
    AngleConstraint,
    AtMidpointConstraint,
    CoincidentConstraint,
    CollinearConstraint,
    ConcentricConstraint,
    ArcLengthConstraint,
    Constraint,
    HorizontalAngleConstraint,
    PointAngleConstraint,
    PointCircleDistanceConstraint,
    CircleCircleDistanceConstraint,
    LineCircleDistanceConstraint,
    CurveTangentConstraint,
    DistanceConstraint,
    EqualLengthConstraint,
    EqualRadiusConstraint,
    FixedConstraint,
    HorizontalConstraint,
    LineDistanceConstraint,
    ParallelConstraint,
    PerpendicularConstraint,
    PointLineDistanceConstraint,
    PointOnCircleConstraint,
    PointOnEllipseConstraint,
    PointOnLineConstraint,
    SplineTangentConstraint,
    TangentConstraint,
    VerticalConstraint,
)
from app.sketch.intersections import (
    arc_vs_arc,
    circle_vs_arc,
    circle_vs_circle,
    line_vs_arc,
    line_vs_circle,
    line_vs_ellipse,
    line_vs_line,
    line_vs_segment,
)
from app.sketch import numbering as _numbering
from app.sketch.reference_signature import LineageOrigin, ReferenceDecision, ShapeSignature


class Plane(str, Enum):
    """The three fixed reference planes a Sketch can live on, all through
    the origin. Arbitrary/custom planes are explicitly deferred."""

    XY = "XY"
    XZ = "XZ"
    YZ = "YZ"


@dataclass
class Point:
    """An (x, y) coordinate in a Sketch's local 2D space, with its own id.

    Points are shared explicitly: two Lines reference the same Point only
    when deliberately created with that Point's id. There is no
    coordinate-matching or auto-merge of coincident Points.
    """

    id: str
    x: float
    y: float


@dataclass(frozen=True)
class ExternalVertexReference:
    """Sketcher-roadmap Phase 4.3 v1: names a Body vertex from *outside*
    this Sketch entirely - `body_id` plus a plain OCCT `topexp.MapShapes`
    vertex index, the same 0-based scheme `app.document.models.SubShapeRef`
    already uses for `SubShapeType.VERTEX`.

    Deliberately a small, sketch-layer-only value type rather than importing
    `SubShapeRef` itself - the sketch layer never depends on the document
    layer anywhere in this codebase (the reverse is true throughout: e.g.
    `app.document.create_plane` imports `app.sketch.models`, never the other
    way around), so the document layer converts to/from this type at its
    own API boundary (`app.document.router`'s external-reference endpoint)
    instead of this module reaching upward for a document-layer type.

    See `Sketch.external_references`'s own doc comment for how a Point
    carrying one of these is created and kept in sync.
    """

    body_id: str
    vertex_index: int
    # Reference-identity overhaul (docs/reference-identity-design.md): the geometric signature captured when this reference was made (or last
    # confirmed healthy) and, when OCCT history could say, where the vertex originally came from. Both are `compare=False` so the
    # re-pick-idempotent `add_or_reuse_external_vertex_reference` still matches on (body_id, vertex_index) alone, and both default to None so a
    # reference made before they existed (or in a bare test) behaves exactly as it always did until its first refresh adopts a signature.
    signature: ShapeSignature | None = field(default=None, compare=False)
    lineage: LineageOrigin | None = field(default=None, compare=False)
    # What `vertex_index` indexes: "vertex" (the original meaning: a Body vertex the Point sits on) or "circle_centre" (the index of a CIRCULAR Body edge; the
    # Point sits at that circle's centre, and the Circle / Arc built on it follows its position and radius - see `refresh_external_references`). Part of the
    # reference's identity (compare=True): the same index means different things for the two kinds.
    kind: str = "vertex"
    # A "circle_centre" reference only: the id of the Circle that is the converted copy of the edge (made by `convert_body_edge`), the one Circle on
    # this centre that takes the edge's radius when the edge is resized upstream. Any other Circle drawn on the centre is the user's own and keeps its
    # size (bug report 2026-12-03, "Sketch circle lost diameter"). None for a vertex reference or a centre with no converted Circle (an Arc's).
    # compare=False, like signature: re-picking the same edge must still reuse the reference.
    copy_circle_id: str | None = field(default=None, compare=False)


EXTERNAL_CURVE_SOURCES = ("body_edge", "sketch_entity")


@dataclass(frozen=True)
class ExternalCurveReference:
    """Convert Entities, real projection (bug report 2026-11-18, plan part C): what a projected copy in this Sketch was made from, so it follows its source.
    Kept in `Sketch.external_curves`, keyed by the id of the entity it made (for a projected Point, the Point's id).

    Two sources:

    * `"body_edge"`: Body edge `edge_index` of `body_id` (plus its signature and, when OCCT history could say, its lineage, as for a vertex reference), for
      an edge that is not in the Sketch's plane (an angled circle becomes an ellipse arc, a free-form edge a spline). The copy's end Points are still
      ordinary live vertex references; this pins and moves the rest of its shape (an ellipse's centre and axis tips, a spline's inner points and handles).
    * `"sketch_entity"`: entity (or loose Point) `source_entity_id` of the Sketch of SketchFeature `source_sketch_feature_id`, which must come earlier in the
      Part's feature list. A pattern / mirror instance's copy is named by its expanded id (`Sketch.expand_pattern_and_mirror_instances`).

    `made_kind` is the kind of entity made (`app.sketch.projection.KINDS`): a refresh that projects the source to another kind cannot reshape the copy, so
    it reports it lost (`shape_changed`). `piece` picks one of several entities a source made (a closed free-form curve is split into two Splines).
    `sampled_segments` is the segment count of a Spline that was sampled (0 when its points are the projected poles), so a refresh keeps the copy's
    Points. Every Point of the copy that is not a vertex reference is pinned by a FixedConstraint where it was put; a refresh moves them.

    A sibling of `ExternalVertexReference`, not a third `kind` of it: that type is keyed by ONE Point and every reader treats a kind it does not know as a
    vertex (the measurer, confirm and reattach routes, the status list, the dependency graph); this one names a curve and a set of Points, and a
    sketch-entity source has no body, index or signature at all."""

    source: str
    made_kind: str
    body_id: str = ""
    edge_index: int = -1
    source_sketch_feature_id: str = ""
    source_entity_id: str = ""
    piece: int = 0
    sampled_segments: int = 0
    signature: ShapeSignature | None = field(default=None, compare=False)
    lineage: LineageOrigin | None = field(default=None, compare=False)


# Bug report 2026-11-18 part D adds "arc_length" (one arc) and "horizontal_angle" (one line: its angle to the horizontal, 0-180),
# "point_angle" (three points, the vertex first: the angle at it, 0-180), "min_distance" / "max_distance" (a point and a circle or arc, either
# order, two circles / arcs, or a line and a circle / arc: the nearest / farthest distance; for a line, the tangent and far sides).
REFERENCE_DIMENSION_KINDS = (
    "distance", "horizontal", "vertical", "radius", "diameter", "angle", "arc_length", "horizontal_angle", "point_angle", "min_distance", "max_distance"
)


@dataclass(frozen=True)
class ReferenceDimension:
    """DIDSA-VR plan, phase 3: a persistent REFERENCE (driven) dimension of a Sketch: a measurement the sketch shows and keeps, that never drives anything.
    Two pinned things (two corners, a corner and an edge, a hole and the origin) cannot be driven by a dimension, so nothing could say how far apart they are;
    this does, and it follows the part when the part is edited because what it measures does. A separate list, not a flag on a constraint: the solver never
    sees it, and a client that does not know the list ignores it (it cannot enforce, so cannot over-constrain or move a sketch).

    `kind` is one of `REFERENCE_DIMENSION_KINDS`; `refs` are the Sketch entities it measures, `(entity_type, entity_id)` with `entity_type` "point", "line",
    "circle" or "arc": distance = two points, a point and a line (perpendicular distance), a line (its length) or two parallel lines; horizontal / vertical = two
    points or one line (the x / y extent); radius / diameter = one circle or arc; angle = two lines (degrees, 0-180). The value is computed on read
    (`Sketch.reference_dimension_value`), never stored."""

    id: str
    kind: str
    refs: tuple[tuple[str, str], ...]


@dataclass
class SketchEntity(ABC):
    """Base type for anything that can live in a Sketch's entity collection.

    Line is the only concrete entity today; Circle/Arc will subclass this
    later without requiring changes to Sketch, Profile detection, or the
    API layer.

    `construction` is persisted in the client's JSON model and round-tripped
    through the API as-is - the backend never sets it itself, only reads it
    (e.g. Profile detection excludes construction entities, see profile.py).
    It's `kw_only` so subclasses (Line, Circle) can add their own required
    fields after it without violating dataclass field-ordering rules.
    """

    id: str
    construction: bool = field(default=False, kw_only=True)

    @property
    @abstractmethod
    def type(self) -> str:
        ...

    def endpoint_point_ids(self) -> tuple[str, str] | None:
        """The (start, end) Point ids this entity connects, if it has that
        notion at all. Closed-loop detection is built on this method alone,
        so it knows nothing about Line specifically - any future entity
        (e.g. Arc) that connects two Points slots in automatically."""
        return None


@dataclass
class Line(SketchEntity):
    """A straight Sketch entity defined by two referenced Points (not
    coordinates). Editing the length dimension moves the end Point,
    preserving direction from the start Point - since Points are shared
    objects, this moves every other Line that references the same end
    Point too, which is the natural and expected behaviour of a shared
    Point.
    """

    id: str
    start_point_id: str
    end_point_id: str

    @property
    def type(self) -> str:
        return "line"

    def endpoint_point_ids(self) -> tuple[str, str]:
        return (self.start_point_id, self.end_point_id)

    def length(self, points: dict[str, Point]) -> float:
        start = points[self.start_point_id]
        end = points[self.end_point_id]
        return math.hypot(end.x - start.x, end.y - start.y)

    def set_length(self, points: dict[str, Point], length: float) -> None:
        start = points[self.start_point_id]
        end = points[self.end_point_id]
        dx = end.x - start.x
        dy = end.y - start.y
        current_length = math.hypot(dx, dy)
        if current_length == 0:
            raise ValueError("Cannot set length: line direction is undefined (zero-length line)")
        scale = length / current_length
        end.x = start.x + dx * scale
        end.y = start.y + dy * scale


@dataclass
class Circle(SketchEntity):
    """A circle defined by two referenced Points: a center Point and a
    radius Point (a point on the circle's edge). Both are real, independently
    addressable Points - shareable with other entities via explicit id
    reference, same as Line's start/end Points.

    Does NOT override `endpoint_point_ids()` (inherits the base class's
    `None`): unlike a Line, a Circle's center/radius Points are not
    "connection" points in the chain-walking sense used by closed-loop
    detection. Sharing a Circle's center or radius Point with a Line is
    still allowed (it's just point-sharing, same as any two entities can
    share a Point), but it does not make the Circle part of a Line chain's
    connectivity graph - a Circle is always its own standalone closed
    profile, detected independently of any Line-chain loops in the same
    Sketch and then nested against them by centroid containment (a Circle
    fully inside a Line-chain polygon becomes a hole in it, and vice
    versa). See `profile.py`'s `detect_profile`/`_classify_nesting`.

    On-device feedback: a Circle's only edge-Point was `radius_point_id`,
    wherever it happened to land when the Circle was drawn - a poor snap/
    connection target since it sits at an arbitrary angle, not one a user
    would predict. `cardinal_point_ids` adds four more, real, independently
    addressable Points at the circle's own North/East/South/West (angles
    90/0/270/180 degrees from +x, i.e. always aligned to the *sketch's*
    global axes, not to wherever `radius_point_id` sits) - in that fixed
    `[north, east, south, west]` order, mirroring `Spline`'s own
    `through_point_ids`/`control_point_ids` list-of-Points convention
    rather than four separate named fields. Each is solver-locked (see
    `add_circle`) via an `EqualRadiusConstraint` against the circle's own
    `radius_point_id` (so it always stays exactly on the circle, in sync
    with any radius edit - no separate, independently-driftable radius
    value) plus a zero-value `DistanceConstraint` pinning it to the correct
    global axis through center (`orientation="horizontal"` for North/South,
    `"vertical"` for East/West - a `DistanceConstraint` of exactly 0 along
    the fixed reference direction `SolverBuilder.horizontal_distance`/
    `vertical_distance` project onto, not a Euclidean/near-degenerate
    zero-length constraint). `cardinal_constraint_ids` holds all eight of
    those auxiliary constraints' ids (four EqualRadius, four zero-distance),
    order not significant - see `Sketch.delete_circle` for why they need to
    be tracked at all (cleaned up alongside the Circle itself, same
    "internal implementation detail" exception `radius_constraint_id`
    already gets).
    """

    id: str
    center_point_id: str
    radius_point_id: str
    radius_constraint_id: str
    cardinal_point_ids: list[str]
    cardinal_constraint_ids: list[str]

    @property
    def type(self) -> str:
        return "circle"

    def radius(self, points: dict[str, Point]) -> float:
        center = points[self.center_point_id]
        radius_point = points[self.radius_point_id]
        return math.hypot(radius_point.x - center.x, radius_point.y - center.y)


@dataclass
class Arc(SketchEntity):
    """A circular arc defined by three referenced Points: a center Point
    and a start/end Point pair on the arc's own circle. All three are
    real, independently addressable Points, same as Line's/Circle's own
    defining Points.

    The radius is a real solver constraint, not a stored number - exactly
    like Circle's: `add_arc` creates a single DistanceConstraint
    (`radius_constraint_id`) pinning the start Point's distance from
    center, plus an EqualRadiusConstraint (`end_radius_constraint_id`,
    despite the name - kept for API/serialization stability) tying the end
    Point's distance from center to that *same* solver-tracked value, so a
    drag of either Point (or the center) keeps both ends on the same
    circle after the next solve, with only one independently-editable
    radius dimension (feedback round: a plain second DistanceConstraint
    here meant an Arc showed two separate, confusingly-independent radius
    dimensions instead of one). There is no dedicated py-slvs arc entity
    involved - EqualRadiusConstraint's own centre-to-rim virtual line
    segment trick (see its own docstring) achieves the same result with no
    new solver primitives, mirroring the project's "reuse existing
    constraint types" approach to Circle.

    DOES override `endpoint_point_ids()` (unlike Circle): an Arc's
    start/end Points ARE real chain-connection points for closed-loop
    detection purposes, exactly like a Line's - a Line-and-Arc chain that
    closes into a loop (e.g. a rounded-corner rectangle) is a valid
    profile, detected by the same generic connectivity walk `profile.py`
    already runs over any entity with a non-None `endpoint_point_ids()`.
    The center Point is deliberately excluded from that tuple - it is not
    a chain-connection point, only start/end are.

    The arc traced from start to end is always the one going
    counter-clockwise around center as seen along the sketch plane's
    normal (matching gp_Circ's own parametrization convention) - both the
    client's 2D rendering and `app.document.extrude.wire_for_profile`'s
    OCCT edge construction must agree on this, since a circle has two
    possible arcs between any two points on it and only one is "the" Arc.
    """

    id: str
    center_point_id: str
    start_point_id: str
    end_point_id: str
    radius_constraint_id: str
    end_radius_constraint_id: str

    @property
    def type(self) -> str:
        return "arc"

    def endpoint_point_ids(self) -> tuple[str, str]:
        return (self.start_point_id, self.end_point_id)

    def radius(self, points: dict[str, Point]) -> float:
        center = points[self.center_point_id]
        start = points[self.start_point_id]
        return math.hypot(start.x - center.x, start.y - center.y)


@dataclass
class Ellipse(SketchEntity):
    """An ellipse defined by a center Point and two pairs of axis-tip
    Points (`major_point_id`/`major_point_neg_id`, `minor_point_id`/
    `minor_point_neg_id`) - all five real, independently addressable
    Points. Each axis's *positive* tip is solver-tracked via its own
    DistanceConstraint to center (its distance is that axis's radius, its
    direction from center is that axis's own rotation), exactly mirroring
    Circle's own center/radius Point pair. Its *negative* tip is the
    reflection of the positive one through center, pinned there via an
    AtMidpointConstraint (`major_midpoint_constraint_id`/
    `minor_midpoint_constraint_id`) that forces center to be the midpoint
    of the full axis Line spanning tip-to-tip - so both axes are real,
    full-diameter construction Lines (`major_axis_line_id`/
    `minor_axis_line_id`) with a genuine Point at all 4 axis/ellipse
    intersections, not center-to-tip spokes (feedback round). A
    PerpendicularConstraint between the two full axis Lines
    (`perpendicular_constraint_id`) keeps the minor axis exactly
    perpendicular to the major axis under drag.

    `major_point_id`/`minor_point_id` are just the two perpendicular axis
    handles - which one is actually "major" is never trusted from the id,
    it's derived fresh from their live distances every time (see
    `major_radius`/`minor_radius`/`rotation` below), so dragging one past
    the other's length swaps which axis reports as major rather than
    breaking OCCT's own `gp_Elips` requirement that major >= minor. Both
    are edited the same way Circle/Arc's own radius is: PATCHing the
    underlying DistanceConstraint (`major_constraint_id`/
    `minor_constraint_id`) via `app.sketch.router.update_constraint_value`,
    not a field on the Ellipse itself.

    Does NOT override `endpoint_point_ids()`, for the same reason Circle
    doesn't: an Ellipse is always its own standalone closed profile, never
    part of a Line/Arc chain's connectivity graph - see `profile.py`'s
    `_ellipse_profile`/`_is_ellipse_profile`, mirroring Circle's own
    standalone-profile handling. Its two axis Lines are always
    `construction=True`, so `profile.py`'s `real_entities` filter already
    excludes them from that chain-walking graph on its own.

    No dedicated py-slvs entity is involved (py-slvs 1.0.6 has no ellipse
    primitive at all, confirmed by inspecting the installed solver module -
    unlike Arc, which at least has an unused one) - this is pure Point +
    DistanceConstraint/AtMidpointConstraint reuse, same as Circle/Arc.
    """

    id: str
    center_point_id: str
    major_point_id: str
    major_point_neg_id: str
    major_constraint_id: str
    major_midpoint_constraint_id: str
    minor_point_id: str
    minor_point_neg_id: str
    minor_constraint_id: str
    minor_midpoint_constraint_id: str
    major_axis_line_id: str
    minor_axis_line_id: str
    perpendicular_constraint_id: str

    @property
    def type(self) -> str:
        return "ellipse"

    def _major_minor(self, points: dict[str, Point]) -> tuple[Point, float, float]:
        """(bigger_point, bigger_radius, smaller_radius) - major/minor are
        derived by comparing `major_point_id`/`minor_point_id`'s live
        distances from centre, not by trusting which id is which, so
        either Point can end up as the larger one after a drag."""
        center = points[self.center_point_id]
        major = points[self.major_point_id]
        minor = points[self.minor_point_id]
        major_dist = math.hypot(major.x - center.x, major.y - center.y)
        minor_dist = math.hypot(minor.x - center.x, minor.y - center.y)
        if major_dist >= minor_dist:
            return major, major_dist, minor_dist
        return minor, minor_dist, major_dist

    def major_radius(self, points: dict[str, Point]) -> float:
        _, radius, _ = self._major_minor(points)
        return radius

    def minor_radius(self, points: dict[str, Point]) -> float:
        _, _, radius = self._major_minor(points)
        return radius

    def rotation(self, points: dict[str, Point]) -> float:
        """The major axis's direction from center, in radians from the +x
        axis - the same angle `app.document.extrude.wire_for_profile` uses
        to orient the ellipse's OCCT `gp_Elips` (via its X reference
        direction), and the client uses to rotate its own rendering."""
        center = points[self.center_point_id]
        bigger, _, _ = self._major_minor(points)
        return math.atan2(bigger.y - center.y, bigger.x - center.x)


@dataclass
class EllipseArc(SketchEntity):
    """A partial ellipse - the elliptical analogue of Arc, mirroring its
    "center + start/end Points on the curve" shape but layered onto an
    ellipse's shape (major/minor radius + rotation) instead of a circle's
    single radius, the same way Ellipse itself layers onto Circle's.

    Five real, independently addressable Points: `center_point_id` plus a
    `major_point_id`/`minor_point_id` pair defining the ellipse's own
    shape (each solver-tracked via its own DistanceConstraint to centre,
    exactly like Ellipse's *positive* axis tips - see that class's own
    docstring), and a `start_point_id`/`end_point_id` pair marking where
    the arc begins/ends on that ellipse's curve. Unlike Ellipse, there are
    no negative/opposite axis tips here - full-diameter construction
    lines exist there purely so a user can grab either end of an axis on
    an already-symmetric closed curve; a partial ellipse's own natural
    drag handles are its start/end Points instead, so that machinery
    (AtMidpointConstraint pair, 2 extra Points per axis) would be pure
    unused overhead here. `major_axis_line_id`/`minor_axis_line_id` are
    real (but `construction=True`) centre-to-tip spoke Lines, existing
    solely to give `PerpendicularConstraint` (`perpendicular_constraint_id`)
    something to reference - the same role Ellipse's own full-diameter
    axis Lines play for its own PerpendicularConstraint, just half the
    length since there's no opposite tip here to span to.

    `start_point_id`/`end_point_id` are pinned onto the ellipse's own
    curve by directly reusing `PointOnEllipseConstraint`'s Trammel-of-
    Archimedes construction as an internal implementation detail
    (`start_on_ellipse_constraint_id`/`end_on_ellipse_constraint_id`) -
    the exact same "point coincident to this ellipse's curve" problem
    `Sketch.add_point_on_ellipse_constraint` already solves, just invoked
    twice internally instead of once by a caller. Each constraint's own
    `ellipse_id` is set to *this* EllipseArc's id, not a separate `Ellipse`
    entity's id - that field is never dereferenced by `add_to_solver`
    (only `center_point_id`/`major_point_id`/`minor_point_id` are), it
    exists purely for display/API purposes, so it means "the entity this
    Point lies on the curve of" in general, not "specifically an Ellipse
    instance" - same latitude TangentConstraint-style captured-id fields
    already have elsewhere in this module.

    No stored start/end angle - exactly like Arc's own radius, these are
    real solver-tracked positions, not stored numbers; `add_ellipse_arc`
    only uses the angles it's given to compute where to initially place
    the start/end Points. The arc traced from start to end is always the
    one going counter-clockwise around centre in the ellipse's own
    (rotated) parametric frame - the direct elliptical analogue of Arc's
    own gp_Circ-parametrization convention - see
    `app.document.extrude.wire_for_profile`'s own EllipseArc branch and
    the client's rendering/tool code, which must both agree with this.

    Overrides `endpoint_point_ids()` (unlike Ellipse, which never does):
    an EllipseArc's start/end Points ARE real chain-connection points for
    closed-loop detection, exactly like Arc's - a Line-and-EllipseArc
    chain that closes into a loop is a valid profile, detected by the
    same generic connectivity walk `profile.py` already runs. The centre/
    major/minor Points are deliberately excluded from that tuple, same as
    Arc's own centre.
    """

    id: str
    center_point_id: str
    major_point_id: str
    minor_point_id: str
    start_point_id: str
    end_point_id: str
    major_constraint_id: str
    minor_constraint_id: str
    major_axis_line_id: str
    minor_axis_line_id: str
    perpendicular_constraint_id: str
    start_on_ellipse_constraint_id: str
    end_on_ellipse_constraint_id: str

    @property
    def type(self) -> str:
        return "ellipse_arc"

    def endpoint_point_ids(self) -> tuple[str, str]:
        return (self.start_point_id, self.end_point_id)

    def major_radius(self, points: dict[str, Point]) -> float:
        center = points[self.center_point_id]
        major = points[self.major_point_id]
        return math.hypot(major.x - center.x, major.y - center.y)

    def minor_radius(self, points: dict[str, Point]) -> float:
        center = points[self.center_point_id]
        minor = points[self.minor_point_id]
        return math.hypot(minor.x - center.x, minor.y - center.y)

    def rotation(self, points: dict[str, Point]) -> float:
        """Same meaning as Ellipse.rotation - the major axis's direction
        from centre, in radians from the +x axis."""
        center = points[self.center_point_id]
        major = points[self.major_point_id]
        return math.atan2(major.y - center.y, major.x - center.x)

    def local_angle(self, points: dict[str, Point], point_id: str) -> float:
        """The ellipse's own parametric angle (radians, 0 at the major
        axis, increasing counter-clockwise in the ellipse's own rotated
        frame - `x = cx + a*cos(t)*cos(rot) - b*sin(t)*sin(rot)`,
        `y = cy + a*cos(t)*sin(rot) + b*sin(t)*cos(rot)`) for whichever
        Point on this ellipse's curve `point_id` names - typically
        `start_point_id`/`end_point_id`. Not the same as the Point's plain
        polar angle from centre except exactly on the 4 axis Points -
        `app.document.extrude.wire_for_profile`'s OCCT trimming and the
        client's own rendering both need this specific parametric form,
        not a polar `atan2`, to agree on which of the two possible arcs
        between two curve Points is "the" arc."""
        center = points[self.center_point_id]
        point = points[point_id]
        rotation = self.rotation(points)
        major_radius = self.major_radius(points)
        minor_radius = self.minor_radius(points)
        dx, dy = point.x - center.x, point.y - center.y
        ca, sa = math.cos(-rotation), math.sin(-rotation)
        u = dx * ca - dy * sa
        v = dx * sa + dy * ca
        return math.atan2(v / minor_radius, u / major_radius)


def _ellipse_local_angle_at(
    center: tuple[float, float],
    major_radius: float,
    minor_radius: float,
    rotation: float,
    point: tuple[float, float],
) -> float:
    """Free-function twin of [EllipseArc.local_angle], for a raw
    (center, major_radius, minor_radius, rotation) tuple with no
    Ellipse/EllipseArc instance yet to hang it off of - used by
    [Sketch.trim_ellipse], which computes candidate cut angles before any
    EllipseArc exists (the Ellipse being trimmed is deleted, not converted
    in place)."""
    cx, cy = center
    dx, dy = point[0] - cx, point[1] - cy
    ca, sa = math.cos(-rotation), math.sin(-rotation)
    u = dx * ca - dy * sa
    v = dx * sa + dy * ca
    return math.atan2(v / minor_radius, u / major_radius)


@dataclass
class Polygon(SketchEntity):
    """A regular N-gon defined by a center Point and `sides` vertex Points
    (`vertex_point_ids`, in order, connected in a cycle by `line_ids`) -
    real, independently addressable Points/Lines, same as every other
    entity here.

    Bug fix (sketcher-roadmap feedback round): a Polygon used to be a
    client-only shortcut with no persisted entity of its own - just plain
    Points/Lines/Constraints the client orchestrated across several
    sequential API calls, with nothing server-side to reliably identify
    "these N points + these constraints form a Polygon" later (e.g. to
    reinterpret dragging a vertex as a circumradius edit rather than an
    unconstrained 2D point move - see `SketchController`'s own drag
    handling). `add_polygon` now creates everything atomically in one call,
    mirroring Arc/Ellipse.

    The first vertex's (`vertex_point_ids[0]`) distance from center is the
    Polygon's one real, independently-editable radius DistanceConstraint
    (`radius_constraint_id`) - exactly like Circle/Arc/Ellipse's own single-
    editable-radius design. Every other vertex is tied to that same value
    via its own EqualRadiusConstraint (`equal_radius_constraint_ids`, one
    per remaining vertex, via `add_equal_radius_constraint_from_points`
    since a Polygon has no owning Circle/Arc to resolve a center/rim pair
    from). Consecutive vertices' own *central* angle (as seen from center,
    not the edges' own turn angle - see `radial_line_ids` below) is pinned
    to `360/sides` degrees (`angle_constraint_ids`, `sides - 1` of them -
    the last pair's equality follows by transitivity), which is enough on
    its own (alongside equal radii above) to keep the shape genuinely
    rigid/regular under an incremental drag (see the regular-hexagon
    convergence test this mirrors).

    Bug fix (on-device feedback: an "across flats" LineDistanceConstraint
    between two opposite edges reported the whole Polygon as over-
    constrained): an earlier design pinned every consecutive pair of
    *edges* (not radial lines) to both equal length and the same exterior
    turn angle - mathematically redundant once equal radii already held
    (every one of the `sides - 1` equal-length ties was implied by the
    other two families combined), and it was the extra stacked-redundant
    equation family that made py-slvs's own rank-deficiency detection
    unable to tell a genuinely-implied further Constraint (Horizontal, an
    across-flats LineDistance) apart from a real conflict (the residual
    check solver.py had until the DOF plan's part 4). Dropping the equal-
    length family and switching the angle family from edge-to-edge to
    radial-line-to-radial-line (see `radial_line_ids` below) removes that
    redundancy entirely - confirmed directly against the real solver
    (equal radii + equal *central* angles alone, every side count 3-12
    tested, both at creation and after a battery of modest single-vertex
    drags: converges cleanly to an identical regular polygon, `result_code
    == 0`, not just "redundant but consistent"). This also happens to be
    *more* robust under drag than the edge-based version it replaces, not
    just less redundant: an edge-to-edge exterior angle only pins the
    *average* of each pair of neighbouring vertex-to-vertex arcs, not each
    one individually, which (confirmed directly, the same drag battery)
    regularly let the edge-based version settle into a genuinely non-
    regular alternating-arc solution that still satisfied every one of its
    own constraints - a real, if subtler, degenerate branch than the
    "equal-length + equal-radius alone" one already known and guarded
    against by the angle family in the first place. The corrected version
    also matches how a regular polygon is conventionally built in other
    parametric CAD kernels: a driving circle/radius plus equal angular
    spacing *from the center*, with equal edge length following
    automatically rather than being separately asserted, rather than this
    project's own earlier, edge-based, more over-determined version.
    `equal_length_constraint_ids` no longer exists on this class - removed,
    not merely emptied, since nothing here creates it anymore.

    Does NOT override `endpoint_point_ids()` (unlike Arc): a Polygon's own
    Lines already form a closed loop by themselves, so it's always its own
    standalone closed profile, never part of a larger Line chain's
    connectivity graph - same reasoning as Circle/Ellipse.
    """

    id: str
    center_point_id: str
    vertex_point_ids: list[str]
    line_ids: list[str]
    # One real construction Line per vertex, from `center_point_id` to
    # `vertex_point_ids[i]` - never user-facing (always `construction=True`,
    # same "always-on, auto-created, visible-but-dashed" precedent as
    # Ellipse's own `major_axis_line_id`/`minor_axis_line_id`), it exists
    # purely so `angle_constraint_ids` (above) has a real Line entity pair
    # to pin each consecutive *central* angle against - py-slvs's
    # AngleConstraint (like every Constraint here) references real Line
    # ids, and there is no "angle between two arbitrary Point pairs sharing
    # a vertex" primitive that would let it reference the vertices directly
    # without a materialized Line.
    radial_line_ids: list[str]
    radius_constraint_id: str
    equal_radius_constraint_ids: list[str]
    angle_constraint_ids: list[str]
    sides: int
    # On-device feedback ("when the toggle in the polygon tool is on, the 2
    # construction circles should be drawn and visible to the user to
    # dimension and use in the sketch - at the moment they are not shown
    # after placing the polygon"): the previous "guide circles" toggle only
    # ever drew a dashed, paint-only overlay recomputed live from the
    # Polygon's own vertex Points - never a real, addressable, solver-
    # tracked Circle the user could select or dimension, and gone entirely
    # the moment the tool's ghost/preview phase ended. `reference_circles`
    # (see `Sketch.add_polygon`'s own doc comment) creates real Circles
    # instead - both `None` for a Polygon placed with that option off.
    #
    # The circumscribed circle is purely *driven* by the Polygon, never
    # independently defining: it shares the Polygon's own center/first-
    # vertex Points directly (zero extra constraints - it tracks the
    # Polygon's own radius by construction).
    #
    # Bug fix (on-device feedback: an across-flats dimension on a Polygon
    # placed *with* reference circles still showed the whole Polygon as
    # over-constrained): the inscribed circle's own radius Point was tried
    # as the first edge's own midpoint (`AtMidpointConstraint`) instead of
    # this TangentConstraint, on the theory that it's more clearly
    # "driven" - reverted (see git history) once that turned out to be
    # unsafe at the time: the residual check solver.py had until the DOF
    # plan's part 4 could not trust `AtMidpointConstraint` to verify "no
    # remaining freedom" (`test_two_at_midpoint_constraints_on_the_same_
    # point_is_singular_once_hv_ties_diagonals_together`, test_stage15_
    # constraints.py), while TangentConstraint was on its allowlist, so the
    # inscribed circle went back to the Tangent. (Fresh, it solves at code 0.)
    circumscribed_circle_id: str | None = None
    inscribed_circle_id: str | None = None
    # The inscribed circle's own TangentConstraint against the first edge
    # Line - not part of `Circle.cardinal_constraint_ids`, so `delete_circle`
    # alone wouldn't clean it up; tracked here so `delete_polygon` can (see
    # that method's own cleanup).
    inscribed_tangent_constraint_id: str | None = None

    @property
    def type(self) -> str:
        return "polygon"

    def radius(self, points: dict[str, Point]) -> float:
        center = points[self.center_point_id]
        vertex = points[self.vertex_point_ids[0]]
        return math.hypot(vertex.x - center.x, vertex.y - center.y)


@dataclass
class Slot(SketchEntity):
    """A slot (stadium) shape: two semicircular end caps (`arc1_id`/
    `arc2_id`, centred on `center1_point_id`/`center2_point_id`) joined by
    two straight sides (`line1_id`/`line2_id`) plus a construction
    centreline (`centerline_id`) between the two centres.

    Mirrors `Polygon`'s own "used to be a client-only shortcut, now atomic"
    fix (see that class's docstring): previously composed client-side
    across ~8 sequential API calls (`SketchController._clickSlotTool`) with
    nothing server-side to identify "these 2 Arcs + 2 Lines + N Constraints
    form one Slot" later - the same gap Polygon had before `add_polygon`
    existed, and for the same reason (reliably reinterpreting a corner
    drag as a width edit instead of an unconstrained 2D point move).

    `a_point_id`/`b_point_id` are arc1's own start/end Points, `c_point_id`/
    `d_point_id` arc2's - paired so line1 runs b->c and line2 runs d->a,
    each an exact mirror of `SketchController._slotCorners`'s own geometry
    (see that method's doc comment for why this exact pairing keeps both
    Arcs bulging away from the other centre).

    arc1's own radius DistanceConstraint (`radius_constraint_id`) is the
    Slot's one real, independently-editable radius dimension (arc2's own
    provisional radius is deleted: the shape gives arc2 the same radius).

    The constraint set is independent (plan
    docs/bug-report-2026-12-03-sketch-dof-plan.md, 4d): seven equations for
    the twelve parameters of the six Points, leaving the five a slot really
    has (both centres and the radius), so a fresh slot solves with
    result_code 0. Its pieces:
    - each Arc's own end-radius tie from `add_arc` (`equal_radius_
      constraint_ids`: b on arc1's circle, d on arc2's);
    - two construction chords across the end caps, a-b (`chord1_id`) and
      c-d (`chord2_id`), with each centre on its chord (PointOnLine) and
      chord 1 perpendicular to the centreline (`chord_constraint_ids`:
      on chord 1, perpendicular, on chord 2), so a and b sit opposite each
      other across centre 1, square to the centreline;
    - line1 (b->c) parallel to the centreline (`parallel_constraint_ids`)
      and the same length as it (`equal_length_constraint_ids`): line1 is
      the centreline moved sideways by the radius, which places c, and the
      chord through centre 2 places d opposite it.
    The tangency of both sides and the equal radius of both caps follow
    from these; stating them as well (the set before 4d: four Tangent, two
    Parallel and two more EqualRadius ties) made three equations redundant,
    and a tangency whose touch point lies on the circle is a double root,
    which no choice among those constraints could avoid.

    Roots: a Newton solve finds *a* solution near where it starts. Besides
    the slot and its mirror image (a and b swapped across the centreline,
    as before 4d), this set admits a chord shrunk to a point (b on a) and
    line1 running backwards (c - b = c1 - c2), both far from any slot a
    drag starts from. Measured on 240 random corner and centre drags of a
    slot with its radius dimensioned: 222 stay a proper slot, against 115
    with the set before 4d (whose tangencies also admitted the "near side"
    root of the on-device report: a corner dragged across to the near side
    of its own circle).

    Does NOT override `endpoint_point_ids()` (same reasoning as Polygon):
    always its own standalone closed profile.
    """

    id: str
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
    radius_constraint_id: str
    equal_radius_constraint_ids: list[str]
    parallel_constraint_ids: list[str]
    chord1_id: str
    chord2_id: str
    chord_constraint_ids: list[str]
    equal_length_constraint_ids: list[str]

    @property
    def type(self) -> str:
        return "slot"

    def radius(self, points: dict[str, Point]) -> float:
        center = points[self.center1_point_id]
        a = points[self.a_point_id]
        return math.hypot(a.x - center.x, a.y - center.y)


@dataclass
class Rectangle(SketchEntity):
    """A rectangle defined by four corner Points (`corner_point_ids`, in
    order, connected in a cycle by `line_ids`) - real, independently
    addressable Points/Lines, same as every other atomic-entity shape here
    (Polygon/Slot/Ellipse).

    Mirrors Polygon/Slot's own "used to be a client-only shortcut, now
    atomic" fix (see those classes' own docstrings): previously composed
    client-side across up to 10 sequential API calls
    (`SketchController._buildRectangle`) with nothing server-side to
    identify "these 4 Points + 4 Lines + N Constraints form one Rectangle"
    later - the same gap Polygon/Slot had before their own promotion, and
    for the same reason (reliably reinterpreting a corner drag as a resize
    instead of an unconstrained 2D point move).

    Two distinct constraint chains, matching the two ways the client's
    Rectangle tool can build one (`add_rectangle`'s own `axis_aligned`
    flag - see that method's doc comment):
    - Axis-aligned (two-corner/centre-corner tools): each edge Line pinned
      Horizontal or Vertical in turn (`axis_constraint_ids`), plus both
      diagonal construction Lines (`diagonal_line_id`/`diagonal2_line_id`,
      corner0->corner2 and corner1->corner3 respectively - both drawn, for
      the familiar "X" through the centre) and an AtMidpointConstraint
      (`midpoint_constraint_id`) pinning a real centre Point
      (`center_point_id`) to just the first diagonal - mirrors Ellipse's
      own "one AtMidpoint is enough, a second would be redundant"
      reasoning: both diagonals share the same true midpoint once the H/V
      constraints above hold, so a second AtMidpoint pinning centre to
      `diagonal2_line_id` too is mathematically redundant in a way that
      makes py-slvs fail to converge outright, not just harmlessly so -
      `diagonal2_line_id` stays purely a construction visual.
    - Free (three-point tool): no centre Point or diagonals at all
      (`center_point_id`/`diagonal_line_id`/`diagonal2_line_id`/
      `midpoint_constraint_id` all `None`) - each consecutive edge pair
      pinned Perpendicular instead (also `axis_constraint_ids`, reused for
      either chain since a caller only ever needs to delete them
      generically), which is rotation-free but still keeps the result
      rectangular.

    Does NOT override `endpoint_point_ids()` - unlike Circle/Ellipse/Slot,
    a Rectangle's own edges are ordinary real Lines forming a closed loop,
    already correctly picked up by `profile.py`'s generic Line-chain walk
    with no dedicated whole-entity profile function needed.
    """

    id: str
    corner_point_ids: list[str]
    line_ids: list[str]
    axis_aligned: bool
    axis_constraint_ids: list[str]
    center_point_id: str | None = None
    diagonal_line_id: str | None = None
    diagonal2_line_id: str | None = None
    midpoint_constraint_id: str | None = None

    @property
    def type(self) -> str:
        return "rectangle"


@dataclass
class Spline(SketchEntity):
    """An open, piecewise-cubic curve through 2+ real, independently
    addressable "through-points" (`through_point_ids`) - the Points a user
    actually tapped, each one lying exactly on the curve. Between each
    consecutive pair of through-points sits one cubic Bezier segment, with
    its own 2 control-handle Points (also real, draggable Points, held in
    `control_point_ids`, 2 per segment in segment order) - a Spline with N
    through-points always has exactly `2 * (N - 1)` control points.

    Unlike Circle/Arc/Ellipse (which all sidestep py-slvs's specialized
    curve entities entirely, decomposing into plain Points +
    DistanceConstraints instead), a Spline genuinely uses py-slvs's own
    cubic Bezier primitive (`SLVS_E_CUBIC`, via `SolverBuilder.cubic`) for
    each segment, plus a real `SplineTangentConstraint` at every interior
    through-point (there are `N - 2` of them, one per "join" between two
    segments) enforcing that the segments meet tangent-continuously rather
    than kinking - see that constraint's own doc comment for exactly how,
    including the empirically-verified py-slvs boolean semantics involved.
    This is a deliberate, higher-effort choice over the simpler
    plain-Points-with-derived-curve approach every other curved entity
    here uses (py-slvs does expose a real cubic-curve primitive, unlike
    Circle/Arc/Ellipse's workarounds - see `SolverBuilder.cubic`'s own
    doc comment) - it buys genuine solver-enforced tangent continuity as
    through-points are dragged, at the cost of being the first entity in
    this codebase to actually create py-slvs curve entities rather than
    only Points/Lines/Constraints.

    DOES override `endpoint_point_ids()` (like Arc, unlike Circle/Ellipse):
    a Spline's first/last through-points ARE real chain-connection points
    for closed-loop detection, so a Line/Arc/Spline chain that closes into
    a loop is a valid profile via the same generic connectivity walk
    `profile.py` already runs. A *closed* spline (looping back on itself,
    standalone like Circle/Ellipse) is not supported - a Spline is always
    one open edge in a larger chain, or, with only 2 through-points and no
    other chain members, would need an explicit closing entity same as any
    2-Point-only shape would.
    """

    id: str
    through_point_ids: list[str]
    control_point_ids: list[str]
    tangent_constraint_ids: list[str]

    @property
    def type(self) -> str:
        return "spline"

    def endpoint_point_ids(self) -> tuple[str, str]:
        return (self.through_point_ids[0], self.through_point_ids[-1])

    def segments(self) -> list[tuple[str, str, str, str]]:
        """Every cubic segment's 4 defining Point ids (start, control 1,
        control 2, end), in order - shared by `add_to_solver`-adjacent
        code (building `SplineTangentConstraint`s at creation time) and
        `app.document.extrude.wire_for_profile` (building one OCCT edge
        per segment)."""
        return [
            (
                self.through_point_ids[i],
                self.control_point_ids[2 * i],
                self.control_point_ids[2 * i + 1],
                self.through_point_ids[i + 1],
            )
            for i in range(len(self.through_point_ids) - 1)
        ]


@dataclass
class TextEntity(SketchEntity):
    """A string of text, rendered via a bundled font's outline as one or
    more closed contours (each glyph, plus that glyph's own inner holes
    like the counters in "o"/"e"/"a"/"g") for cutting/embossing - see the
    Text tool's own scoping notes in docs/sketcher-overhaul-scope.md
    6.2.6.

    Deliberately NOT decomposed into constrainable Points/Lines/Splines
    the way every other entity here is: a single word already produces
    dozens of contours and curve segments, and nobody hand-tweaks the
    curve of a single serif - every mainstream CAD tool treats sketch
    text the same way, an opaque, regenerate-on-edit object. The only
    real, independently addressable, draggable/constrainable Point is
    `anchor_point_id` (the same role Circle's center Point plays) - the
    glyph geometry itself is never persisted as Points, it regenerates
    fresh from `content`/`font`/`size`/`rotation_degrees` on every read
    via `app.sketch.text_geometry.text_to_shape`, the same
    recompute-from-parametric-inputs principle every other feature/
    extrude/fillet in this app already follows.

    `font` is restricted to `app.sketch.text_geometry.FONT_ALLOWLIST` (a
    small backend-bundled set, not arbitrary system/uploaded fonts - see
    that module's own docstring) - enforced at creation/update time, not
    here (a bare dataclass has no validation of its own, matching every
    other entity in this file).

    `rotation_degrees` is a plain, directly user-set value (unlike
    Ellipse's own `rotation()`, which is *derived* from a second Point) -
    there is no second Point here to derive an angle from, so this is
    edited the same direct-PATCH way Line's own `length` field is.

    Does NOT override `endpoint_point_ids()` (inherits the base class's
    `None`, same as Circle/Ellipse): Text is always its own standalone
    closed-loop-producing entity (in fact potentially several, one per
    glyph), never part of a Line/Arc/Spline chain's connectivity graph -
    see `profile.py`'s `_text_profile`.
    """

    id: str
    content: str
    font: str
    size: float
    anchor_point_id: str
    rotation_degrees: float = 0.0

    @property
    def type(self) -> str:
        return "text"


class SketchEntityType(str, Enum):
    """Which kind of Sketch entity a `SketchEntityRef` (below) points at.
    Mirrors app.document.models.SubShapeType's str-Enum pattern so it
    round-trips through pydantic the same way once a future Feature (e.g.
    Create Plane's "Normal to Line at Point" reference) embeds one in its
    own payload schema."""

    POINT = "point"
    LINE = "line"
    CIRCLE = "circle"
    ARC = "arc"
    ELLIPSE = "ellipse"
    ELLIPSE_ARC = "ellipse_arc"
    POLYGON = "polygon"
    SLOT = "slot"
    RECTANGLE = "rectangle"
    SPLINE = "spline"
    TEXT = "text"


@dataclass(frozen=True)
class SketchEntityRef:
    """C1: a reference to one specific Point/Line/Circle inside one specific
    Sketch - the Sketch-domain counterpart to `app.document.models.SubShapeRef`,
    for a future Feature that needs to persist "this specific sketch entity"
    (e.g. Create Plane's "Normal to Line at Point"). Deliberately not routed
    through anything resembling `resolve_subshape`: Points/Lines/Circles
    already carry their own stable id assigned at creation time (`Point.id`,
    `SketchEntity.id`), so resolution is a direct dict lookup against the
    Sketch's own collections, not an OCCT topology re-derivation - simpler
    than `SubShapeRef` by construction, with no risk of the "same index,
    different sub-shape" fragility that motivates `SubShapeRef`'s fail-closed
    index revalidation.

    Frozen/hashable like `SubShapeRef`, since this is a plain value type, not
    an owned entity."""

    sketch_id: str
    entity_type: SketchEntityType
    entity_id: str


class SketchFixedAxis(str, Enum):
    """Sketcher-roadmap Phase 7 (2D Pattern): a fixed local axis of this
    Sketch's own (x, y) space - the 2D analogue of
    `app.document.models.FixedAxis`, restricted to the two axes a flat
    sketch actually has."""

    X = "x"
    Y = "y"


@dataclass(frozen=True)
class SketchPatternDirection:
    """Exactly one of two - a 2D, same-sketch-scoped analogue of
    `app.document.models.AxisRef` (`PatternDirectionRef` before origin scope O1). Deliberately narrower than
    that type in two ways: no `edge_ref` (a Sketch has no OCCT edges of its
    own to pick - every straight thing in it already is a Line, covered by
    `line_id`), and a bare `line_id: str` rather than a full
    `SketchEntityRef` (unlike `RevolveFeature.axis`/`SweepFeature.
    path_refs`, which reference a Sketch from *outside* it via the Document
    layer, a pattern direction's Line always lives in this exact same
    Sketch - carrying a separate `sketch_id` alongside it would only invite
    a cross-sketch-id mismatch class of bug with no benefit, so this uses
    the plain id `Sketch.entities` is already keyed by)."""

    line_id: str | None = None
    fixed_axis: SketchFixedAxis | None = None


@dataclass
class SketchPatternInstance:
    """Sketcher-roadmap Phase 7 (§2.9 Option 2): a lightweight, non-solved
    linear pattern of one or more of this same Sketch's own Line/Circle/
    Arc/Ellipse/EllipseArc entities - structurally identical in spirit to
    the 3D `PatternFeature`
    (`app.document.models`), but pure 2D math with no OCCT/py-slvs
    involvement at all, and never materialized into `Sketch.points`/
    `Sketch.entities` - see `Sketch.expand_pattern_and_mirror_instances`,
    the only place that ever turns this into real (transient) geometry.

    `count_1` is the *total* instance count along `direction_1`, including
    the untouched source (linear index 0, never recreated) - matching
    `PatternFeature.count_1`'s own "count includes the original" convention
    exactly. `direction_2`/`count_2`/`spacing_2`/`reverse_2` (on-device
    feedback: "allow pattern in two directions, check body pattern tool for
    UX") mirror `PatternFeature`'s own optional second-direction grid shape
    - `direction_2` is only ever read when `count_2 > 1` (a stale/unset
    `direction_2` is otherwise functionally inert, the same shortcut
    `PatternFeature.direction_2` itself already uses, sidestepping a
    separate "omitted vs. explicitly cleared" convention). The flattened
    grid index is row-major (`index = i * count_2 + j`, `i` along
    `direction_1`, `j` along `direction_2`), matching `PatternFeature`'s own
    convention exactly - `count_1 * count_2 >= 2` (a product of 1 would be
    a pure no-op, rejected at creation the same way `PatternFeature`
    rejects `count_1 * count_2 < 2`).

    v1 scope, deliberately narrower than `PatternFeature`: no circular/
    skip-instance variants (see this phase's own status.md/scope-doc entry
    for the full reasoning - `PatternFeature` itself only grew those in
    later, separately-scoped phases too)."""

    id: str
    source_entity_ids: list[str]
    direction_1: SketchPatternDirection
    count_1: int
    spacing_1: float
    reverse_1: bool = False
    direction_2: SketchPatternDirection | None = None
    count_2: int = 1
    spacing_2: float = 0.0
    reverse_2: bool = False


@dataclass
class SketchMirrorInstance:
    """Sketcher-roadmap Phase 7 (§2.9 Option 2): `SketchPatternInstance`'s
    mirror-shaped sibling - one reflected copy of one or more of this same
    Sketch's own Line/Circle/Arc/Ellipse/EllipseArc entities across an
    existing Line
    (`mirror_line_id`, real or construction - "construction-geometry
    support already exists in the sketcher" per §2.9), reflected across the
    *infinite* line through that Line's two Points, not just its own
    segment. Exactly one image is ever produced - unlike Pattern, Mirror
    has no `count`, mirroring `MirrorFeature`'s own Phase 1 "no numeric
    field at all, only the plane pick" shape."""

    id: str
    source_entity_ids: list[str]
    mirror_line_id: str


@dataclass
class SketchOffsetGroup:
    """Bug report 2026-12-16, W1 (linked offset): the Offset tool's result kept tied to its source by ONE signed distance.

    The members (`offset_entity_ids`) are ordinary, stored Lines / Arcs / Circles: selectable, dimensionable, trimmable. Unlike a Pattern / Mirror
    instance nothing here is derived on read. The group only adds equations at solve time (`app.sketch.solver.OffsetGroupSolverForm`): it is not a
    stored constraint, so there is exactly one value, `distance`.

    `source_entity_ids[i]` is the entity `offset_entity_ids[i]` was offset from (the two lists are aligned, one source per member). `distance` is
    the value the user typed into the Offset tool, signed as that tool reads it, and the value the group's dimension shows and edits.
    `side[i]` (+1 / -1) is how member i's own offset relates to `distance`: member i lies `side[i] * distance` away from its source, measured
    the way `Sketch.offset_line` / `offset_arc` / `offset_circle` sign a single offset (to the left of a Line's start-to-end direction;
    outward, a larger radius, for an Arc / Circle). It is +1 except for a chain Arc whose sign `Sketch.offset_chain` flipped to meet its Line
    neighbour. Changing the sign of `distance` moves every member to the other side.

    Dissolving the group (a trim / split / extend / delete of a member or a source, deleting the group's dimension, or the explicit Dissolve
    offset) drops this record and nothing else: the geometry stays where it is, with no constraints added (`Sketch.dissolve_offset_group`)."""

    id: str
    source_entity_ids: list[str]
    offset_entity_ids: list[str]
    distance: float
    side: list[int]
    # The offset Points where two members meet smoothly: their sources met tangentially there (a Line and an Arc, two Arcs) or in line (two
    # Lines), measured once when the group was made (`Sketch.link_offset_group`). The solver places such a corner from one member only (an
    # Arc's radial ray, else the first Line's perpendicular), because the two offset curves touch there instead of crossing, and stating the
    # corner as their crossing is singular (py-slvs reports a redundant system). Not in the plan's record; see `docs/status.md` (W1a).
    tangent_point_ids: list[str] = field(default_factory=list)

    def entity_ids(self) -> set[str]:
        return set(self.source_entity_ids) | set(self.offset_entity_ids)

    def member_distance(self, index: int) -> float:
        """Member `index`'s own signed offset from its source (`side[index] * distance`)."""
        return self.side[index] * self.distance


class NoIntersectionFoundError(ValueError):
    """Sketcher-roadmap Phase 11: `Sketch.trim_or_extend_line` raises this
    specifically (a `ValueError` subclass, so any existing bare `except
    ValueError` elsewhere still catches it as a fallback) when no valid
    trim/extend target exists - a real, expected outcome the router surfaces
    as 422, distinct from every other `ValueError` this method raises
    (invalid endpoint, Polygon-owned edge), which stay ordinary 400s."""


def check_length_value(value: float) -> None:
    """Raises ValueError unless `value` can be a part D distance: more than 0."""
    if not math.isfinite(value) or value <= 0:
        raise ValueError("A distance must be more than 0 (a point on the curve is a coincident constraint)")


def check_angle_value(degrees: float) -> None:
    """Raises ValueError unless `degrees` is an angle a part D angle dimension can hold: 0 to 180."""
    if not math.isfinite(degrees) or degrees < 0 or degrees > 180:
        raise ValueError("An angle must be from 0 to 180 degrees")


def check_arc_length_value(length: float, radius: float) -> None:
    """Raises ValueError unless `length` can be an arc length at `radius`: more than 0, less than a full turn (2 pi r)."""
    if not math.isfinite(length) or length <= 0:
        raise ValueError("An arc length must be more than 0")
    if radius > 0 and length >= 2.0 * math.pi * radius:
        raise ValueError(f"An arc of radius {radius:g} is shorter than {2.0 * math.pi * radius:g} (a full circle)")


def _signed_point_line_distance(point: Point, line_start: Point, line_end: Point) -> float:
    """Perpendicular distance from `point` to the infinite line through
    `line_start`/`line_end`, signed by which side of that line `point`
    currently sits on - the same cross-product convention py-slvs's own
    `addPointLineDistance` (wrapped by `SolverBuilder.point_line_distance`)
    uses internally.

    Bug fix (on-device feedback: "an across flats dimension over
    constrains the polygon" - reproduced directly against the real solver:
    a hexagon's own opposite edges, needing to shrink to a new radius via
    an added LineDistanceConstraint, never moved a single Point when given
    a plain positive target value, but converged immediately given the
    same magnitude negated): `LineDistanceConstraint.distance` /
    `PointLineDistanceConstraint.distance` aren't plain magnitudes to
    py-slvs - passing the wrong sign for the second Line's/Point's current
    side doesn't just solve to the mirrored position, it fails to converge
    at all. A dimension is always typed in as a positive magnitude (the UI
    has no way to ask "which side" and shouldn't need to), so
    `add_line_distance_constraint`/`add_point_line_distance_constraint`
    (and `update_constraint_value`'s own equivalent for edits to an
    existing one) use this to work out the correct sign from whichever
    side the geometry is currently on, rather than trusting the caller's
    always-positive value outright."""
    dx = line_end.x - line_start.x
    dy = line_end.y - line_start.y
    length = math.hypot(dx, dy)
    if length < 1e-12:
        return 0.0
    cross = (point.x - line_start.x) * dy - (point.y - line_start.y) * dx
    return cross / length


@dataclass
class Sketch:
    """An independent 2D sketch, on one of the three fixed reference planes
    or (C3) anchored to a custom `CreatePlaneFeature` instead.

    Each Sketch owns its own Points and entities - nothing is shared
    between Sketches.

    C3: `plane` is `None` for a Sketch created via the Document/Part/Feature
    layer's `SketchFeatureCreate.plane_feature_id` path (see
    `app.document.router.create_sketch_feature`) - its real anchor plane is
    instead resolved live from the owning `SketchFeature.plane_feature_id`
    (see `app.document.create_plane.resolve_sketch_basis`), the same
    "re-derive, don't cache" philosophy `ResolvedPlane` itself already
    follows. Every Sketch created via the standalone `/sketch` API (which
    has no notion of a Part/Feature/CreatePlaneFeature at all) always has a
    real `plane` - `None` only ever appears for a custom-plane-anchored
    Sketch created through the Document layer.

    Sketcher-roadmap Phase 5: `flip`/`rotation_quarter_turns` are this
    Sketch's own orientation *within* its fixed `plane` - meaningless (and
    ignored) for a `plane is None` Sketch, whose anchor is instead a full,
    independently-orientable `CreatePlaneFeature` basis. Deliberately kept
    as two small discrete fields rather than baking the flip/rotation into
    every Point's stored (x, y) - the solver only ever sees this Sketch's
    flat local (x, y) space (see `solver.py`'s own workplane, which is
    orientation-agnostic - always the identity origin/normal regardless of
    `plane`), so nothing about constraint-solving needs to change here at
    all, and "redefining" a Sketch's orientation after the fact (long-press
    re-entry into the same picker) is just flipping these two fields, not a
    re-projection of any existing geometry - see
    `app.document.plane_geometry.oriented_basis_for_plane`, the one place
    that actually turns `(flip, rotation_quarter_turns)` into a real
    world-space basis, for how a fixed-plane Sketch's local (x, y) maps
    into 3D. `rotation_quarter_turns` is always normalized into `0..3` (a
    90-degree-CCW-per-step rotation of the plane's own default in-plane
    basis, applied after `flip`); values outside that range are never
    stored (see `Sketch.set_orientation`).
    """

    id: str
    plane: Plane | None
    points: dict[str, Point] = field(default_factory=dict)
    entities: dict[str, SketchEntity] = field(default_factory=dict)
    constraints: dict[str, Constraint] = field(default_factory=dict)
    flip: bool = False
    rotation_quarter_turns: int = 0
    # Sketcher-roadmap Phase 4.3 v1: Point id -> the Body vertex it tracks.
    # Such a Point is real and ordinary in every other respect (any existing
    # DistanceConstraint/ghost/undo/persistence code path works against it
    # unmodified - see the roadmap doc's own "materialize rather than
    # invent a parallel system" reasoning) except two things this dict
    # drives: `solve_sketch` always pins every id in here into the fixed
    # solver group, the same way the origin already is (see that function's
    # own doc comment), and the document layer re-resolves/refreshes each
    # one's (x, y) from the Body's *current* topology at its own natural
    # touch points (a Sketch has no OCCT access itself to do this on its
    # own - see `app.document.create_plane.refresh_external_references`),
    # leaving the Point at its last-known position (and reporting the id as
    # lost) whenever a reference no longer resolves.
    external_references: dict[str, ExternalVertexReference] = field(default_factory=dict)
    # Transient (never persisted, recomputed by every `refresh_external_references`): Point id -> what that refresh decided about the reference
    # (ok / followed / potentially_moved / lost, and why). Read by the feature response and the external-references status route.
    external_reference_decisions: dict[str, ReferenceDecision] = field(default_factory=dict, repr=False, compare=False)
    # Bug report 2026-11-18 part C: made entity id (or Point id) -> the curve its projected copy follows (see `ExternalCurveReference`). Refreshed by
    # `app.document.create_plane.refresh_external_references` with the vertex references. Persisted (additive: written only when there are some).
    external_curves: dict[str, ExternalCurveReference] = field(default_factory=dict)
    # DIDSA-VR plan, phase 2: ids of the Points / entities a client made only so the sketch can point at the part's own geometry (a corner, an edge, a hole's
    # centre): the convert-entities routes mark what they create when asked (`reference: true`). A client draws them quietly and does not offer them for selection
    # or deletion; `prune_unused_reference_helpers` removes them once nothing else depends on them. Persisted (additive: an older file has none, an older
    # client ignores it).
    reference_ids: set[str] = field(default_factory=set)
    # DIDSA-VR plan, phase 3: persistent reference (driven) dimensions, see `ReferenceDimension`. Persisted (additive).
    reference_dimensions: dict[str, ReferenceDimension] = field(default_factory=dict)
    _origin_point_id: str | None = field(default=None, repr=False)
    # docs/origin-scope.md section 5 (O2): world axis ("x" / "y" / "z") -> the id of the locked construction Line that stands for it in this sketch. The Line runs
    # from the origin Point (`start_point_id`) to a pinned tip Point (`end_point_id`); it is a segment here but means the infinite axis (trim / extend / split
    # treat it so; clients draw it infinite). Made and placed by the document layer (`app.document.sketch_part_origin`): one for every world axis parallel to
    # the sketch plane. A bare Sketch (the `/sketch` API with no SketchFeature) has none. Persisted (additive: written only when not empty).
    world_axis_lines: dict[str, str] = field(default_factory=dict)
    # Sketcher-roadmap Phase 7 (2D Pattern/Mirror, §2.9 Option 2): lightweight,
    # non-solved instances - see SketchPatternInstance/SketchMirrorInstance's
    # own docstrings. Never contain real Points/entities themselves; expanded
    # into transient, derived geometry only on read, by
    # `expand_pattern_and_mirror_instances` below.
    pattern_instances: dict[str, SketchPatternInstance] = field(default_factory=dict)
    mirror_instances: dict[str, SketchMirrorInstance] = field(default_factory=dict)
    # Where the user moved each dimension's label: constraint id -> placement parameters in sketch units (offset/along, angle/leg or radius/along, depending on
    # the dimension). Kept beside `constraints` rather than on every constraint class; the solver never sees it. An entry whose constraint has gone is ignored
    # (see `live_label_placements`), so the many places that delete constraints need not each clear it. Persisted (additive: an older file has none).
    label_placements: dict[str, dict[str, float]] = field(default_factory=dict)
    # Which way the user reads a dimension (parity follow-ups F4, decision 10): constraint id -> "radius" / "diameter" (a circle or arc size) or "semi" / "full"
    # (an ellipse axis). Part of the dimension's label record (`PUT .../label` saves it with the placement); the stored value never changes with it, it is only
    # how the value is shown and typed. Persisted (additive); an entry whose constraint has gone is ignored (`live_label_shows`).
    label_shows: dict[str, str] = field(default_factory=dict)
    # A1: the number of every point / entity / constraint / reference dimension (id -> number) and the highest number given per kind, so a number is never
    # reused. Kept and filled by `app.sketch.numbering`; persisted (additive: an older file has none and is numbered on load in its stored order).
    numbers: dict[str, int] = field(default_factory=dict)
    number_counters: dict[str, int] = field(default_factory=dict)
    # Bug report 2026-12-16, W1: linked offsets, see `SketchOffsetGroup`. Group id -> group. Persisted (additive: an older file has none). A group
    # that is no longer whole (`offset_group_is_whole`) is ignored by the solver and dropped by `prune_offset_groups`.
    offset_groups: dict[str, SketchOffsetGroup] = field(default_factory=dict)

    def live_label_shows(self) -> dict[str, str]:
        """`label_shows` for the constraints that still exist."""
        return {cid: show for cid, show in self.label_shows.items() if cid in self.constraints and show}

    def label_record(self, constraint_id: str) -> dict[str, float | str] | None:
        """What a constraint response's `label` carries: the saved placement numbers and the `show` choice; None when there is neither."""
        record: dict[str, float | str] = dict(self.label_placements.get(constraint_id) or {})
        show = self.label_shows.get(constraint_id)
        if show:
            record["show"] = show
        return record or None

    def ensure_numbers(self) -> None:
        """See `app.sketch.numbering.ensure_numbers`."""
        _numbering.ensure_numbers(self)

    def number_of(self, item_id: str) -> int | None:
        """The number of a point / entity / constraint / reference dimension (None for the origin or an unknown id)."""
        return _numbering.number_of(self, item_id)

    def name_of(self, item_id: str) -> str | None:
        """The human name (`Line 3`, `D4`, `Origin`) of an id of this sketch, None for an id it does not have."""
        return _numbering.name_of(self, item_id)

    def describe(self, item_id: str, fallback: str = "that item") -> str:
        """`name_of` for an error text: the name, or `fallback` when the id is not in this sketch."""
        return _numbering.describe(self, item_id, fallback)

    def set_number(self, item_id: str, number: int) -> bool:
        """Restores an earlier number on a just re-created item (see `app.sketch.numbering.set_number`)."""
        return _numbering.set_number(self, item_id, number)

    def live_label_placements(self) -> dict[str, dict[str, float]]:
        """`label_placements` for the constraints that still exist."""
        return {cid: dict(placement) for cid, placement in self.label_placements.items() if cid in self.constraints and placement}

    def is_point_locked(self, point_id: str) -> bool:
        """Whether `point_id` must be treated as immobile - a live-tracked
        `external_references` Point or one covered by a user-authored
        `FixedConstraint` alike, both reported via `PointResponse.is_locked`
        so the client can exclude them from drag targeting too. The one
        client-facing distinction between the two (live-refreshed vs.
        pinned-in-place, deletable) is invisible from here - both answer
        this the same way.

        This is the single canonical predicate for "is this point fixed" -
        `solve_sketch`'s own `external_references` pinning and
        `app.document.router`'s dimension-rescale `fixed_ids` check both
        call this rather than re-deriving their own version, after the two
        were found to have drifted (the rescale check didn't know about the
        `pinned_point_ids` this replaced - see FixedConstraint's own doc
        comment). Deliberately excludes the sketch's own origin Point - that
        one is structural (exactly one per Sketch, never deletable, pinned
        unconditionally by `solve_sketch` regardless of this predicate), not
        a fact this method or any Constraint tracks."""
        if point_id in self.external_references:
            return True
        return any(
            isinstance(constraint, FixedConstraint) and point_id in constraint.fixed_point_ids
            for constraint in self.constraints.values()
        )

    def copy_state_from(self, other: "Sketch") -> None:
        """Puts `other`'s whole state onto this live object, in place - every field, so anything holding this Sketch keeps a valid reference (a
        `SketchFeature` points at it by id; the store holds it by id). Used to roll a failed Point merge back and by `PUT /sketches/{id}/state`. The
        transient `external_reference_decisions` is cleared: the next `refresh_external_references` recomputes it. Takes ownership of `other`'s
        containers, so `other` must not be used afterwards."""
        for f in fields(self):
            setattr(self, f.name, getattr(other, f.name))
        self.external_reference_decisions = {}

    def set_orientation(self, *, flip: bool, rotation_quarter_turns: int) -> None:
        """The one mutator for `flip`/`rotation_quarter_turns` - normalizes
        `rotation_quarter_turns` into `0..3` (a quarter-turn count has no
        meaningful value outside that range; -1 and 3 are the same physical
        orientation) so every reader can assume that range without its own
        modulo."""
        self.flip = flip
        self.rotation_quarter_turns = rotation_quarter_turns % 4

    def add_point(self, x: float, y: float) -> Point:
        point = Point(id=str(uuid.uuid4()), x=x, y=y)
        self.points[point.id] = point
        return point

    def add_or_reuse_point(self, x: float, y: float, *, epsilon: float = 1e-6) -> Point:
        """`add_point`, but returns an existing Point at `(x, y)` (see
        `_existing_point_at`) instead of creating a duplicate when one's
        already there - Convert Entities' own edge case (two converted Body
        edges sharing a Body vertex): reusing the same Point id is what
        keeps the two converted Lines topologically connected for
        `detect_profile`'s connectivity walk, the same reasoning
        `trim_circle`/`trim_or_extend_line` already established for
        trim/extend's own point reuse."""
        existing = self._existing_point_at(x, y, epsilon=epsilon)
        return existing if existing is not None else self.add_point(x, y)

    def add_external_vertex_reference(self, x: float, y: float, ref: ExternalVertexReference) -> Point:
        """Sketcher-roadmap Phase 4.3 v1: materializes `ref` as a real Point
        at its already-resolved-and-projected `(x, y)` (the document layer
        computes this - see `app.document.create_plane.
        resolve_external_vertex_position` - since resolving a Body vertex
        needs OCCT/Part access this Sketch itself never has), and records
        the mapping in `external_references` so `solve_sketch` pins it and
        the document layer can later refresh/validate it."""
        point = self.add_point(x, y)
        self.external_references[point.id] = ref
        return point

    def add_or_reuse_external_vertex_reference(self, x: float, y: float, ref: ExternalVertexReference) -> Point:
        """`add_external_vertex_reference`, but returns the Point already
        tracking `ref` (matched by *identity* - `ExternalVertexReference`
        is a frozen, comparable dataclass - not position) instead of
        minting a second live-linked Point for the same Body vertex twice.
        Sketcher-roadmap Phase 9 v2 (Convert Entities): this is what lets
        `app.document.router.convert_body_vertex`/`convert_body_edge` be
        re-picked idempotently, mirroring `add_or_reuse_point`'s own
        "don't duplicate" reasoning for the frozen-copy v1 case - keyed by
        the Body reference itself here, since two picks of the exact same
        vertex are unambiguously the same thing regardless of any
        floating-point position match."""
        for point_id, existing_ref in self.external_references.items():
            if existing_ref == ref and point_id in self.points:
                return self.points[point_id]
        return self.add_external_vertex_reference(x, y, ref)

    @property
    def origin_point_id(self) -> str | None:
        """The origin Point's id if it has been created (via `origin_point`)
        already, or None otherwise - unlike `origin_point`, never creates it,
        so callers that only need to special-case the origin *when present*
        (e.g. the solver pinning it in place, see solver.py) don't force its
        creation as a side effect."""
        return self._origin_point_id

    def origin_point(self) -> Point:
        """The real, addressable Point at (0, 0) in this Sketch's local
        coordinates - lazily created on first access (not at construction
        time) so that bare `Sketch(...)` construction in tests/elsewhere
        never implicitly gains a Point, and so pre-existing Sketches (from
        before this concept existed) get backfilled automatically the
        first time anyone asks for it, with no migration step needed."""
        if self._origin_point_id is None or self._origin_point_id not in self.points:
            self._origin_point_id = self.add_point(0.0, 0.0).id
        return self.points[self._origin_point_id]

    @property
    def world_axis_line_ids(self) -> frozenset[str]:
        """The ids of the axis Lines (`world_axis_lines`) that exist."""
        return frozenset(line_id for line_id in self.world_axis_lines.values() if isinstance(self.entities.get(line_id), Line))

    @property
    def origin_geometry_point_ids(self) -> frozenset[str]:
        """The origin Point (when made) and every axis Line's tip: the Points the solver always pins and no edit may move, delete or merge
        (docs/origin-scope.md 5.3). Every place that special-cases the origin asks this rather than comparing with `origin_point_id`."""
        ids = {self._origin_point_id} if self._origin_point_id is not None and self._origin_point_id in self.points else set()
        for line_id in self.world_axis_line_ids:
            ids.add(self.entities[line_id].end_point_id)  # type: ignore[attr-defined]
        return frozenset(ids)

    def is_origin_geometry(self, item_id: str) -> bool:
        """Whether `item_id` is the origin Point, an axis Line's tip or an axis Line (docs/origin-scope.md 5.2)."""
        return item_id in self.origin_geometry_point_ids or item_id in self.world_axis_line_ids

    def world_axis_of(self, item_id: str) -> str | None:
        """The world axis ("x" / "y" / "z") whose Line or tip `item_id` is, or None."""
        for axis, line_id in self.world_axis_lines.items():
            line = self.entities.get(line_id)
            if isinstance(line, Line) and item_id in (line_id, line.end_point_id):
                return axis
        return None

    def add_line(
        self,
        start_point_id: str,
        end_point_id: str | None = None,
        *,
        length: float | None = None,
        angle: float | None = None,
        construction: bool = False,
    ) -> Line:
        """Add a Line from an existing start Point to either an existing
        end Point (explicit sharing) or a new Point computed from a length
        and angle (radians from the +x axis)."""
        start = self.points[start_point_id]
        if end_point_id is None:
            end_point_id = self.add_point(
                start.x + length * math.cos(angle),
                start.y + length * math.sin(angle),
            ).id
        elif end_point_id not in self.points:
            raise KeyError(end_point_id)

        if start_point_id == end_point_id:
            raise ValueError("A line cannot start and end at the same point")

        line = Line(
            id=str(uuid.uuid4()),
            start_point_id=start_point_id,
            end_point_id=end_point_id,
            construction=construction,
        )
        self.entities[line.id] = line
        return line

    def lines(self) -> list[Line]:
        return [entity for entity in self.entities.values() if isinstance(entity, Line)]

    def add_circle(
        self,
        center_point_id: str,
        radius_point_id: str | None = None,
        *,
        radius: float | None = None,
        angle: float | None = None,
        construction: bool = False,
        shared_radius_constraint_id: str | None = None,
    ) -> Circle:
        """Add a Circle from an existing center Point to either an existing
        radius Point (explicit sharing), a new Point computed from a radius
        and angle (radians from the +x axis), or - when [angle] is omitted
        entirely alongside a bare [radius] - the centre-point circle tool's
        own mode: the new Point becomes the circle's north cardinal point
        directly (see `_add_cardinal_points`'s own doc comment) rather than
        a fifth, separately-floating Point, so it's vertically above centre
        by construction and a single radius dimension plus grounding the
        centre is enough to fully constrain the whole circle.

        The radius is a real solver constraint, not just a stored number:
        this always creates a DistanceConstraint between the center and
        radius Points (reusing the existing constraint type as-is, since a
        radius IS a distance constraint), so subsequent solves keep it
        accurate as either Point moves. It starts `provisional=True` - it
        pins the shape rigid for editing/rendering purposes, but is skipped
        by the solver's DOF accounting until the user actually confirms a
        radius value (see DistanceConstraint.provisional), so a freshly
        drawn circle correctly reports as under-constrained rather than
        fully constrained with no user-visible dimension.

        `shared_radius_constraint_id` reuses an existing center-to-radius-Point DistanceConstraint
        as this Circle's radius instead of creating a second one on the same two Points (a
        Polygon's circumscribed reference circle shares the Polygon's own radius this way, so
        there is exactly one driving dimension). The caller owns that constraint: `delete_circle`
        leaves it in place while a Polygon still uses it.
        """
        center = self.points[center_point_id]
        radius_point_is_north = radius_point_id is None and angle is None
        if radius_point_is_north:
            if radius is None:
                raise ValueError("Provide either 'radius_point_id', or 'radius' (optionally with 'angle')")
            radius_point_id = self.add_point(center.x, center.y + radius).id
            distance = radius
        elif radius_point_id is None:
            radius_point_id = self.add_point(
                center.x + radius * math.cos(angle),
                center.y + radius * math.sin(angle),
            ).id
            distance = radius
        elif radius_point_id not in self.points:
            raise KeyError(radius_point_id)
        else:
            radius_point = self.points[radius_point_id]
            distance = math.hypot(radius_point.x - center.x, radius_point.y - center.y)

        if center_point_id == radius_point_id:
            raise ValueError("A circle cannot have the same center and radius point")

        if shared_radius_constraint_id is not None:
            shared = self.constraints.get(shared_radius_constraint_id)
            if not isinstance(shared, DistanceConstraint) or {shared.point_a_id, shared.point_b_id} != {
                center_point_id,
                radius_point_id,
            }:
                raise ValueError("shared_radius_constraint_id must be a distance between the circle's center and radius Points")
            radius_constraint = shared
        else:
            radius_constraint = self.add_distance_constraint(
                center_point_id, radius_point_id, distance, provisional=True
            )
        if radius_point_is_north:
            # North already has its real radius Distance constraint (just
            # created above) - only needs the same axis-alignment pin every
            # cardinal point gets, not an EqualRadius tie back to itself.
            axis_constraint = self.add_distance_constraint(
                center_point_id, radius_point_id, 0.0, orientation=self._CARDINAL_ORIENTATIONS[0]
            )
            other_point_ids, other_constraint_ids = self._add_cardinal_points(
                center_point_id, radius_point_id, distance, skip_north=True
            )
            cardinal_point_ids = [radius_point_id, *other_point_ids]
            cardinal_constraint_ids = [axis_constraint.id, *other_constraint_ids]
        else:
            cardinal_point_ids, cardinal_constraint_ids = self._add_cardinal_points(
                center_point_id, radius_point_id, distance
            )
        circle = Circle(
            id=str(uuid.uuid4()),
            center_point_id=center_point_id,
            radius_point_id=radius_point_id,
            radius_constraint_id=radius_constraint.id,
            cardinal_point_ids=cardinal_point_ids,
            cardinal_constraint_ids=cardinal_constraint_ids,
            construction=construction,
        )
        self.entities[circle.id] = circle
        return circle

    # North/East/South/West, in that fixed order - see Circle's own
    # `cardinal_point_ids` doc comment.
    _CARDINAL_ANGLES: tuple[float, ...] = (math.pi / 2, 0.0, 3 * math.pi / 2, math.pi)
    _CARDINAL_ORIENTATIONS: tuple[Literal["horizontal", "vertical"], ...] = (
        "horizontal",  # North: pin X to match center, Y free (set by EqualRadius)
        "vertical",  # East: pin Y to match center, X free
        "horizontal",  # South
        "vertical",  # West
    )

    def _add_cardinal_points(
        self, center_point_id: str, radius_point_id: str, radius: float, *, skip_north: bool = False
    ) -> tuple[list[str], list[str]]:
        """Creates North/East/South/West Points `add_circle` gives every new
        Circle (see `Circle.cardinal_point_ids`'s own doc comment) - each
        solver-locked onto the circle at its own fixed global-axis angle via
        an `EqualRadiusConstraint` against [radius_point_id] (stays in sync
        with any later radius edit) plus a zero-value `DistanceConstraint`
        pinning it to the correct axis through center. Returns
        `(point_ids, constraint_ids)`, both in the shape
        `Circle.cardinal_point_ids`/`cardinal_constraint_ids` expect.

        [skip_north] omits North from this loop entirely - used by
        `add_circle`'s own centre-point-circle-tool mode, where
        [radius_point_id] already *is* North (real Distance constraint, no
        EqualRadius needed against itself) and this only needs to add the
        remaining East/South/West.
        """
        center = self.points[center_point_id]
        point_ids: list[str] = []
        constraint_ids: list[str] = []
        angles_orientations = list(zip(self._CARDINAL_ANGLES, self._CARDINAL_ORIENTATIONS))
        if skip_north:
            angles_orientations = angles_orientations[1:]
        for angle, orientation in angles_orientations:
            point = self.add_point(
                center.x + radius * math.cos(angle),
                center.y + radius * math.sin(angle),
            )
            equal_radius = EqualRadiusConstraint(
                id=str(uuid.uuid4()),
                center1_point_id=center_point_id,
                radius1_point_id=radius_point_id,
                center2_point_id=center_point_id,
                radius2_point_id=point.id,
            )
            self.constraints[equal_radius.id] = equal_radius
            axis_constraint = self.add_distance_constraint(
                center_point_id, point.id, 0.0, orientation=orientation
            )
            point_ids.append(point.id)
            constraint_ids.append(equal_radius.id)
            constraint_ids.append(axis_constraint.id)
        return point_ids, constraint_ids

    def circles(self) -> list[Circle]:
        return [entity for entity in self.entities.values() if isinstance(entity, Circle)]

    def add_arc(
        self,
        center_point_id: str,
        start_point_id: str,
        end_point_id: str | None = None,
        *,
        end_angle: float | None = None,
        construction: bool = False,
    ) -> Arc:
        """Add an Arc from an existing center Point and an existing start
        Point (together fixing the radius, same as Circle's center/radius
        Point pair) to either an existing end Point (explicit sharing) or
        a new Point computed from the current radius and an end angle
        (radians from the +x axis) - always placed exactly on the circle
        of that radius, mirroring add_circle's existing-vs-computed-point
        pattern.

        The start Point's distance from center becomes the Arc's one real,
        independently-editable radius DistanceConstraint; the end Point is
        tied to that same value via an EqualRadiusConstraint instead of a
        second independent DistanceConstraint - keeps the Arc circular
        under drag with a single radius dimension (see the Arc class
        docstring).
        """
        center = self.points[center_point_id]
        start = self.points[start_point_id]
        radius = math.hypot(start.x - center.x, start.y - center.y)
        if radius == 0:
            raise ValueError("An arc's start point cannot coincide with its center point")

        if end_point_id is None:
            end_point_id = self.add_point(
                center.x + radius * math.cos(end_angle),
                center.y + radius * math.sin(end_angle),
            ).id
        elif end_point_id not in self.points:
            raise KeyError(end_point_id)

        if len({center_point_id, start_point_id, end_point_id}) != 3:
            raise ValueError("An arc's center, start, and end points must all be distinct")

        radius_constraint = self.add_distance_constraint(
            center_point_id, start_point_id, radius, provisional=True
        )
        end_radius_constraint = EqualRadiusConstraint(
            id=str(uuid.uuid4()),
            center1_point_id=center_point_id,
            radius1_point_id=start_point_id,
            center2_point_id=center_point_id,
            radius2_point_id=end_point_id,
        )
        self.constraints[end_radius_constraint.id] = end_radius_constraint
        arc = Arc(
            id=str(uuid.uuid4()),
            center_point_id=center_point_id,
            start_point_id=start_point_id,
            end_point_id=end_point_id,
            radius_constraint_id=radius_constraint.id,
            end_radius_constraint_id=end_radius_constraint.id,
            construction=construction,
        )
        self.entities[arc.id] = arc
        return arc

    def arcs(self) -> list[Arc]:
        return [entity for entity in self.entities.values() if isinstance(entity, Arc)]

    def add_ellipse(
        self,
        center_point_id: str,
        major_point_id: str | None = None,
        *,
        major_radius: float | None = None,
        angle: float | None = None,
        minor_radius: float,
        construction: bool = False,
    ) -> Ellipse:
        """Add an Ellipse from an existing center Point to either an
        existing major-axis Point (explicit sharing) or a new Point
        computed from a major radius and angle (radians from the +x axis),
        mirroring add_circle's existing-vs-computed-point pattern.

        `minor_radius` places a new minor-axis Point exactly perpendicular
        to the major axis (never an explicit-sharing option - there is no
        pre-existing minor-axis Point a caller could already know the id
        of). Both axis Points get their own real DistanceConstraint to
        center; a second Point per axis, placed diametrically opposite and
        pinned there via AtMidpointConstraint (center = the midpoint of the
        full tip-to-tip axis Line), gives each axis a real, full-diameter
        construction Line with a Point at all 4 axis/ellipse intersections
        (see the Ellipse class docstring) - tied together by a
        PerpendicularConstraint so both axes stay perpendicular under drag.
        """
        center = self.points[center_point_id]
        if major_point_id is None:
            major_point_id = self.add_point(
                center.x + major_radius * math.cos(angle),
                center.y + major_radius * math.sin(angle),
            ).id
            distance = major_radius
            major_angle = angle
        elif major_point_id not in self.points:
            raise KeyError(major_point_id)
        else:
            major_point = self.points[major_point_id]
            distance = math.hypot(major_point.x - center.x, major_point.y - center.y)
            major_angle = math.atan2(major_point.y - center.y, major_point.x - center.x)

        if center_point_id == major_point_id:
            raise ValueError("An ellipse cannot have the same center and major-axis point")
        if minor_radius <= 0:
            raise ValueError("An ellipse's minor radius must be positive")
        if minor_radius > distance:
            raise ValueError("An ellipse's minor radius cannot exceed its major radius")

        minor_angle = major_angle + math.pi / 2
        minor_point_id = self.add_point(
            center.x + minor_radius * math.cos(minor_angle),
            center.y + minor_radius * math.sin(minor_angle),
        ).id
        major_point_neg_id = self.add_point(
            center.x - distance * math.cos(major_angle),
            center.y - distance * math.sin(major_angle),
        ).id
        minor_point_neg_id = self.add_point(
            center.x - minor_radius * math.cos(minor_angle),
            center.y - minor_radius * math.sin(minor_angle),
        ).id

        major_constraint = self.add_distance_constraint(
            center_point_id, major_point_id, distance, provisional=True
        )
        minor_constraint = self.add_distance_constraint(
            center_point_id, minor_point_id, minor_radius, provisional=True
        )
        major_axis_line = self.add_line(major_point_neg_id, major_point_id, construction=True)
        minor_axis_line = self.add_line(minor_point_neg_id, minor_point_id, construction=True)
        major_midpoint = self.add_at_midpoint_constraint(center_point_id, major_axis_line.id)
        minor_midpoint = self.add_at_midpoint_constraint(center_point_id, minor_axis_line.id)
        perpendicular = self.add_perpendicular_constraint(major_axis_line.id, minor_axis_line.id)

        ellipse = Ellipse(
            id=str(uuid.uuid4()),
            center_point_id=center_point_id,
            major_point_id=major_point_id,
            major_point_neg_id=major_point_neg_id,
            major_constraint_id=major_constraint.id,
            major_midpoint_constraint_id=major_midpoint.id,
            minor_point_id=minor_point_id,
            minor_point_neg_id=minor_point_neg_id,
            minor_constraint_id=minor_constraint.id,
            minor_midpoint_constraint_id=minor_midpoint.id,
            major_axis_line_id=major_axis_line.id,
            minor_axis_line_id=minor_axis_line.id,
            perpendicular_constraint_id=perpendicular.id,
            construction=construction,
        )
        self.entities[ellipse.id] = ellipse
        return ellipse

    def ellipses(self) -> list[Ellipse]:
        return [entity for entity in self.entities.values() if isinstance(entity, Ellipse)]

    def add_ellipse_arc(
        self,
        center_point_id: str,
        major_point_id: str,
        minor_radius: float,
        start_angle: float,
        end_angle: float,
        *,
        construction: bool = False,
        existing_start_point_id: str | None = None,
        existing_end_point_id: str | None = None,
    ) -> EllipseArc:
        """Add a partial ellipse from an existing centre Point and an
        existing major-axis Point (together fixing the major radius and
        rotation, same as add_ellipse's own major-axis Point), a minor
        radius, and a start/end angle pair - both radians in the ellipse's
        own *parametric* frame (0 at the major axis, increasing counter-
        clockwise; see EllipseArc.local_angle) - used only to compute
        where to place new start/end Points exactly on that ellipse's
        curve, mirroring add_arc's own end_angle parameter. Like Arc, the
        angles themselves are never stored - only the Points' own solved
        positions are the source of truth from here on.

        `existing_start_point_id`/`existing_end_point_id` - `add_arc`'s own
        "explicit sharing" pattern for its end Point, extended to both ends
        here since neither is otherwise tied to an existing Point the way
        Arc's own start (its radius-defining Point) always is: when given,
        reuses that Point instead of creating a new one at the computed
        angle - the caller is responsible for it already sitting exactly on
        the curve at that angle (`trim_ellipse` is the only caller that
        does; every other caller leaves both None).
        """
        center = self.points[center_point_id]
        if major_point_id not in self.points:
            raise KeyError(major_point_id)
        if center_point_id == major_point_id:
            raise ValueError("An ellipse arc cannot have the same centre and major-axis point")
        major_point = self.points[major_point_id]
        major_radius = math.hypot(major_point.x - center.x, major_point.y - center.y)
        if major_radius == 0:
            raise ValueError("An ellipse arc's major-axis point cannot coincide with its centre point")
        if minor_radius <= 0:
            raise ValueError("An ellipse arc's minor radius must be positive")
        if minor_radius > major_radius:
            raise ValueError("An ellipse arc's minor radius cannot exceed its major radius")
        if math.isclose(start_angle % (2 * math.pi), end_angle % (2 * math.pi), abs_tol=1e-9):
            raise ValueError("An ellipse arc's start and end angles cannot coincide")

        rotation = math.atan2(major_point.y - center.y, major_point.x - center.x)
        minor_angle = rotation + math.pi / 2
        minor_point_id = self.add_point(
            center.x + minor_radius * math.cos(minor_angle),
            center.y + minor_radius * math.sin(minor_angle),
        ).id

        def _point_on_ellipse(local_angle: float) -> tuple[float, float]:
            ca, sa = math.cos(rotation), math.sin(rotation)
            u = major_radius * math.cos(local_angle)
            v = minor_radius * math.sin(local_angle)
            return (center.x + u * ca - v * sa, center.y + u * sa + v * ca)

        if existing_start_point_id is not None:
            if existing_start_point_id not in self.points:
                raise KeyError(existing_start_point_id)
            start_point_id = existing_start_point_id
        else:
            start_x, start_y = _point_on_ellipse(start_angle)
            start_point_id = self.add_point(start_x, start_y).id
        if existing_end_point_id is not None:
            if existing_end_point_id not in self.points:
                raise KeyError(existing_end_point_id)
            end_point_id = existing_end_point_id
        else:
            end_x, end_y = _point_on_ellipse(end_angle)
            end_point_id = self.add_point(end_x, end_y).id

        major_constraint = self.add_distance_constraint(
            center_point_id, major_point_id, major_radius, provisional=True
        )
        minor_constraint = self.add_distance_constraint(
            center_point_id, minor_point_id, minor_radius, provisional=True
        )
        major_axis_line = self.add_line(center_point_id, major_point_id, construction=True)
        minor_axis_line = self.add_line(center_point_id, minor_point_id, construction=True)
        perpendicular = self.add_perpendicular_constraint(major_axis_line.id, minor_axis_line.id)

        # Generated up front so the two PointOnEllipseConstraint instances
        # below can reference it as their own `ellipse_id` - see
        # EllipseArc's own docstring for why that field means "the entity
        # this Point lies on the curve of" in general, not specifically an
        # `Ellipse` instance.
        arc_id = str(uuid.uuid4())
        start_on_ellipse = PointOnEllipseConstraint(
            id=str(uuid.uuid4()),
            point_id=start_point_id,
            ellipse_id=arc_id,
            center_point_id=center_point_id,
            major_point_id=major_point_id,
            minor_point_id=minor_point_id,
        )
        end_on_ellipse = PointOnEllipseConstraint(
            id=str(uuid.uuid4()),
            point_id=end_point_id,
            ellipse_id=arc_id,
            center_point_id=center_point_id,
            major_point_id=major_point_id,
            minor_point_id=minor_point_id,
        )
        self.constraints[start_on_ellipse.id] = start_on_ellipse
        self.constraints[end_on_ellipse.id] = end_on_ellipse

        ellipse_arc = EllipseArc(
            id=arc_id,
            center_point_id=center_point_id,
            major_point_id=major_point_id,
            minor_point_id=minor_point_id,
            start_point_id=start_point_id,
            end_point_id=end_point_id,
            major_constraint_id=major_constraint.id,
            minor_constraint_id=minor_constraint.id,
            major_axis_line_id=major_axis_line.id,
            minor_axis_line_id=minor_axis_line.id,
            perpendicular_constraint_id=perpendicular.id,
            start_on_ellipse_constraint_id=start_on_ellipse.id,
            end_on_ellipse_constraint_id=end_on_ellipse.id,
            construction=construction,
        )
        self.entities[ellipse_arc.id] = ellipse_arc
        return ellipse_arc

    def ellipse_arcs(self) -> list[EllipseArc]:
        return [entity for entity in self.entities.values() if isinstance(entity, EllipseArc)]

    def add_polygon(
        self,
        center_point_id: str,
        first_vertex_point_id: str,
        sides: int,
        *,
        construction: bool = False,
        reference_circles: bool = False,
    ) -> Polygon:
        """Add a regular Polygon from an existing center Point and an
        existing first-vertex Point (together fixing the circumradius and
        rotation, same as Arc's center/start pair) - every other vertex is
        computed here (same regular-polygon math the client's own
        `_polygonVertices` ghost-preview uses: `center + radius *
        (cos(baseAngle + 2*pi*i/sides), sin(...))`, `baseAngle` being the
        first vertex's own angle from center) and created as a brand new
        Point, mirroring Arc's own `end_angle` path - there is no existing-
        Point-sharing option for these, since a regular polygon's other
        vertices can only ever come from its own creation.

        `reference_circles` (on-device feedback: "the 2 construction
        circles should be drawn and visible to the user to dimension and
        use in the sketch") additionally creates two real, ordinary
        construction Circles via `add_circle` - a circumscribed one sharing
        this Polygon's own center/first-vertex Points directly (so it
        tracks the Polygon's own radius automatically, no extra constraint
        needed), and an inscribed one at the mathematically exact inradius
        (`circumradius * cos(pi / sides)`), tied to the first edge Line via
        a real TangentConstraint so it stays correctly sized under drag
        too. Both are ordinary Circles in every other respect - selectable,
        dimensionable, deletable independently of the Polygon.

        See the Polygon class docstring for what the constraint chain does
        and why."""
        if sides < 3:
            raise ValueError("A polygon must have at least 3 sides")
        center = self.points[center_point_id]
        first_vertex = self.points[first_vertex_point_id]
        radius = math.hypot(first_vertex.x - center.x, first_vertex.y - center.y)
        if radius == 0:
            raise ValueError("A polygon's first vertex cannot coincide with its center point")
        base_angle = math.atan2(first_vertex.y - center.y, first_vertex.x - center.x)

        vertex_point_ids = [first_vertex_point_id]
        for i in range(1, sides):
            angle = base_angle + 2 * math.pi * i / sides
            vertex_point_ids.append(
                self.add_point(center.x + radius * math.cos(angle), center.y + radius * math.sin(angle)).id
            )

        line_ids = [
            self.add_line(vertex_point_ids[i], vertex_point_ids[(i + 1) % sides]).id for i in range(sides)
        ]

        # Provisional: pins the shape rigid for editing/rendering, but the
        # solver skips it until the user confirms a real radius value (see
        # DistanceConstraint.provisional) - the polygon tool is a shortcut,
        # not itself a dimensioning action.
        radius_constraint = self.add_distance_constraint(
            center_point_id, first_vertex_point_id, radius, provisional=True
        )
        equal_radius_constraint_ids = [
            self.add_equal_radius_constraint_from_points(
                center_point_id, first_vertex_point_id, center_point_id, vertex_point_ids[i]
            ).id
            for i in range(1, sides)
        ]

        # Bug fix (on-device feedback: an "across flats" LineDistance
        # dimension between two opposite edges reported the whole Polygon
        # as over-constrained, root-caused to this chain's own baked-in
        # redundancy - see the Polygon class's own docstring): each
        # `radial_line_ids[i]` is a real (never user-facing) construction
        # Line from center to `vertex_point_ids[i]`, giving AngleConstraint
        # a real entity pair to pin the *central* angle between consecutive
        # vertices directly (`radial_line_ids[i]` to `radial_line_ids[i+1]`,
        # `360/sides` degrees apart) - unlike the *edge*-to-edge exterior
        # angle an earlier design pinned instead, which only constrains the
        # *average* of each pair of neighbouring vertex-to-vertex arcs, not
        # each individually. That gap matters: confirmed directly against
        # the real solver (a battery of modest single-vertex drags across
        # side counts 3-12, anchored and re-solved, matching this module's
        # own regular-hexagon convergence test's realistic drag scale) that
        # the edge-based version regularly converges to a genuinely
        # non-regular alternating-arc solution that still satisfies equal
        # radii and every edge-pair's own exterior angle (a real, if
        # subtler, degenerate branch than the "equal-length + equal-radius
        # alone" one already known and guarded against below) - the
        # central-angle version tested cleanly (zero failures) across the
        # same battery. Equal radii (above) + equal central angles (below)
        # alone fully and non-redundantly determine a regular polygon - no
        # further per-edge EqualLengthConstraint needed (equal edge length
        # follows automatically, the same "driving circle + equal angular
        # spacing" shape a regular polygon is conventionally built from in
        # other parametric CAD kernels).
        radial_line_ids = [
            self.add_line(center_point_id, vertex_point_ids[i], construction=True).id for i in range(sides)
        ]
        exterior_angle_degrees = 360.0 / sides
        angle_constraint_ids = [
            self.add_angle_constraint(radial_line_ids[i], radial_line_ids[i + 1], exterior_angle_degrees).id
            for i in range(sides - 1)
        ]

        circumscribed_circle_id = None
        inscribed_circle_id = None
        inscribed_tangent_constraint_id = None
        if reference_circles:
            circumscribed_circle_id = self.add_circle(
                center_point_id=center_point_id,
                radius_point_id=first_vertex_point_id,
                construction=True,
                shared_radius_constraint_id=radius_constraint.id,
            ).id
            inradius = radius * math.cos(math.pi / sides)
            inscribed = self.add_circle(center_point_id=center_point_id, radius=inradius, construction=True)
            inscribed_tangent_constraint_id = self.add_tangent_constraint(inscribed.id, line_ids[0]).id
            inscribed_circle_id = inscribed.id

        polygon = Polygon(
            id=str(uuid.uuid4()),
            center_point_id=center_point_id,
            vertex_point_ids=vertex_point_ids,
            line_ids=line_ids,
            radial_line_ids=radial_line_ids,
            radius_constraint_id=radius_constraint.id,
            equal_radius_constraint_ids=equal_radius_constraint_ids,
            angle_constraint_ids=angle_constraint_ids,
            sides=sides,
            construction=construction,
            circumscribed_circle_id=circumscribed_circle_id,
            inscribed_circle_id=inscribed_circle_id,
            inscribed_tangent_constraint_id=inscribed_tangent_constraint_id,
        )
        self.entities[polygon.id] = polygon
        return polygon

    def polygons(self) -> list[Polygon]:
        return [entity for entity in self.entities.values() if isinstance(entity, Polygon)]

    def add_slot(
        self,
        center1_point_id: str,
        center2_point_id: str,
        radius: float,
        *,
        construction: bool = False,
    ) -> Slot:
        """Add a Slot from two existing centre Points and a radius (the
        perpendicular distance from the centreline to each straight side -
        also each end cap's own Arc radius) - together fixing the whole
        shape, same as `add_polygon`'s center+first-vertex pair. Mirrors
        `SketchController._clickSlotTool`'s own construction exactly (see
        `_slotCorners`'s doc comment for the corner-pairing geometry and
        the Slot class docstring for the constraint chain) - this just
        does it atomically, server-side, instead of across ~8 client-
        orchestrated calls.

        See the Slot class docstring for what the constraint chain does
        and why."""
        center1 = self.points[center1_point_id]
        center2 = self.points[center2_point_id]
        dx = center2.x - center1.x
        dy = center2.y - center1.y
        length = math.hypot(dx, dy)
        if length == 0:
            raise ValueError("A slot's centreline cannot have zero length")
        if radius <= 0:
            raise ValueError("A slot's radius must be positive")
        dir_x, dir_y = dx / length, dy / length
        normal_x, normal_y = -dir_y, dir_x

        a = self.add_point(center1.x + normal_x * radius, center1.y + normal_y * radius)
        b = self.add_point(center1.x - normal_x * radius, center1.y - normal_y * radius)
        c = self.add_point(center2.x - normal_x * radius, center2.y - normal_y * radius)
        d = self.add_point(center2.x + normal_x * radius, center2.y + normal_y * radius)

        centerline = self.add_line(center1_point_id, center2_point_id, construction=True)
        arc1 = self.add_arc(center1_point_id, a.id, b.id)
        line1 = self.add_line(b.id, c.id)
        arc2 = self.add_arc(center2_point_id, c.id, d.id)
        line2 = self.add_line(d.id, a.id)

        # A Slot should carry a single editable radius dimension, not one
        # per end-cap Arc - arc2's own provisional radius DistanceConstraint
        # (from its own add_arc call) is deleted: the shape's own set (below)
        # gives arc2 arc1's radius, and arc1's provisional radius stays the
        # one visible/editable dimension (see the Slot class docstring).
        self.constraints.pop(arc2.radius_constraint_id, None)
        # The independent set (Slot class docstring, plan 4d).
        chord1 = self.add_line(a.id, b.id, construction=True)
        chord2 = self.add_line(c.id, d.id, construction=True)
        chord_constraint_ids = [
            self.add_point_on_line_constraint(center1_point_id, chord1.id).id,
            self.add_perpendicular_constraint(chord1.id, centerline.id).id,
            self.add_point_on_line_constraint(center2_point_id, chord2.id).id,
        ]
        parallel_constraint_ids = [self.add_parallel_constraint(line1.id, centerline.id).id]
        equal_length_constraint_ids = [self.add_equal_length_constraint(line1.id, centerline.id).id]

        slot = Slot(
            id=str(uuid.uuid4()),
            center1_point_id=center1_point_id,
            center2_point_id=center2_point_id,
            centerline_id=centerline.id,
            arc1_id=arc1.id,
            arc2_id=arc2.id,
            line1_id=line1.id,
            line2_id=line2.id,
            a_point_id=a.id,
            b_point_id=b.id,
            c_point_id=c.id,
            d_point_id=d.id,
            radius_constraint_id=arc1.radius_constraint_id,
            equal_radius_constraint_ids=[arc1.end_radius_constraint_id, arc2.end_radius_constraint_id],
            parallel_constraint_ids=parallel_constraint_ids,
            chord1_id=chord1.id,
            chord2_id=chord2.id,
            chord_constraint_ids=chord_constraint_ids,
            equal_length_constraint_ids=equal_length_constraint_ids,
            construction=construction,
        )
        self.entities[slot.id] = slot
        return slot

    def slots(self) -> list[Slot]:
        return [entity for entity in self.entities.values() if isinstance(entity, Slot)]

    def add_rectangle(
        self,
        corner_point_ids: list[str],
        *,
        axis_aligned: bool = True,
        construction: bool = False,
    ) -> Rectangle:
        """Add a Rectangle from four existing corner Points, in order
        (`corner0 -> corner1 -> corner2 -> corner3 -> corner0`) - the
        client always resolves/places all four itself first (the same
        snap-to-existing-point logic every other tool's own taps already
        use - see `SketchController._pointIdAt`), exactly as it always has
        for the Rectangle tool's own corner taps, so there's no coordinate
        math to duplicate server-side: this only wires up the 4 edge Lines
        and the constraint chain that makes them stay rectangular.

        [axis_aligned] selects which chain (see the Rectangle class's own
        docstring): `True` (the two-corner/centre-corner tools) pins each
        edge Horizontal/Vertical in turn and adds a real centre Point tied
        to one diagonal via a single AtMidpointConstraint; `False` (the
        three-point tool, which can produce a rotated result) pins each
        consecutive edge pair Perpendicular instead, with no centre Point
        at all.
        """
        if len(corner_point_ids) != 4:
            raise ValueError("A rectangle needs exactly 4 corner Points")
        if len(set(corner_point_ids)) != 4:
            raise ValueError("A rectangle's 4 corner Points must all be distinct")
        for point_id in corner_point_ids:
            if point_id not in self.points:
                raise KeyError(point_id)

        p0, p1, p2, p3 = corner_point_ids
        line0 = self.add_line(p0, p1)
        line1 = self.add_line(p1, p2)
        line2 = self.add_line(p2, p3)
        line3 = self.add_line(p3, p0)
        line_ids = [line0.id, line1.id, line2.id, line3.id]

        center_point_id: str | None = None
        diagonal_line_id: str | None = None
        diagonal2_line_id: str | None = None
        midpoint_constraint_id: str | None = None
        if axis_aligned:
            axis_constraint_ids = [
                self.add_horizontal_constraint(line0.id).id,
                self.add_vertical_constraint(line1.id).id,
                self.add_horizontal_constraint(line2.id).id,
                self.add_vertical_constraint(line3.id).id,
            ]
            diagonal = self.add_line(p0, p2, construction=True)
            diagonal_line_id = diagonal.id
            diagonal2 = self.add_line(p1, p3, construction=True)
            diagonal2_line_id = diagonal2.id
            corner0 = self.points[p0]
            corner1 = self.points[p1]
            corner2 = self.points[p2]
            corner3 = self.points[p3]
            center = self.add_point(
                (corner0.x + corner1.x + corner2.x + corner3.x) / 4,
                (corner0.y + corner1.y + corner2.y + corner3.y) / 4,
            )
            center_point_id = center.id
            # Bug-fix round 2 (see SketchController._buildRectangle's own
            # doc comment): only one AtMidpoint constraint, not two - both
            # diagonals share the same true midpoint once the H/V
            # constraints above hold, so a second one pinning the same
            # centre Point to the *other* diagonal is mathematically
            # redundant in a way that makes py-slvs fail to converge
            # outright, not just harmlessly so - diagonal2 stays purely a
            # construction visual, same as the client always drew it.
            midpoint_constraint_id = self.add_at_midpoint_constraint(center.id, diagonal.id).id
        else:
            axis_constraint_ids = [
                self.add_perpendicular_constraint(line0.id, line1.id).id,
                self.add_perpendicular_constraint(line1.id, line2.id).id,
                self.add_perpendicular_constraint(line2.id, line3.id).id,
            ]

        rectangle = Rectangle(
            id=str(uuid.uuid4()),
            corner_point_ids=list(corner_point_ids),
            line_ids=line_ids,
            axis_aligned=axis_aligned,
            axis_constraint_ids=axis_constraint_ids,
            center_point_id=center_point_id,
            diagonal_line_id=diagonal_line_id,
            diagonal2_line_id=diagonal2_line_id,
            midpoint_constraint_id=midpoint_constraint_id,
            construction=construction,
        )
        self.entities[rectangle.id] = rectangle
        return rectangle

    def rectangles(self) -> list[Rectangle]:
        return [entity for entity in self.entities.values() if isinstance(entity, Rectangle)]

    def add_spline(self, through_point_ids: list[str], *, construction: bool = False) -> Spline:
        """Add a Spline through 2+ existing Points, creating 2 control-
        handle Points per segment (a straight-line-looking 1/3-offset
        initial placement along each segment's own chord - a reasonable
        starting shape before the next solve pulls it, via the
        `SplineTangentConstraint`s created below, into a properly
        tangent-continuous curve) plus one `SplineTangentConstraint` per
        interior through-point. See the Spline class's own docstring for
        why this is built on py-slvs's real cubic-curve primitive rather
        than the plain-Points-only approach every other curved entity here
        uses.
        """
        if len(through_point_ids) < 2:
            raise ValueError("A spline needs at least 2 through-points")
        if len(set(through_point_ids)) != len(through_point_ids):
            raise ValueError("A spline's through-points must all be distinct")
        for point_id in through_point_ids:
            if point_id not in self.points:
                raise KeyError(point_id)

        control_point_ids: list[str] = []
        segments: list[tuple[str, str, str, str]] = []
        for start_id, end_id in zip(through_point_ids, through_point_ids[1:]):
            start = self.points[start_id]
            end = self.points[end_id]
            control1 = self.add_point(
                start.x + (end.x - start.x) / 3, start.y + (end.y - start.y) / 3
            )
            control2 = self.add_point(
                start.x + (end.x - start.x) * 2 / 3, start.y + (end.y - start.y) * 2 / 3
            )
            control_point_ids.append(control1.id)
            control_point_ids.append(control2.id)
            segments.append((start_id, control1.id, control2.id, end_id))

        spline_id = str(uuid.uuid4())
        tangent_constraint_ids: list[str] = []
        for segment_a, segment_b in zip(segments, segments[1:]):
            constraint = SplineTangentConstraint(
                id=str(uuid.uuid4()),
                spline_id=spline_id,
                segment_a_p0=segment_a[0],
                segment_a_p1=segment_a[1],
                segment_a_p2=segment_a[2],
                segment_a_p3=segment_a[3],
                segment_b_p0=segment_b[0],
                segment_b_p1=segment_b[1],
                segment_b_p2=segment_b[2],
                segment_b_p3=segment_b[3],
            )
            self.constraints[constraint.id] = constraint
            tangent_constraint_ids.append(constraint.id)

        spline = Spline(
            id=spline_id,
            through_point_ids=list(through_point_ids),
            control_point_ids=control_point_ids,
            tangent_constraint_ids=tangent_constraint_ids,
            construction=construction,
        )
        self.entities[spline.id] = spline
        return spline

    def splines(self) -> list[Spline]:
        return [entity for entity in self.entities.values() if isinstance(entity, Spline)]

    def add_text(
        self,
        content: str,
        font: str,
        size: float,
        anchor_point_id: str,
        *,
        rotation_degrees: float = 0.0,
        construction: bool = False,
    ) -> TextEntity:
        """Add a Text entity anchored to an existing Point. `content`/
        `font`/`size` validation (non-empty, allow-listed font, positive
        size) happens in `app.sketch.text_geometry.text_to_shape`, called
        lazily wherever the Text's actual geometry is needed (profile
        detection, extrude, the preview-outline endpoint) rather than
        here - this mirrors every other `add_*` here only validating what
        it can cheaply check up front (the anchor Point's existence), not
        pre-flighting a call to what's ultimately a fairly expensive OCCT
        conversion just to validate input at creation time.
        """
        if anchor_point_id not in self.points:
            raise KeyError(anchor_point_id)

        text = TextEntity(
            id=str(uuid.uuid4()),
            content=content,
            font=font,
            size=size,
            anchor_point_id=anchor_point_id,
            rotation_degrees=rotation_degrees,
            construction=construction,
        )
        self.entities[text.id] = text
        return text

    def texts(self) -> list[TextEntity]:
        return [entity for entity in self.entities.values() if isinstance(entity, TextEntity)]

    def delete_line(self, line_id: str) -> list[str]:
        """Remove a Line. Its own endpoint Points are pruned automatically
        if nothing else still needs them (`_prune_orphaned_points`) - never
        touched if still shared with another Line/entity/Constraint (on-
        device feedback: "when deleting lines... I end up with floating,
        redundant points"). Returns the ids of any Points actually
        removed, so a caller can drop them from its own cache too."""
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        if line_id in self.world_axis_line_ids:
            raise ValueError(f"Cannot delete the sketch's {self.world_axis_of(line_id).upper()} axis")
        candidates = self._entity_defining_point_ids(line)
        del self.entities[line_id]
        return self._prune_orphaned_points(candidates)

    # Sketcher-roadmap Phase 11: a sane bound on how far a trim/extend
    # target can be from where the Line currently ends, in sketch units -
    # guards against a genuinely-but-uselessly-distant result from a
    # near-parallel target (the same "wildly distant, useless result"
    # concern `sketch_canvas.dart`'s own `_maxAngleIntersectionDistance`
    # constant already guards against for the angle-ghost arc, just in
    # sketch space here rather than screen pixels).
    _TRIM_MAX_DISTANCE = 10000.0

    def trim_or_extend_line(self, line_id: str, moved_point_id: str) -> tuple[Line, Point, bool]:
        """Trims `line_id` back to, or extends it out to reach, the nearest
        Line/Circle/Arc it crosses - the same operation either way (see
        `app.sketch.router`'s trim endpoint doc comment): only whether the
        found intersection lies inside or outside the Line's current span
        differs, and this method doesn't need to know which case it is
        either.

        `moved_point_id` identifies which of the Line's own two endpoints
        is being adjusted - the *other* end stays fixed and anchors the
        direction searched along, from the fixed end through and beyond
        the moved end (never back past the fixed end - a trim/extend that
        would need to flip the Line's own direction makes no sense). Every
        other Line/Circle/Arc entity in the Sketch is checked for a
        crossing against that direction, always against each target's own
        actual, finite extent (a Line's real segment, an Arc's real sweep)
        - never another entity's own infinite extension. Among valid
        candidates within `_TRIM_MAX_DISTANCE` of the current position, the
        one nearest it wins - the standard CAD "nearest to where you
        already are" trim/extend convention, naturally covering both
        directions (a nearer candidate trims the Line shorter; a farther
        one, beyond the current end, extends it).

        Splines/Ellipses are never intersection targets (see
        `app.sketch.intersections`'s own module doc comment - no
        closed-form solve without curve-specific root-finding, out of
        scope for v1), and only a Line can be the entity trimmed/extended
        at all - trimming an Arc/Circle's own sweep would need to redefine
        that entity's own topology (its start/end Points, its
        EqualRadiusConstraint chain), a materially bigger problem than
        repointing one end of a Line, deliberately deferred rather than
        half-built here.

        Raises `KeyError` if `line_id` isn't a Line, `ValueError` if
        `moved_point_id` isn't one of its own two endpoints or the Line
        belongs to a Polygon (trimming one edge out from under a regular
        Polygon's own rigid constraint chain needs real entity-demotion
        support this doesn't have yet - a v1 scope decision, rejected
        rather than silently corrupting the Polygon's own bookkeeping), or
        `NoIntersectionFoundError` (itself a `ValueError` subclass) if no
        valid intersection is found within range at all - a real, expected
        outcome a caller should surface distinctly from every other case
        here (see the router's own 400 vs
        422 split).

        Returns `(line, moved_point, created_new_point)` - `moved_point` is
        always a real Point at the new position (`line.start_point_id`/
        `line.end_point_id` already reflects it); `created_new_point` is
        True when `moved_point_id`'s original Point was shared with other
        geometry/constraints - moving it in place would have silently
        dragged whatever else referenced it, exactly the class of bug
        `add_polygon`'s own history already went through several rounds
        fixing - so a fresh Point was created at the new position and only
        this Line's own end repointed to it, leaving the original Point
        exactly where it was (see `_point_deletion_blocker`'s own doc
        comment on its `exclude_entity_id` parameter, reused here for the
        same "is this Point shared" question).
        """
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        if moved_point_id == line.start_point_id:
            fixed_point_id = line.end_point_id
        elif moved_point_id == line.end_point_id:
            fixed_point_id = line.start_point_id
        else:
            raise ValueError(f"{self.describe(moved_point_id)} is not an endpoint of {self.describe(line_id)}")
        for entity in self.entities.values():
            if isinstance(entity, Polygon) and line_id in entity.line_ids:
                raise ValueError(f"Cannot trim/extend {self.describe(line_id)} - it is an edge of {self.describe(entity.id)}")

        fixed_point = self.points[fixed_point_id]
        moved_point = self.points[moved_point_id]
        fixed_xy = (fixed_point.x, fixed_point.y)
        moved_xy = (moved_point.x, moved_point.y)
        line_length = math.hypot(moved_xy[0] - fixed_xy[0], moved_xy[1] - fixed_xy[1])
        if line_length < 1e-9:
            raise ValueError(f"Cannot trim/extend {self.describe(line_id)}: it has no length")
        current_t = 1.0  # by construction: fixed_xy + 1.0 * (moved_xy - fixed_xy) == moved_xy

        candidates: list[tuple[float, tuple[float, float]]] = []
        for entity in self.entities.values():
            if entity.id == line_id:
                continue
            if isinstance(entity, Line):
                other_start = self.points[entity.start_point_id]
                other_end = self.points[entity.end_point_id]
                hit = line_vs_segment(
                    fixed_xy,
                    moved_xy,
                    (other_start.x, other_start.y),
                    (other_end.x, other_end.y),
                    clip=entity.id not in self.world_axis_line_ids,  # an axis Line is the whole axis (docs/origin-scope.md 5.1)
                )
                if hit is not None:
                    candidates.append(hit)
            elif isinstance(entity, Circle):
                center = self.points[entity.center_point_id]
                candidates.extend(
                    line_vs_circle(fixed_xy, moved_xy, (center.x, center.y), entity.radius(self.points))
                )
            elif isinstance(entity, Arc):
                center = self.points[entity.center_point_id]
                start = self.points[entity.start_point_id]
                end = self.points[entity.end_point_id]
                candidates.extend(
                    line_vs_arc(
                        fixed_xy,
                        moved_xy,
                        (center.x, center.y),
                        entity.radius(self.points),
                        (start.x, start.y),
                        (end.x, end.y),
                    )
                )

        valid = []
        for t, point in candidates:
            if t <= 1e-6 or abs(t - current_t) <= 1e-9:
                continue  # behind the fixed end, or exactly the current position - not a real target
            if abs(t - current_t) * line_length > self._TRIM_MAX_DISTANCE:
                continue
            valid.append((t, point))
        if not valid:
            raise NoIntersectionFoundError(f"No intersection found to trim/extend {self.describe(line_id)} to")
        _, best_point = min(valid, key=lambda candidate: abs(candidate[0] - current_t))

        # On-device feedback (closed-profile bug fix): see
        # `_existing_point_at`'s own doc comment - `best_point` is a purely
        # geometric target, with no awareness on its own of whether some
        # other entity's Point already sits there (e.g. trimming/extending
        # this Line to meet a Circle that itself gets trimmed at the very
        # same spot later). Looked up before mutating anything, so there's
        # nothing to accidentally self-match. Reuses that existing Point's
        # own id directly (the same "explicit sharing" pattern `add_line`/
        # `add_arc` already document) rather than creating a new Point and
        # tying the two together with a CoincidentConstraint - a real, if
        # subtle, difference: a constraint-tied pair is still two distinct
        # Point ids that only `app.sketch.profile`'s own canonicalization
        # treats as one graph node, and `app.document.extrude.
        # wire_for_profile`'s Arc branch deliberately does *not* go through
        # that canonicalization (it always builds an Arc edge from the
        # entity's own literal start/end Point, on purpose - see that
        # branch's own comment) - so a constraint-tied Arc endpoint and its
        # neighbouring Line's own (canonicalized) endpoint could resolve to
        # two different-but-coincident OCC vertices instead of one shared
        # one. Sharing the literal Point id sidesteps that gap entirely.
        if self._point_deletion_blocker(moved_point_id, exclude_entity_id=line_id) is not None:
            existing = self._existing_point_at(*best_point)
            new_point = existing if existing is not None else self.add_point(*best_point)
            if moved_point_id == line.start_point_id:
                line.start_point_id = new_point.id
            else:
                line.end_point_id = new_point.id
            return (line, new_point, True)
        existing = self._existing_point_at(*best_point, exclude_ids=frozenset({moved_point_id}))
        if existing is not None:
            if moved_point_id == line.start_point_id:
                line.start_point_id = existing.id
            else:
                line.end_point_id = existing.id
            return (line, existing, True)
        moved_point.x, moved_point.y = best_point
        return (line, moved_point, False)

    def _line_candidates_against(self, a_xy: tuple[float, float], b_xy: tuple[float, float], exclude_id: str):
        """Every `(t, point)` where some other entity crosses the *infinite*
        line through `a_xy`/`b_xy`, `t` the parameter along `a_xy -> b_xy` -
        the exact candidate-gathering loop `trim_or_extend_line` already
        used, factored out so [split_trim_line] can reuse it unmodified
        rather than duplicating it."""
        candidates: list[tuple[float, tuple[float, float]]] = []
        for entity in self.entities.values():
            if entity.id == exclude_id:
                continue
            if isinstance(entity, Line):
                other_start = self.points[entity.start_point_id]
                other_end = self.points[entity.end_point_id]
                hit = line_vs_segment(
                    a_xy, b_xy, (other_start.x, other_start.y), (other_end.x, other_end.y), clip=entity.id not in self.world_axis_line_ids
                )
                if hit is not None:
                    candidates.append(hit)
            elif isinstance(entity, Circle):
                center = self.points[entity.center_point_id]
                candidates.extend(line_vs_circle(a_xy, b_xy, (center.x, center.y), entity.radius(self.points)))
            elif isinstance(entity, Arc):
                center = self.points[entity.center_point_id]
                start = self.points[entity.start_point_id]
                end = self.points[entity.end_point_id]
                candidates.extend(
                    line_vs_arc(
                        a_xy, b_xy, (center.x, center.y), entity.radius(self.points), (start.x, start.y), (end.x, end.y)
                    )
                )
        return candidates

    def split_trim_line(self, line_id: str, click_x: float, click_y: float) -> tuple[Line, Line]:
        """On-device feedback ("trim/extend should prioritize the part of
        the line clicked, it maybe the middle, eg. a line completely
        crossing through a circle"): [trim_or_extend_line] only ever moves
        one of the Line's own two existing endpoints - it can shorten or
        lengthen the Line, but can never remove a *middle* segment while
        keeping both outer pieces, because there is only ever one Line
        entity to move an end of. This is the real, separate operation that
        case needs: [click_x]/[click_y] is projected onto the Line's own
        infinite extension exactly the way [trim_or_extend_line]'s own
        candidates are gathered (see [_line_candidates_against]), and if
        the click falls strictly between two *interior* crossings (real
        intersections found on both sides of it, neither at the Line's own
        original start/end), the clicked segment between them is removed by
        splitting the Line into two new Lines - `[start, nearer-crossing]`
        and `[farther-crossing, end]` - and deleting the original.

        Raises `NoIntersectionFoundError` if the click isn't bracketed by
        two interior crossings (the click's own cell touches an original
        endpoint instead, or there's no crossing on one side at all) - the
        caller (see `app.sketch.router`'s trim endpoint) falls back to
        [trim_or_extend_line]'s own single-endpoint-move behaviour for
        that case, unchanged.

        A real, documented limitation, not a crash risk: any Vertical/
        Horizontal/Parallel/... constraint that captured this Line's own
        id (not just its Point ids - see `VerticalConstraint`'s own
        docstring for why solving is unaffected) goes visually dangling
        once the Line is deleted - the solve itself stays correct (those
        constraints solve against captured Point ids, which are untouched),
        but the client's own rendering already degrades that gracefully
        (skips a constraint whose entity id no longer resolves, per
        `SketchController.constraintOverlayItems`'s own null-guards) rather
        than crashing, so this is accepted rather than blocked outright -
        matching this method's own "additive, not a rewrite of the
        existing single-endpoint path" scope.
        """
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        for entity in self.entities.values():
            if isinstance(entity, Polygon) and line_id in entity.line_ids:
                raise ValueError(f"Cannot split {self.describe(line_id)} - it is an edge of {self.describe(entity.id)}")

        a = self.points[line.start_point_id]
        b = self.points[line.end_point_id]
        a_xy = (a.x, a.y)
        b_xy = (b.x, b.y)
        dx, dy = b_xy[0] - a_xy[0], b_xy[1] - a_xy[1]
        length_sq = dx * dx + dy * dy
        if length_sq < 1e-18:
            raise ValueError(f"Cannot split {self.describe(line_id)}: it has no length")
        click_t = ((click_x - a_xy[0]) * dx + (click_y - a_xy[1]) * dy) / length_sq

        candidates = self._line_candidates_against(a_xy, b_xy, exclude_id=line_id)
        tolerance = 1e-6
        interior = sorted((t, point) for t, point in candidates if tolerance < t < 1 - tolerance)

        left = None
        right = None
        for t, point in interior:
            if t <= click_t:
                left = (t, point)
            elif right is None:
                right = (t, point)
                break
        if left is None or right is None:
            raise NoIntersectionFoundError(
                f"Click on {self.describe(line_id)} isn't bracketed by two interior crossings to split at"
            )

        left_point = self.add_point(*left[1])
        right_point = self.add_point(*right[1])
        line1 = self.add_line(line.start_point_id, left_point.id, construction=line.construction)
        line2 = self.add_line(right_point.id, line.end_point_id, construction=line.construction)
        self.delete_line(line_id)
        return (line1, line2)

    def _circle_candidates_against(self, center: tuple[float, float], radius: float, exclude_id: str) -> list[tuple[float, float]]:
        """Every point where some other entity crosses the full circle at
        `center`/`radius` - shared by [trim_or_extend_arc] (which further
        filters by angular sweep distance from its own fixed endpoint) and
        [trim_circle] (which brackets them around the click angle
        instead). Mirrors [_line_candidates_against]'s exact same
        per-entity-type dispatch, just from the circle's own perspective:
        a Line target is clipped to its own real segment (`line_vs_circle`
        doesn't clip on the line side by itself); a Circle/Arc target needs
        no clipping beyond what [circle_vs_circle]/[circle_vs_arc]
        themselves already apply.
        """
        points: list[tuple[float, float]] = []
        for entity in self.entities.values():
            if entity.id == exclude_id:
                continue
            if isinstance(entity, Line):
                other_start = self.points[entity.start_point_id]
                other_end = self.points[entity.end_point_id]
                infinite = entity.id in self.world_axis_line_ids  # an axis Line is the whole axis (docs/origin-scope.md 5.1)
                for t, point in line_vs_circle(
                    (other_start.x, other_start.y), (other_end.x, other_end.y), center, radius
                ):
                    if infinite or -1e-9 <= t <= 1 + 1e-9:
                        points.append(point)
            elif isinstance(entity, Circle):
                other_center = self.points[entity.center_point_id]
                points.extend(
                    circle_vs_circle(center, radius, (other_center.x, other_center.y), entity.radius(self.points))
                )
            elif isinstance(entity, Arc):
                other_center = self.points[entity.center_point_id]
                other_start = self.points[entity.start_point_id]
                other_end = self.points[entity.end_point_id]
                points.extend(
                    circle_vs_arc(
                        center,
                        radius,
                        (other_center.x, other_center.y),
                        entity.radius(self.points),
                        (other_start.x, other_start.y),
                        (other_end.x, other_end.y),
                    )
                )
        return points

    def _ellipse_candidates_against(
        self,
        center: tuple[float, float],
        major_radius: float,
        minor_radius: float,
        rotation: float,
        exclude_ids: frozenset[str],
    ) -> list[tuple[float, float]]:
        """[_circle_candidates_against]'s Ellipse-shaped sibling, used by
        [trim_ellipse]. v1 scope: Line targets only - `line_vs_ellipse`
        substitutes the line's own parametric form into the ellipse's
        implicit equation, a plain quadratic; a Circle/Arc/Ellipse/
        EllipseArc target would need quartic root-finding instead - a
        materially bigger, separate undertaking (see intersections.py's own
        module doc comment), deliberately out of scope for this round, same
        "not every combination has to compose into something yet"
        precedent this file's own Pattern/Mirror source-kind checks and C2
        sketch-entity-combo gating already establish elsewhere.

        `exclude_ids` (a set, unlike `_circle_candidates_against`'s own
        single `exclude_id` - Circle has no construction geometry of its
        own to worry about) must cover both the Ellipse itself AND its own
        `major_axis_line_id`/`minor_axis_line_id`: those two full-diameter
        construction Lines always have their own endpoints sitting exactly
        on the ellipse's own curve (the 4 cardinal tip Points, by
        construction), so left uncounted they'd contribute 4 fake
        "crossings" against every Ellipse ever - real Line/Circle/Arc
        geometry the user actually drew never gets that free pass.
        """
        points: list[tuple[float, float]] = []
        for entity in self.entities.values():
            if entity.id in exclude_ids:
                continue
            if isinstance(entity, Line):
                other_start = self.points[entity.start_point_id]
                other_end = self.points[entity.end_point_id]
                for t, point in line_vs_ellipse(
                    (other_start.x, other_start.y),
                    (other_end.x, other_end.y),
                    center,
                    major_radius,
                    minor_radius,
                    rotation,
                ):
                    if entity.id in self.world_axis_line_ids or -1e-9 <= t <= 1 + 1e-9:  # an axis Line is the whole axis
                        points.append(point)
        return points

    def trim_or_extend_arc(self, arc_id: str, moved_point_id: str) -> tuple["Arc", "Point", bool]:
        """[trim_or_extend_line]'s own algorithm, ported to an Arc's angular
        sweep instead of a Line's linear extent - on-device feedback ("trim/
        extend should work on circles curves and splines"; this is the
        "curves" half, Circle's own conversion lives in [trim_circle]).

        `moved_point_id` identifies which of the Arc's own start/end Points
        is being adjusted, mirroring [trim_or_extend_line]'s identical
        contract exactly; the *other* end (`fixed_point_id`) anchors the
        angle searched from. Since an Arc's own sweep is always
        counter-clockwise from start to end (see the `Arc` class
        docstring), the search direction is CCW from the fixed angle when
        `end_point_id` is being moved (that already matches the arc's own
        growing-sweep direction) and CW when `start_point_id` is being
        moved (searching CCW from the *end* instead would measure the wrong
        way around) - `direction` below picks between them, and
        `_signed_sweep` folds every angle (candidates and the moved point's
        own current position alike) into "how far around, in the search
        direction, from the fixed angle" so both cases compare on the same
        footing, the same way [trim_or_extend_line]'s own `current_t`/`t`
        pair does for a straight line.

        Every other Line/Circle/Arc in the Sketch is checked for a crossing
        against this Arc's own *full* underlying circle (not just its
        current sweep - an extend target may currently lie outside it),
        then filtered/ranked exactly like [trim_or_extend_line]: skip
        anything behind the fixed end or at the current position, skip
        anything farther than `_TRIM_MAX_DISTANCE` (arc length, not a
        straight line, but the same guard), and take whichever remains
        nearest the current position.
        """
        arc = self.entities.get(arc_id)
        if not isinstance(arc, Arc):
            raise KeyError(arc_id)
        if moved_point_id == arc.start_point_id:
            fixed_point_id = arc.end_point_id
            direction = -1.0
        elif moved_point_id == arc.end_point_id:
            fixed_point_id = arc.start_point_id
            direction = 1.0
        else:
            raise ValueError(f"{self.describe(moved_point_id)} is not an endpoint of {self.describe(arc_id)}")

        center = self.points[arc.center_point_id]
        center_xy = (center.x, center.y)
        radius = arc.radius(self.points)
        if radius < 1e-9:
            raise ValueError(f"Cannot trim/extend {self.describe(arc_id)}: it is degenerate")

        fixed_point = self.points[fixed_point_id]
        moved_point = self.points[moved_point_id]
        fixed_angle = math.atan2(fixed_point.y - center.y, fixed_point.x - center.x)
        two_pi = 2 * math.pi

        def signed_sweep(x: float, y: float) -> float:
            return ((math.atan2(y - center.y, x - center.x) - fixed_angle) * direction) % two_pi

        current_t = signed_sweep(moved_point.x, moved_point.y)

        candidate_points = self._circle_candidates_against(center_xy, radius, exclude_id=arc_id)
        valid = []
        for px, py in candidate_points:
            t = signed_sweep(px, py)
            if t <= 1e-9 or abs(t - current_t) <= 1e-9:
                continue
            if abs(t - current_t) * radius > self._TRIM_MAX_DISTANCE:
                continue
            valid.append((t, (px, py)))
        if not valid:
            raise NoIntersectionFoundError(f"No intersection found to trim/extend {self.describe(arc_id)} to")
        _, best_point = min(valid, key=lambda candidate: abs(candidate[0] - current_t))

        # On-device feedback (closed-profile bug fix): see
        # `_existing_point_at`'s own doc comment / `trim_or_extend_line`'s
        # identical comment (including why this reuses the existing Point's
        # own id directly, not a CoincidentConstraint) - same reasoning,
        # ported to an Arc's endpoint. Doubly important here specifically:
        # `wire_for_profile`'s Arc branch always builds an Arc edge from
        # *this exact* `start_point_id`/`end_point_id`, ignoring any
        # constraint-based canonicalization entirely - sharing the literal
        # id is the only way this Arc's own new endpoint reliably lines up
        # with whatever it's now coincident with.
        if self._point_deletion_blocker(moved_point_id, exclude_entity_id=arc_id) is not None:
            existing = self._existing_point_at(*best_point)
            new_point = existing if existing is not None else self.add_point(*best_point)
            if moved_point_id == arc.start_point_id:
                arc.start_point_id = new_point.id
            else:
                arc.end_point_id = new_point.id
            return (arc, new_point, True)
        existing = self._existing_point_at(*best_point, exclude_ids=frozenset({moved_point_id}))
        if existing is not None:
            if moved_point_id == arc.start_point_id:
                arc.start_point_id = existing.id
            else:
                arc.end_point_id = existing.id
            return (arc, existing, True)
        moved_point.x, moved_point.y = best_point
        return (arc, moved_point, False)

    def trim_ellipse(self, ellipse_id: str, click_x: float, click_y: float) -> tuple["EllipseArc", list[str]]:
        """[trim_circle]'s Ellipse-shaped sibling - converts a full Ellipse
        into an EllipseArc that excludes whichever segment was clicked, the
        same standard CAD trim-a-closed-curve convention. v1 scope: only
        Line crossings are considered as brackets (see
        [_ellipse_candidates_against]'s own doc comment) - trimming an
        Ellipse against another curved entity isn't supported yet.

        Candidates are converted to the ellipse's own *parametric* angle
        (`_ellipse_local_angle_at`), not a plain polar `atan2` - the same
        distinction `EllipseArc.local_angle`'s own doc comment draws, and
        required here for the same reason: the new EllipseArc's own
        start/end angles are parametric, so bracketing must happen in that
        same frame or the wrong segment could get excluded off-axis.

        Delegates the new EllipseArc's own construction to [add_ellipse_arc]
        (reusing the Ellipse's existing centre/major Points, a fresh minor
        Point at the live minor_radius, and two freshly-placed or reused
        boundary Points - see that method's own `existing_start_point_id`/
        `existing_end_point_id` doc comment for why "reused" is possible at
        all) rather than hand-building its constraint scaffolding. The
        original Ellipse (and its own axis/radius/perpendicular
        constraints, negative tip Points) is then removed via the existing
        [delete_ellipse], unmodified - mirrors [trim_circle]'s own identical
        "delegate then delete the source" shape, including its own
        existing-Point-reuse fix for a closed-profile loop that only looks
        closed topologically otherwise. Returns `(ellipse_arc,
        pruned_point_ids)` - [delete_ellipse]'s own return value, passed
        straight through.
        """
        ellipse = self.entities.get(ellipse_id)
        if not isinstance(ellipse, Ellipse):
            raise KeyError(ellipse_id)
        center = self.points[ellipse.center_point_id]
        center_xy = (center.x, center.y)
        major_radius = ellipse.major_radius(self.points)
        minor_radius = ellipse.minor_radius(self.points)
        rotation = ellipse.rotation(self.points)
        if major_radius < 1e-9 or minor_radius < 1e-9:
            raise ValueError(f"Cannot trim {self.describe(ellipse_id)}: it is degenerate")

        candidate_points = self._ellipse_candidates_against(
            center_xy,
            major_radius,
            minor_radius,
            rotation,
            exclude_ids=frozenset({ellipse_id, ellipse.major_axis_line_id, ellipse.minor_axis_line_id}),
        )
        two_pi = 2 * math.pi
        angles = sorted(
            {
                _ellipse_local_angle_at(center_xy, major_radius, minor_radius, rotation, p) % two_pi
                for p in candidate_points
            }
        )
        if len(angles) < 2:
            raise NoIntersectionFoundError(f"Fewer than 2 crossings found to trim {self.describe(ellipse_id)} at")

        click_angle = (
            _ellipse_local_angle_at(center_xy, major_radius, minor_radius, rotation, (click_x, click_y)) % two_pi
        )
        next_angle = next((a for a in angles if a > click_angle + 1e-9), angles[0])
        prev_angle = next((a for a in reversed(angles) if a < click_angle - 1e-9), angles[-1])

        def _point_at(local_angle: float) -> tuple[float, float]:
            u = major_radius * math.cos(local_angle)
            v = minor_radius * math.sin(local_angle)
            ca, sa = math.cos(rotation), math.sin(rotation)
            return (center.x + u * ca - v * sa, center.y + u * sa + v * ca)

        start_xy = _point_at(next_angle)
        end_xy = _point_at(prev_angle)
        # Same closed-profile bug fix as trim_circle's own identical step -
        # see that method's own doc comment for the full rationale.
        existing_at_start = self._existing_point_at(*start_xy)
        existing_at_end = self._existing_point_at(*end_xy)
        ellipse_arc = self.add_ellipse_arc(
            ellipse.center_point_id,
            ellipse.major_point_id,
            minor_radius,
            next_angle,
            prev_angle,
            construction=ellipse.construction,
            existing_start_point_id=existing_at_start.id if existing_at_start is not None else None,
            existing_end_point_id=existing_at_end.id if existing_at_end is not None else None,
        )
        pruned_point_ids = self.delete_ellipse(ellipse_id)
        return ellipse_arc, pruned_point_ids

    def trim_circle(self, circle_id: str, click_x: float, click_y: float) -> tuple["Arc", list[str]]:
        """On-device feedback ("trim/extend should work on circles curves
        and splines"): a Circle has no "end" to move the way
        [trim_or_extend_line]/[trim_or_extend_arc] do - trimming it instead
        means converting it into an Arc that excludes whichever segment was
        clicked, the standard CAD convention for trimming a closed curve.

        Every other Line/Circle/Arc's crossing against this Circle is
        found (see [_circle_candidates_against]) and converted to an angle
        around the centre; at least 2 are required; the two angularly
        nearest the click (bracketing it - one reached by sweeping CCW from
        the click, one by sweeping CW) become the new Arc's own start/end,
        chosen so the Arc's own CCW start->end sweep goes the *other* way
        around, deliberately excluding the click's own neighbourhood -
        exactly the segment "under the cursor" is what gets removed, the
        rest survives as the new Arc.

        Delegates the new Arc's own construction to [add_arc] (reusing the
        Circle's existing centre Point, two freshly-placed boundary Points)
        rather than hand-building its constraint scaffolding - see
        [add_arc]'s own doc comment for exactly what that creates. The
        original Circle (and its own radius/cardinal constraints) is then
        removed via the existing [delete_circle], unmodified - its own
        `radius_point_id`/`cardinal_point_ids` are exactly the "floating,
        redundant points" on-device feedback this session's own point-
        pruning fix (`_prune_orphaned_points`) targets: the new Arc never
        reuses them (only the *centre* Point carries over), so they'd
        otherwise be left behind forever. Returns `(arc, pruned_point_ids)`
        - `delete_circle`'s own return value, passed straight through.
        """
        circle = self.entities.get(circle_id)
        if not isinstance(circle, Circle):
            raise KeyError(circle_id)
        center = self.points[circle.center_point_id]
        center_xy = (center.x, center.y)
        radius = circle.radius(self.points)
        if radius < 1e-9:
            raise ValueError(f"Cannot trim {self.describe(circle_id)}: it is degenerate")

        candidate_points = self._circle_candidates_against(center_xy, radius, exclude_id=circle_id)
        two_pi = 2 * math.pi
        angles = sorted({math.atan2(py - center.y, px - center.x) % two_pi for px, py in candidate_points})
        if len(angles) < 2:
            raise NoIntersectionFoundError(f"Fewer than 2 crossings found to trim {self.describe(circle_id)} at")

        click_angle = math.atan2(click_y - center.y, click_x - center.x) % two_pi
        next_angle = next((a for a in angles if a > click_angle + 1e-9), angles[0])
        prev_angle = next((a for a in reversed(angles) if a < click_angle - 1e-9), angles[-1])

        start_xy = (center.x + radius * math.cos(next_angle), center.y + radius * math.sin(next_angle))
        end_xy = (center.x + radius * math.cos(prev_angle), center.y + radius * math.sin(prev_angle))
        # On-device feedback (closed-profile bug fix): looked up *before*
        # creating the new Points below, so there's nothing for either
        # lookup to accidentally match against itself - see
        # `_existing_point_at`'s own doc comment for why this whole step
        # exists (a Line previously trimmed/extended to meet this Circle
        # left its own Point sitting at this exact spot; without reusing
        # it, the resulting Arc+Line loop looks closed but isn't,
        # topologically).
        #
        # Reuses the existing Point's own id directly (`add_arc`'s own
        # documented "explicit sharing" pattern) rather than creating a new
        # Point and tying the two together with a CoincidentConstraint -
        # `app.document.extrude.wire_for_profile`'s own Arc branch always
        # builds this Arc's edge from its literal `start_point_id`/
        # `end_point_id`, deliberately bypassing `app.sketch.profile`'s
        # constraint-based canonicalization (on purpose, for its own
        # reasons - see that branch's own comment) - so a constraint-tied
        # pair here would resolve to two different-but-coincident OCC
        # vertices instead of one shared one, at real risk of an
        # incorrectly-closed (or wrongly-oriented) wire once actually
        # extruded, even though `detect_profile`'s own loop walk (and so
        # the client's live shading) already reads it as one closed loop
        # either way. Sharing the literal Point id sidesteps that gap
        # entirely - this Arc's own start/end *is* the Line's own endpoint,
        # not merely constrained to match it.
        existing_at_start = self._existing_point_at(*start_xy)
        existing_at_end = self._existing_point_at(*end_xy)
        new_start = existing_at_start if existing_at_start is not None else self.add_point(*start_xy)
        new_end = existing_at_end if existing_at_end is not None else self.add_point(*end_xy)
        arc = self.add_arc(circle.center_point_id, new_start.id, new_end.id, construction=circle.construction)
        pruned_point_ids = self.delete_circle(circle_id)
        return arc, pruned_point_ids

    def delete_circle(self, circle_id: str) -> list[str]:
        """Remove a Circle and every constraint `add_circle` always creates
        alongside it - the radius DistanceConstraint plus the eight
        cardinal-point constraints (see `Circle.cardinal_constraint_ids`'s
        own doc comment) - all internal implementation details of the
        Circle, not something the user added independently, so they are
        the one exception to "never auto-delete what a deletion didn't
        explicitly target". The center/radius/cardinal Points themselves
        are pruned automatically if nothing else still needs them, same as
        `delete_line` - see `_prune_orphaned_points`. Returns the ids of
        any Points actually removed."""
        circle = self.entities.get(circle_id)
        if not isinstance(circle, Circle):
            raise KeyError(circle_id)
        candidates = self._entity_defining_point_ids(circle)
        del self.entities[circle_id]
        # A Polygon's circumscribed circle shares the Polygon's own radius constraint; deleting
        # just the circle must leave that dimension with the Polygon.
        shared_with_polygon = any(
            polygon.radius_constraint_id == circle.radius_constraint_id for polygon in self.polygons()
        )
        if not shared_with_polygon:
            self.constraints.pop(circle.radius_constraint_id, None)
        for constraint_id in circle.cardinal_constraint_ids:
            self.constraints.pop(constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_arc(self, arc_id: str) -> list[str]:
        """Remove an Arc and the two radius DistanceConstraints `add_arc`
        always creates alongside it - same "internal implementation
        detail" exception `delete_circle` already makes for its own radius
        constraint. The center/start/end Points themselves are pruned
        automatically if nothing else still needs them, same as
        `delete_line`/`delete_circle` - see `_prune_orphaned_points`.
        Returns the ids of any Points actually removed."""
        arc = self.entities.get(arc_id)
        if not isinstance(arc, Arc):
            raise KeyError(arc_id)
        candidates = self._entity_defining_point_ids(arc)
        del self.entities[arc_id]
        self.constraints.pop(arc.radius_constraint_id, None)
        self.constraints.pop(arc.end_radius_constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_ellipse(self, ellipse_id: str) -> list[str]:
        """Remove an Ellipse and everything `add_ellipse` always creates
        alongside it - both radius DistanceConstraints, both
        AtMidpointConstraints, the PerpendicularConstraint tying its two
        axes together, and both full-diameter axis construction Lines -
        same "internal implementation detail" exception `delete_circle`/
        `delete_arc` already make for their own radius constraint(s). The
        center/major/minor/major-neg/minor-neg Points themselves are
        pruned automatically if nothing else still needs them, same as
        `delete_line`/`delete_circle`/`delete_arc` - see
        `_prune_orphaned_points`. Returns the ids of any Points actually
        removed."""
        ellipse = self.entities.get(ellipse_id)
        if not isinstance(ellipse, Ellipse):
            raise KeyError(ellipse_id)
        candidates = self._entity_defining_point_ids(ellipse)
        del self.entities[ellipse_id]
        # `.pop(id, None)` rather than `del`, matching the constraint
        # cleanup below: an axis Line can also be deleted directly (its own
        # `DELETE /lines/{id}` has no notion of "still owned by an
        # Ellipse"), so it may already be gone by the time this runs -
        # that should be a silent no-op here, not a KeyError.
        self.entities.pop(ellipse.major_axis_line_id, None)
        self.entities.pop(ellipse.minor_axis_line_id, None)
        self.constraints.pop(ellipse.major_constraint_id, None)
        self.constraints.pop(ellipse.minor_constraint_id, None)
        self.constraints.pop(ellipse.major_midpoint_constraint_id, None)
        self.constraints.pop(ellipse.minor_midpoint_constraint_id, None)
        self.constraints.pop(ellipse.perpendicular_constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_ellipse_arc(self, ellipse_arc_id: str) -> list[str]:
        """Remove an EllipseArc and everything `add_ellipse_arc` always
        creates alongside it - both radius DistanceConstraints, the
        PerpendicularConstraint tying its two axis spokes together, both
        axis construction Lines, and both start/end PointOnEllipseConstraint
        instances - same "internal implementation detail" exception
        `delete_ellipse`/`delete_arc` already make for their own internal
        constraints. The centre/major/minor/start/end Points themselves are
        pruned automatically if nothing else still needs them, same as
        `delete_ellipse`. Returns the ids of any Points actually removed."""
        ellipse_arc = self.entities.get(ellipse_arc_id)
        if not isinstance(ellipse_arc, EllipseArc):
            raise KeyError(ellipse_arc_id)
        candidates = self._entity_defining_point_ids(ellipse_arc)
        del self.entities[ellipse_arc_id]
        self.entities.pop(ellipse_arc.major_axis_line_id, None)
        self.entities.pop(ellipse_arc.minor_axis_line_id, None)
        self.constraints.pop(ellipse_arc.major_constraint_id, None)
        self.constraints.pop(ellipse_arc.minor_constraint_id, None)
        self.constraints.pop(ellipse_arc.perpendicular_constraint_id, None)
        self.constraints.pop(ellipse_arc.start_on_ellipse_constraint_id, None)
        self.constraints.pop(ellipse_arc.end_on_ellipse_constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_polygon(self, polygon_id: str) -> list[str]:
        """Remove a Polygon and everything `add_polygon` always creates
        alongside it - all `sides` edge Lines, all `sides` radial
        construction Lines, and every constraint in its radius/equal-
        radius/angle chain - same "internal implementation detail"
        exception `delete_circle`/`delete_arc`/`delete_ellipse` already
        make for their own radius constraint(s).
        The center and every vertex Point (including the `sides - 1` this
        Polygon itself created fresh) are pruned automatically if nothing
        else still needs them, same as `delete_line`/`delete_circle`/
        `delete_arc`/`delete_ellipse` - see `_prune_orphaned_points`.
        Returns the ids of any Points actually removed."""
        polygon = self.entities.get(polygon_id)
        if not isinstance(polygon, Polygon):
            raise KeyError(polygon_id)
        candidates = self._entity_defining_point_ids(polygon)
        del self.entities[polygon_id]
        # `.pop(id, None)` rather than `del`, matching `delete_ellipse`'s own
        # axis-line cleanup: a Polygon's own Line can also be deleted
        # directly (its own `DELETE /lines/{id}` has no notion of "still
        # owned by a Polygon"), so it may already be gone by the time this
        # runs - that should be a silent no-op here, not a KeyError.
        for line_id in (*polygon.line_ids, *polygon.radial_line_ids):
            self.entities.pop(line_id, None)
        self.constraints.pop(polygon.radius_constraint_id, None)
        for constraint_id in (
            *polygon.equal_radius_constraint_ids,
            *polygon.angle_constraint_ids,
        ):
            self.constraints.pop(constraint_id, None)
        # Reference circles (see `reference_circles`'s own doc comment on
        # `add_polygon`) are this Polygon's own auxiliary construction
        # geometry, same "delete every one of its own pieces too"
        # reasoning as its edge Lines above - `delete_circle` alone cleans
        # up each circle's own radius/cardinal constraints (and its own
        # returned ids are already-pruned Points, kept separate from
        # `candidates` below rather than fed back in for a second,
        # redundant pruning pass); the inscribed circle's own
        # TangentConstraint isn't part of that (see
        # `Polygon.inscribed_tangent_constraint_id`'s own doc comment), so
        # it's popped first, same `.pop(id, None)` "may already be gone"
        # tolerance as everything else here.
        self.constraints.pop(polygon.inscribed_tangent_constraint_id, None)
        circle_pruned_point_ids: list[str] = []
        for circle_id in (polygon.circumscribed_circle_id, polygon.inscribed_circle_id):
            if circle_id is not None and circle_id in self.entities:
                circle_pruned_point_ids.extend(self.delete_circle(circle_id))
        return [*circle_pruned_point_ids, *self._prune_orphaned_points(candidates)]

    def delete_slot(self, slot_id: str) -> list[str]:
        """Remove a Slot and everything `add_slot` always creates alongside
        it - both end-cap Arcs, both straight Lines, the construction
        centreline and end chords, and every constraint in its radius/equal-radius/
        chord/parallel/equal-length set - same "internal implementation detail"
        exception `delete_polygon`/`delete_circle`/etc. already make for
        their own radius constraint(s). Every centre and corner Point is
        pruned automatically if nothing else still needs it - see
        `_prune_orphaned_points`. Returns the ids of any Points actually
        removed."""
        slot = self.entities.get(slot_id)
        if not isinstance(slot, Slot):
            raise KeyError(slot_id)
        candidates = self._entity_defining_point_ids(slot)
        del self.entities[slot_id]
        # `.pop(id, None)` rather than `del`, matching `delete_polygon`'s own
        # reasoning: a Slot's own Arc/Line can also be deleted directly (a
        # trim, or a direct `DELETE /lines/{id}`/`/arcs/{id}`), so it may
        # already be gone by the time this runs - a silent no-op here, not
        # a KeyError.
        for entity_id in (
            slot.centerline_id,
            slot.arc1_id,
            slot.arc2_id,
            slot.line1_id,
            slot.line2_id,
            slot.chord1_id,
            slot.chord2_id,
        ):
            self.entities.pop(entity_id, None)
        self.constraints.pop(slot.radius_constraint_id, None)
        for constraint_id in (
            *slot.equal_radius_constraint_ids,
            *slot.parallel_constraint_ids,
            *slot.chord_constraint_ids,
            *slot.equal_length_constraint_ids,
        ):
            self.constraints.pop(constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_rectangle(self, rectangle_id: str) -> list[str]:
        """Remove a Rectangle and everything `add_rectangle` always creates
        alongside it - all 4 edge Lines, the diagonal construction Line
        (axis-aligned only), and every constraint in its axis/midpoint
        chain - same "internal implementation detail" exception
        `delete_polygon`/`delete_slot`/etc. already make for their own
        radius constraint(s). Every corner and centre Point is pruned
        automatically if nothing else still needs it - see
        `_prune_orphaned_points`. Returns the ids of any Points actually
        removed."""
        rectangle = self.entities.get(rectangle_id)
        if not isinstance(rectangle, Rectangle):
            raise KeyError(rectangle_id)
        candidates = self._entity_defining_point_ids(rectangle)
        del self.entities[rectangle_id]
        # `.pop(id, None)` rather than `del`, matching `delete_slot`'s own
        # reasoning: a Rectangle's own Line can also be deleted directly (a
        # trim, or a direct `DELETE /lines/{id}`), so it may already be
        # gone by the time this runs - a silent no-op here, not a KeyError.
        for line_id in rectangle.line_ids:
            self.entities.pop(line_id, None)
        if rectangle.diagonal_line_id is not None:
            self.entities.pop(rectangle.diagonal_line_id, None)
        if rectangle.diagonal2_line_id is not None:
            self.entities.pop(rectangle.diagonal2_line_id, None)
        for constraint_id in rectangle.axis_constraint_ids:
            self.constraints.pop(constraint_id, None)
        if rectangle.midpoint_constraint_id is not None:
            self.constraints.pop(rectangle.midpoint_constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def collapse_polygon(self, polygon_id: str) -> None:
        """Removes *only* the Polygon bookkeeping record - none of its own
        Points/Lines/Constraints are touched. On-device feedback ("if an
        entity from a rectangle, slot, polygon is deleted it should
        collapse into lines and constraints"): the atomic-entity wrapper
        (see the Polygon class's own docstring) exists purely to let a
        vertex drag be recognized as one and to create everything in a
        single call - it was never meant to make the underlying geometry
        any less freely editable than plain Lines/Points always are.
        Deleting one of a Polygon's own edges/vertices directly should
        degrade it into ordinary, independently editable Lines/
        Constraints, the same as it would have been before Polygon became
        a real entity at all - not cascade the *rest* of the shape away
        with it (see `delete_polygon` for the "delete every one of its own
        pieces too" behaviour this is deliberately not). Called by the
        router whenever one of a Polygon's own Lines/vertex Points is
        deleted directly - see `app.sketch.router`'s own delete_line/
        delete_point endpoints."""
        polygon = self.entities.get(polygon_id)
        if not isinstance(polygon, Polygon):
            raise KeyError(polygon_id)
        del self.entities[polygon_id]

    def collapse_slot(self, slot_id: str) -> None:
        """[collapse_polygon]'s counterpart for Slot - see that method's own
        doc comment for the full reasoning."""
        slot = self.entities.get(slot_id)
        if not isinstance(slot, Slot):
            raise KeyError(slot_id)
        del self.entities[slot_id]

    def collapse_rectangle(self, rectangle_id: str) -> None:
        """[collapse_polygon]'s counterpart for Rectangle - see that
        method's own doc comment for the full reasoning."""
        rectangle = self.entities.get(rectangle_id)
        if not isinstance(rectangle, Rectangle):
            raise KeyError(rectangle_id)
        del self.entities[rectangle_id]

    def delete_spline(self, spline_id: str) -> list[str]:
        """Remove a Spline and every `SplineTangentConstraint` `add_spline`
        created alongside it - same "internal implementation detail"
        exception `delete_circle`/`delete_arc`/`delete_ellipse` already
        make for their own radius constraint(s). Every through-point and
        control-handle Point is pruned automatically if nothing else
        still needs it, same as `delete_line`/`delete_circle`/`delete_arc`/
        `delete_ellipse` - see `_prune_orphaned_points`. Returns the ids
        of any Points actually removed."""
        spline = self.entities.get(spline_id)
        if not isinstance(spline, Spline):
            raise KeyError(spline_id)
        candidates = self._entity_defining_point_ids(spline)
        del self.entities[spline_id]
        for constraint_id in spline.tangent_constraint_ids:
            self.constraints.pop(constraint_id, None)
        return self._prune_orphaned_points(candidates)

    def delete_text(self, text_id: str) -> list[str]:
        """Remove a Text entity. Its anchor Point is pruned automatically
        if nothing else still needs it - it may be shared with other
        entities via explicit id reference, same as any Point, in which
        case it's left untouched. Returns the ids of any Points actually
        removed (at most one - the anchor)."""
        text = self.entities.get(text_id)
        if not isinstance(text, TextEntity):
            raise KeyError(text_id)
        candidates = self._entity_defining_point_ids(text)
        del self.entities[text_id]
        return self._prune_orphaned_points(candidates)

    def offset_line(self, line_id: str, distance: float, *, construction: bool = False, reuse_points: bool = True) -> Line:
        """Sketcher-roadmap Phase 9 v1 (Offset Entities): a new Line parallel
        to `line_id`, `distance` away, sharing none of its Points (a frozen
        copy, same "real, independently editable" shape as `trim_circle`'s
        own new geometry - not a live constraint tying it back to the
        source).

        Sign convention: positive `distance` offsets to the left of the
        direction from the Line's start Point to its end Point (the
        `(-dy, dx)` perpendicular) - negative flips to the right. There is
        no "which side did you mean" picking gesture in v1 (unlike a
        Circle/Arc, a Line has no natural "outward"), so the sign is the
        only control; a caller/UI can offer both signs and let the user
        pick whichever one looks right.

        v1 scope note: operates on exactly one Line at a time, with no
        multi-entity chain/corner-join support - two Lines meeting at a
        real angle, each offset independently, do *not* meet at a shared
        corner afterward (their offsets only happen to coincide when the
        two are collinear - see this method's own test file for both
        cases spelled out concretely). A real corner-joining offset (miter
        or round, walking a whole connected chain) is a materially bigger
        problem - deliberately deferred rather than half-built here, same
        "ship a genuinely correct narrow scope, not an approximate wide
        one" call this session already made for Convert Entities' curved-
        edge limitation.

        Raises `KeyError` if `line_id` isn't a Line, `ValueError` for a
        zero-length Line (no direction to offset perpendicular to) or a
        zero `distance` (nothing to do - directly ambiguous with "reuse the
        original" via `add_or_reuse_point`, so rejected rather than
        silently returning a coincident duplicate)."""
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        if distance == 0:
            raise ValueError("Offset distance must be non-zero")
        start = self.points[line.start_point_id]
        end = self.points[line.end_point_id]
        dx, dy = end.x - start.x, end.y - start.y
        length = math.hypot(dx, dy)
        if length == 0:
            raise ValueError("Cannot offset a zero-length Line")
        offset_x = -dy / length * distance
        offset_y = dx / length * distance
        place = self.add_or_reuse_point if reuse_points else self.add_point
        new_start = place(start.x + offset_x, start.y + offset_y)
        new_end = place(end.x + offset_x, end.y + offset_y)
        return self.add_line(new_start.id, new_end.id, construction=construction)

    def offset_circle(self, circle_id: str, distance: float, *, construction: bool = False) -> Circle:
        """Offset Entities' Circle-shaped sibling to `offset_line` - a new,
        concentric Circle (sharing the *same* center Point - concentric is
        unambiguous, unlike a Line's own "which side" question) at
        `radius + distance`. Positive grows outward, negative shrinks
        inward; the new radius Point sits at the same angle from center the
        original radius Point did, so a repeated offset of an
        already-offset Circle doesn't silently rotate.

        Raises `KeyError` if `circle_id` isn't a Circle, `ValueError` if the
        resulting radius would be zero or negative (a Circle that's
        collapsed to a point or turned "inside out" isn't a valid offset
        result - rejected rather than silently producing degenerate
        geometry) or `distance == 0`."""
        circle = self.entities.get(circle_id)
        if not isinstance(circle, Circle):
            raise KeyError(circle_id)
        if distance == 0:
            raise ValueError("Offset distance must be non-zero")
        center = self.points[circle.center_point_id]
        radius_point = self.points[circle.radius_point_id]
        new_radius = circle.radius(self.points) + distance
        if new_radius <= 0:
            raise ValueError("Offset distance would collapse or invert the Circle's radius")
        angle = math.atan2(radius_point.y - center.y, radius_point.x - center.x)
        return self.add_circle(
            circle.center_point_id, radius=new_radius, angle=angle, construction=construction
        )

    def offset_arc(self, arc_id: str, distance: float, *, construction: bool = False, reuse_points: bool = True) -> Arc:
        """Offset Entities' Arc-shaped sibling to `offset_circle` - a new,
        concentric Arc (same center Point) at `radius + distance`, sweeping
        the exact same start/end angles as the original (so the offset
        Arc's own sweep direction and angular span match the source
        exactly - only the radius changes). The new start/end Points sit at
        those same angles, at the new radius.

        Raises `KeyError` if `arc_id` isn't an Arc, `ValueError` if the
        resulting radius would be zero or negative or `distance == 0` -
        same reasoning as `offset_circle`."""
        arc = self.entities.get(arc_id)
        if not isinstance(arc, Arc):
            raise KeyError(arc_id)
        if distance == 0:
            raise ValueError("Offset distance must be non-zero")
        center = self.points[arc.center_point_id]
        start = self.points[arc.start_point_id]
        end = self.points[arc.end_point_id]
        new_radius = arc.radius(self.points) + distance
        if new_radius <= 0:
            raise ValueError("Offset distance would collapse or invert the Arc's radius")
        start_angle = math.atan2(start.y - center.y, start.x - center.x)
        end_angle = math.atan2(end.y - center.y, end.x - center.x)
        new_start = (self.add_or_reuse_point if reuse_points else self.add_point)(
            center.x + new_radius * math.cos(start_angle), center.y + new_radius * math.sin(start_angle)
        )
        return self.add_arc(
            arc.center_point_id, new_start.id, end_angle=end_angle, construction=construction
        )

    def offset_chain(
        self, entity_ids: list[str], distance: float, *, construction: bool = False, reuse_points: bool = True
    ) -> list["Line | Arc"]:
        """Offset Entities v2 (on-device feedback: "offset should allow the
        selection of multiple entities and should operate intuitively. eg
        offset two connected lines results in two connected lines... if the
        origin lines are connected, the offset lines should be connected
        effectively trimming or extending the new lines to their
        intersect") - `offset_line`/`offset_arc`'s multi-entity,
        corner-joining sibling, closing the v1 scope gap both of those
        methods' own doc comments already called out. Circles aren't
        accepted here - a Circle has no endpoints to join at (see
        `offset_circle` for the standalone case).

        No explicit chain-ordering/traversal-direction walk: every
        entity's raw offset is computed independently first (identical
        perpendicular/radial math to `offset_line`/`offset_arc`, same
        `distance` and sign convention - see those methods' own doc
        comments), then for every *original* Point shared by exactly two
        of the given entities, the two raw offsets are trimmed or extended
        to their own nearest intersection instead of being left wherever
        the raw offset alone put them (see `_offset_chain_join`). A Point
        shared by more than two of the given entities (a branch/
        T-junction) or fewer than two (an unshared end, or a corner shared
        with an entity *not* in this call) just keeps its raw, unjoined
        offset - no error, simply no join at that corner. This also means
        a chain need not be a single connected path: disjoint groups (or
        entirely unconnected entities) in the same call are handled
        correctly, each only joining within its own group.

        Sign-convention caveat specific to chains, between two Lines or two
        Arcs: `distance`'s sign still applies identically to each, relative
        to its own stored start->end direction (or radial-outward, for an
        Arc) - there's no attempt to detect or normalize a single "outside
        of the chain" direction across entities that happen to have been
        drawn with inconsistent point ordering. A chain that offsets to the
        wrong side on just one Line-Line or Arc-Arc segment was very likely
        drawn in the opposite direction to its neighbors - an existing
        characteristic of this offset direction convention (see
        `offset_line`'s own doc comment), not something new this method
        introduces.

        On-device feedback ("offsetting a curved edge doesn't offset the
        arc properly" / "it went in the opposite direction to the lines"):
        an Arc adjacent to a Line *is* handled specially, below - unlike
        two Lines (whose relative direction is a free drawing choice this
        method deliberately never second-guesses, per the paragraph
        above), an Arc's own start/end are never a free choice - `add_arc`
        always sweeps CCW, so "growing the radius" has one fixed physical
        meaning regardless of how the Arc was drawn. Whether *that* meaning
        happens to agree with a neighboring Line's own (also fixed, but
        independently-chosen) offset direction is essentially down to
        chance - especially for a Body-edge-converted profile, where the
        Lines' own start/end order comes from whatever order OCCT's
        topology walk happened to produce, not a deliberately consistent
        winding. Rather than always trusting `radius + distance`, each Arc
        with a Line neighbor tries *both* `radius + distance` and `radius -
        distance` against that neighbor and keeps whichever one actually
        joins - see the dedicated Arc pass below for the full reasoning.

        Raises `ValueError` for an empty `entity_ids`, a non-Line/Arc
        entity id, a zero-length Line, an Arc whose offset radius would
        collapse/invert on every sign tried, `distance == 0`, or a Line/Arc
        collapsed to a single Point by the resolved join (both ends landed
        on the same Point); `KeyError` for a missing entity id - the same
        error classes `offset_line`/`offset_arc` already use.
        """
        if not entity_ids:
            raise ValueError("offset_chain requires at least one entity id")
        if distance == 0:
            raise ValueError("Offset distance must be non-zero")

        entities: dict[str, Line | Arc] = {}
        for entity_id in entity_ids:
            entity = self.entities.get(entity_id)
            if entity is None:
                raise KeyError(entity_id)
            if not isinstance(entity, (Line, Arc)):
                raise ValueError(f"offset_chain only supports Lines and Arcs, got {self.describe(entity_id)}")
            entities[entity_id] = entity

        # Raw (unjoined) offset geometry per entity - identical math to
        # offset_line/offset_arc, just not materialized into real Points
        # yet, since a join below may still move either end first.
        #
        # Lines first: unlike Arcs (see the dedicated pass below), a Line's
        # own offset direction is never re-evaluated - only ever computed
        # once, the same way offset_line already does it.
        raw: dict[str, dict] = {}
        for entity_id, entity in entities.items():
            if not isinstance(entity, Line):
                continue
            start = self.points[entity.start_point_id]
            end = self.points[entity.end_point_id]
            dx, dy = end.x - start.x, end.y - start.y
            length = math.hypot(dx, dy)
            if length == 0:
                raise ValueError(f"Cannot offset {self.describe(entity_id)}: it has no length")
            offset_x = -dy / length * distance
            offset_y = dx / length * distance
            raw[entity_id] = {
                "kind": "line",
                "start_xy": (start.x + offset_x, start.y + offset_y),
                "end_xy": (end.x + offset_x, end.y + offset_y),
                "orig_start_id": entity.start_point_id,
                "orig_end_id": entity.end_point_id,
            }

        # Every Line's own corner->(entity, end) index, keyed by the
        # *original* (pre-offset) Point id - the Arc pass below uses this
        # to find each Arc's own Line neighbor(s), if any, without yet
        # touching Arc-Arc adjacency (unaffected by this fix - see the
        # class docstring above for why that pairing is left exactly as
        # before).
        point_to_line_end: dict[str, list[tuple[str, str]]] = {}
        for entity_id, r in raw.items():
            point_to_line_end.setdefault(r["orig_start_id"], []).append((entity_id, "start_xy"))
            point_to_line_end.setdefault(r["orig_end_id"], []).append((entity_id, "end_xy"))

        # Bug fix (on-device feedback: "offsetting a curved edge doesn't
        # offset the arc properly" / "it went in the opposite direction to
        # the lines"): for each Arc, build both the `+distance` ("primary",
        # this method's original, still-default behaviour) and `-distance`
        # ("alternate") raw candidates, then - only where the Arc shares a
        # corner with exactly one Line already resolved above - test each
        # candidate against that Line via the same `_offset_chain_join`
        # the real join pass below uses, and keep whichever candidate
        # produces more actual joins. A tie (including 0-0, e.g. the raw
        # shapes never reach each other on either sign) keeps the primary
        # `+distance` candidate - this is a strict superset of the old
        # behaviour, never worse, only ever picking `-distance` when doing
        # so provably reconnects a corner the default sign would have left
        # dangling. An Arc with no Line neighbor at all (only Arc
        # neighbors, or unconnected within this call) always keeps the
        # primary candidate - Arc-Arc adjacency is untouched by this fix.
        for entity_id, entity in entities.items():
            if not isinstance(entity, Arc):
                continue
            center = self.points[entity.center_point_id]
            start = self.points[entity.start_point_id]
            end = self.points[entity.end_point_id]
            start_angle = math.atan2(start.y - center.y, start.x - center.x)
            end_angle = math.atan2(end.y - center.y, end.x - center.x)
            original_radius = entity.radius(self.points)

            def _arc_candidate(signed_distance: float) -> dict | None:
                new_radius = original_radius + signed_distance
                if new_radius <= 0:
                    return None
                return {
                    "kind": "arc",
                    "center_xy": (center.x, center.y),
                    "radius": new_radius,
                    "start_xy": (
                        center.x + new_radius * math.cos(start_angle),
                        center.y + new_radius * math.sin(start_angle),
                    ),
                    "end_xy": (
                        center.x + new_radius * math.cos(end_angle),
                        center.y + new_radius * math.sin(end_angle),
                    ),
                    "orig_start_id": entity.start_point_id,
                    "orig_end_id": entity.end_point_id,
                }

            primary = _arc_candidate(distance)
            alternate = _arc_candidate(-distance)
            if primary is None and alternate is None:
                raise ValueError(f"Offset distance would collapse or invert the radius of {self.describe(entity_id)}")

            chosen = primary if primary is not None else alternate
            if primary is not None and alternate is not None:

                def _line_neighbor_join_count(candidate: dict) -> int:
                    count = 0
                    for point_id in (entity.start_point_id, entity.end_point_id):
                        neighbors = point_to_line_end.get(point_id, [])
                        if len(neighbors) != 1:
                            continue  # no Line here, or a branch/T-junction - not this fix's concern
                        line_id, _ = neighbors[0]
                        corner = self.points[point_id]
                        if self._offset_chain_join(candidate, raw[line_id], (corner.x, corner.y)) is not None:
                            count += 1
                    return count

                def _line_neighbor_meet_count(candidate: dict) -> int:
                    # Bug report 2026-12-16 W1a: at a corner where the source Line and Arc are tangent (a Slot, a rounded rectangle), the
                    # right side's raw Arc end *is* the raw Line end (both are the corner moved along the shared normal), while the wrong
                    # side's Arc still crosses the Line and was counted as a join just the same (a Slot offset +2 came out with the Lines
                    # inside and the Arcs outside, joined where they crossed). Counted first; the join count decides only a tie.
                    count = 0
                    tolerance = 1e-6 * (1.0 + abs(distance))
                    for point_id, end_key in ((entity.start_point_id, "start_xy"), (entity.end_point_id, "end_xy")):
                        neighbors = point_to_line_end.get(point_id, [])
                        if len(neighbors) != 1:
                            continue
                        line_id, line_end_key = neighbors[0]
                        ax, ay = candidate[end_key]
                        lx, ly = raw[line_id][line_end_key]
                        if math.hypot(ax - lx, ay - ly) <= tolerance:
                            count += 1
                    return count

                meets_alternate, meets_primary = _line_neighbor_meet_count(alternate), _line_neighbor_meet_count(primary)
                if meets_alternate != meets_primary:
                    if meets_alternate > meets_primary:
                        chosen = alternate
                elif _line_neighbor_join_count(alternate) > _line_neighbor_join_count(primary):
                    chosen = alternate

            raw[entity_id] = chosen

        # resolved[entity_id]["start_xy"/"end_xy"] starts as a copy of the
        # raw endpoint, overwritten in place per joined corner below.
        resolved: dict[str, dict] = {
            entity_id: {"start_xy": r["start_xy"], "end_xy": r["end_xy"]} for entity_id, r in raw.items()
        }

        point_to_ends: dict[str, list[tuple[str, str]]] = {}
        for entity_id, r in raw.items():
            point_to_ends.setdefault(r["orig_start_id"], []).append((entity_id, "start_xy"))
            point_to_ends.setdefault(r["orig_end_id"], []).append((entity_id, "end_xy"))

        for original_point_id, ends in point_to_ends.items():
            if len(ends) != 2:
                continue  # branch/T-junction, or an end not shared within this call - no join
            (entity_a, end_a), (entity_b, end_b) = ends
            corner = self.points[original_point_id]
            joined = self._offset_chain_join(raw[entity_a], raw[entity_b], (corner.x, corner.y))
            if joined is None:
                continue
            resolved[entity_a][end_a] = joined
            resolved[entity_b][end_b] = joined

        # `reuse_points=False` (a linked offset, W1): the members still share the Points this call makes at their joins, but never take over a
        # Point already in the sketch (another offset's, or geometry that happens to lie there), which would tie it into the group's equations.
        made_here: list[Point] = []

        def place(x: float, y: float) -> Point:
            if reuse_points:
                return self.add_or_reuse_point(x, y)
            for point in made_here:
                if abs(point.x - x) <= 1e-6 and abs(point.y - y) <= 1e-6:
                    return point
            made_here.append(self.add_point(x, y))
            return made_here[-1]

        results: list[Line | Arc] = []
        for entity_id, entity in entities.items():
            r = raw[entity_id]
            res = resolved[entity_id]
            start_point = place(*res["start_xy"])
            end_point = place(*res["end_xy"])
            if start_point.id == end_point.id:
                raise ValueError(f"Offset collapsed {self.describe(entity_id)} to a single point")
            if r["kind"] == "line":
                results.append(self.add_line(start_point.id, end_point.id, construction=construction))
            else:
                results.append(
                    self.add_arc(
                        entity.center_point_id, start_point.id, end_point.id, construction=construction
                    )
                )
        return results

    # --- Bug report 2026-12-16, W1: linked offset groups -------------------------------------------------------------------------------------

    def link_offset_group(self, source_entity_ids: list[str], offset_entity_ids: list[str], distance: float) -> SketchOffsetGroup:
        """Ties the members an Offset call just made (`offset_entity_ids`, aligned with the `source_entity_ids` they came from) to their sources
        by one signed `distance`: the record the offset routes add when the request says `linked`. Each member's `side` is read from where it
        actually is (a chain Arc may have been flipped to meet its Line neighbour, see `offset_chain`), so the group holds exactly the shape the
        call made. Raises ValueError when the lists do not pair up as a Line with a Line, an Arc with an Arc about the same centre Point, or a
        Circle with a Circle about the same centre Point, or when `distance` is 0."""
        if distance == 0 or not math.isfinite(distance):
            raise ValueError("Offset distance must be non-zero")
        if not offset_entity_ids or len(source_entity_ids) != len(offset_entity_ids):
            raise ValueError("A linked offset needs one source for every offset entity")
        sides: list[int] = []
        for source_id, offset_id in zip(source_entity_ids, offset_entity_ids):
            measured = self._offset_member_signed_distance(source_id, offset_id)
            if measured is None:
                raise ValueError(f"{self.describe(offset_id)} is not an offset of {self.describe(source_id)}")
            sides.append(1 if measured * distance > 0 else -1)
        group = SketchOffsetGroup(
            id=str(uuid.uuid4()),
            source_entity_ids=list(source_entity_ids),
            offset_entity_ids=list(offset_entity_ids),
            distance=float(distance),
            side=sides,
        )
        group.tangent_point_ids = self.offset_group_smooth_corner_ids(group)
        self.offset_groups[group.id] = group
        return group

    def offset_group_smooth_corner_ids(self, group: SketchOffsetGroup, *, recorded: bool = False) -> list[str]:
        """The corners of `group` whose members meet smoothly where the Points are now (`_offset_sources_meet_smoothly`). `recorded`: a corner
        already in `group.tangent_point_ids` stays smooth up to the looser `_SMOOTH_KEEP` (solver noise on a held Tangent must not flip it)."""
        return [
            point_id
            for point_id, ends in self.offset_group_corners(group).items()
            if len(ends) == 2
            and self._offset_sources_meet_smoothly(
                group, ends[0], ends[1], tolerance=self._SMOOTH_KEEP if recorded and point_id in group.tangent_point_ids else self._SMOOTH_SINE
            )
        ]

    def remeasure_offset_corners(self) -> bool:
        """Measures every live group's smooth corners again where the Points are now, and records any change (`tangent_point_ids`): a corner
        that was smooth only by chance (two Lines drawn in line, nothing holding them so) stops being smooth once they are pulled apart, and an
        ordinary corner becomes smooth once its sources are brought into line. `solve_sketch` calls it before and after solving. True when a
        group changed. A changed group is replaced by a copy in a new dict, so a scratch copy of the sketch (`copy.copy`) never changes the
        groups of the sketch it was copied from."""
        changed: dict[str, SketchOffsetGroup] = {}
        for group in self.live_offset_groups():
            smooth = self.offset_group_smooth_corner_ids(group, recorded=True)
            if smooth != group.tangent_point_ids:
                changed[group.id] = replace(group, tangent_point_ids=smooth)
        if changed:
            self.offset_groups = {group_id: changed.get(group_id, group) for group_id, group in self.offset_groups.items()}
        return bool(changed)

    def offset_group_corners(self, group: SketchOffsetGroup) -> dict[str, list[tuple[int, str, str]]]:
        """Each end Point of the group's Line / Arc members -> `(member index, "start" | "end", the source's matching end Point id)` for every
        member that ends there. One entry: a free end; two: a corner the members share."""
        corners: dict[str, list[tuple[int, str, str]]] = {}
        for index, (source_id, offset_id) in enumerate(zip(group.source_entity_ids, group.offset_entity_ids)):
            source = self.entities.get(source_id)
            offset = self.entities.get(offset_id)
            if not isinstance(offset, (Line, Arc)) or not isinstance(source, (Line, Arc)):
                continue
            corners.setdefault(offset.start_point_id, []).append((index, "start", source.start_point_id))
            corners.setdefault(offset.end_point_id, []).append((index, "end", source.end_point_id))
        return corners

    _SMOOTH_SINE = 1e-6
    # A corner already recorded smooth is let go only past this: a solve holds a Tangent / Collinear to its own convergence, not to 1e-6 of a
    # unit normal, and a corner flipping on noise would change the group's equations from one solve to the next. A chance-smooth corner pulled
    # apart by less is still solved as smooth (its second member's distance is then off by at most `|d| * _SMOOTH_KEEP`).
    _SMOOTH_KEEP = 1e-4

    def _offset_sources_meet_smoothly(
        self, group: SketchOffsetGroup, end_a: tuple[int, str, str], end_b: tuple[int, str, str], *, tolerance: float | None = None
    ) -> bool:
        """Whether two members that share an offset corner continue smoothly there: their sources meet tangentially (a Line and an Arc, two
        Arcs) or in line (two Lines) at the source corner, AND both members move that corner the same way (each member's own offset normal
        times its own signed distance agree, to `_SMOOTH_SINE`). Two Arcs touching at an S-bend, both offset outward from their own centres,
        are tangent but move the corner apart: their offsets cross there, an ordinary corner."""
        (index_a, _, corner_a), (index_b, _, _) = end_a, end_b
        corner = self.points.get(corner_a)
        if corner is None:
            return False

        def displacement(index: int) -> tuple[float, float] | None:
            source = self.entities[group.source_entity_ids[index]]
            if isinstance(source, Line):
                a, b = self.points[source.start_point_id], self.points[source.end_point_id]
                dx, dy = -(b.y - a.y), b.x - a.x  # the left normal: a positive offset's way
            else:
                centre = self.points[source.center_point_id]
                dx, dy = corner.x - centre.x, corner.y - centre.y  # outward: a positive offset's way
            length = math.hypot(dx, dy)
            if length <= 1e-12:
                return None
            sign = 1.0 if group.member_distance(index) > 0 else -1.0
            return (sign * dx / length, sign * dy / length)

        u, v = displacement(index_a), displacement(index_b)
        if u is None or v is None:
            return False
        return math.hypot(u[0] - v[0], u[1] - v[1]) < (self._SMOOTH_SINE if tolerance is None else tolerance)

    def _offset_member_signed_distance(self, source_id: str, offset_id: str) -> float | None:
        """How far `offset_id` lies from `source_id`, signed as a single offset is (left of a Line, outward for an Arc / Circle); None when the
        pair is not a valid offset pair (`offset_group_is_whole`'s per-member test)."""
        source = self.entities.get(source_id)
        offset = self.entities.get(offset_id)
        if isinstance(source, Line) and isinstance(offset, Line):
            ids = (source.start_point_id, source.end_point_id, offset.start_point_id, offset.end_point_id)
            if any(point_id not in self.points for point_id in ids):
                return None
            start, end = self.points[source.start_point_id], self.points[source.end_point_id]
            a, b = self.points[offset.start_point_id], self.points[offset.end_point_id]
            middle = Point(id="", x=(a.x + b.x) / 2, y=(a.y + b.y) / 2)
            # `_signed_point_line_distance` is negative on the left (the cross-product convention py-slvs uses).
            return -_signed_point_line_distance(middle, start, end)
        if isinstance(source, Arc) and isinstance(offset, Arc):
            if source.center_point_id != offset.center_point_id:
                return None
            ids = (source.center_point_id, source.start_point_id, offset.start_point_id)
            if any(point_id not in self.points for point_id in ids):
                return None
            return offset.radius(self.points) - source.radius(self.points)
        if isinstance(source, Circle) and isinstance(offset, Circle):
            if source.center_point_id != offset.center_point_id:
                return None
            ids = (source.center_point_id, source.radius_point_id, offset.radius_point_id)
            if any(point_id not in self.points for point_id in ids):
                return None
            return offset.radius(self.points) - source.radius(self.points)
        return None

    def set_offset_group_distance(self, group_id: str, distance: float) -> SketchOffsetGroup:
        """A new signed `distance` for a group (its dimension edited, `PATCH .../offset-groups/{id}`), with the members moved to it first, the
        way a dimension edit reseeds before its solve (py-slvs follows a small change; a sign flip moves the members through their sources,
        which Newton from the old shape would not find). Each member end Point is scaled about its source's matching end by new / old (exact
        for a Line's free end, an Arc's free end, a corner of two Lines and a smooth corner; close for a corner where a Line crosses an Arc);
        a Circle's radius Point is put on its ray at the new radius. The caller solves. Raises KeyError for an unknown group, ValueError for a
        distance of 0 or one that would collapse an Arc / Circle."""
        group = self.offset_groups[group_id]
        if distance == 0 or not math.isfinite(distance):
            raise ValueError("Offset distance must be non-zero")
        for index, (source_id, offset_id) in enumerate(zip(group.source_entity_ids, group.offset_entity_ids)):
            source = self.entities.get(source_id)
            if isinstance(source, (Arc, Circle)) and source.radius(self.points) + group.side[index] * distance <= 0:
                raise ValueError(f"Offset distance would collapse or invert the radius of {self.describe(offset_id)}")
        ratio = distance / group.distance if group.distance else 1.0
        moved: set[str] = set()
        for point_id, ends in self.offset_group_corners(group).items():
            if point_id in moved or self.is_point_locked(point_id) or self.is_origin_geometry(point_id):
                continue
            source_end = self.points.get(ends[0][2])
            point = self.points[point_id]
            if source_end is None:
                continue
            point.x = source_end.x + (point.x - source_end.x) * ratio
            point.y = source_end.y + (point.y - source_end.y) * ratio
            moved.add(point_id)
        for index, (source_id, offset_id) in enumerate(zip(group.source_entity_ids, group.offset_entity_ids)):
            source, offset = self.entities.get(source_id), self.entities.get(offset_id)
            if not (isinstance(source, Circle) and isinstance(offset, Circle)) or self.is_point_locked(offset.radius_point_id):
                continue
            centre, rim = self.points[offset.center_point_id], self.points[offset.radius_point_id]
            length = math.hypot(rim.x - centre.x, rim.y - centre.y)
            ux, uy = ((rim.x - centre.x) / length, (rim.y - centre.y) / length) if length > 1e-12 else (1.0, 0.0)
            radius = source.radius(self.points) + group.side[index] * distance
            rim.x, rim.y = centre.x + ux * radius, centre.y + uy * radius
        group.distance = float(distance)
        return group

    def offset_group_source_point_ids(self, group: SketchOffsetGroup) -> frozenset[str]:
        """The Points of a group's sources that no member uses (a member shares an Arc / Circle centre): what a distance edit holds still, so
        the members move to the new distance and the sources stay."""
        source_points: set[str] = set()
        member_points: set[str] = set()
        for ids, into in ((group.source_entity_ids, source_points), (group.offset_entity_ids, member_points)):
            for entity_id in ids:
                entity = self.entities.get(entity_id)
                if entity is not None:
                    into.update(self._entity_defining_point_ids(entity))
        return frozenset(source_points - member_points)

    def offset_group_is_whole(self, group: SketchOffsetGroup) -> bool:
        """Whether every member and source still exists and still pairs up (same kind, an Arc / Circle still about its source's centre Point).
        A group that is not whole is ignored by the solver and dropped by `prune_offset_groups`: the safety net for any path that removes an
        entity without calling `dissolve_offset_groups_touching` first."""
        if not group.offset_entity_ids or len(group.source_entity_ids) != len(group.offset_entity_ids) or len(group.side) != len(group.offset_entity_ids):
            return False
        if set(group.source_entity_ids) & set(group.offset_entity_ids):
            return False
        return all(
            self._offset_member_signed_distance(source_id, offset_id) is not None
            for source_id, offset_id in zip(group.source_entity_ids, group.offset_entity_ids)
        )

    def live_offset_groups(self) -> list[SketchOffsetGroup]:
        """The groups the solver states: the whole ones (`offset_group_is_whole`)."""
        return [group for group in self.offset_groups.values() if self.offset_group_is_whole(group)]

    def dissolve_offset_group(self, group_id: str) -> bool:
        """Drops the group record and nothing else: its members stay exactly where they are, as plain Lines / Arcs / Circles with no constraint
        added. False when there is no such group."""
        return self.offset_groups.pop(group_id, None) is not None

    def prune_offset_groups(self) -> list[str]:
        """Dissolves every group that is no longer whole; returns their ids."""
        gone = [group_id for group_id, group in self.offset_groups.items() if not self.offset_group_is_whole(group)]
        for group_id in gone:
            self.dissolve_offset_group(group_id)
        return gone

    def dissolve_offset_groups_touching(self, entity_ids: Iterable[str]) -> list[str]:
        """THE dissolve helper (W1 item 3): every route that trims, splits, extends or deletes an entity calls this first with the entity ids it
        is about to change. Each group that has one of them as a member or as a source is dissolved (the whole group, not only that member: the
        simple, predictable choice the plan recommends), and so is any group that is no longer whole. Returns the dissolved group ids."""
        touched = set(entity_ids)
        gone = [group_id for group_id, group in self.offset_groups.items() if group.entity_ids() & touched]
        for group_id in gone:
            self.dissolve_offset_group(group_id)
        return gone + self.prune_offset_groups()

    @staticmethod
    def _offset_chain_join(
        raw_a: dict, raw_b: dict, corner_xy: tuple[float, float]
    ) -> tuple[float, float] | None:
        """`offset_chain`'s own corner resolver: given the two raw
        (unjoined) offsets meeting at one original corner, dispatches to
        whichever of `line_vs_line`/`line_vs_circle`/`circle_vs_circle`
        matches the pair's kinds - both curve-involving cases can return
        up to two candidates (a line can cross a circle twice; two circles
        can cross twice), so this picks whichever candidate is nearest
        `corner_xy` (the *original*, pre-offset corner - the natural
        "which of the two intersections did the user mean" tiebreaker,
        since the offset corner is always close to the original one).

        Deliberately intersects against the *full* underlying circle, not
        each raw Arc's own current swept portion (`line_vs_circle`/
        `circle_vs_circle`, not the sweep-filtered `line_vs_arc`/
        `arc_vs_arc` every trim/extend-against-an-Arc call site elsewhere
        in this module uses) - same "extend to the natural corner"
        philosophy `line_vs_line`'s own unclipped two-Line case already
        has: an offset Arc's true corner with its neighbor often falls
        just past its own pre-offset sweep (offsetting grows/shrinks the
        radius without changing the stored start/end angles), so clipping
        to that stale sweep would leave everyday, perfectly reasonable
        corners unjoined - confirmed against this file's own `test_offset_
        chain_joins_a_line_and_an_arc`/`test_offset_chain_joins_two_arcs`,
        both of which rely on exactly this un-clipped extension.

        Returns None with no candidates at all (parallel Lines offset the
        same direction never meet again; an offset Arc's new radius/center
        pairing may simply no longer reach the other curve) - `offset_chain`
        leaves both raw endpoints untouched in that case rather than
        raising, the same "degrade gracefully, don't crash" choice this
        module already makes for `line_vs_segment`/`circle_vs_circle`'s own
        parallel/non-intersecting cases.
        """
        if raw_a["kind"] == "line" and raw_b["kind"] == "line":
            return line_vs_line(raw_a["start_xy"], raw_a["end_xy"], raw_b["start_xy"], raw_b["end_xy"])
        if raw_a["kind"] == "arc" and raw_b["kind"] == "arc":
            candidates = circle_vs_circle(raw_a["center_xy"], raw_a["radius"], raw_b["center_xy"], raw_b["radius"])
        else:
            line_raw, circle_raw = (raw_a, raw_b) if raw_a["kind"] == "line" else (raw_b, raw_a)
            candidates = [
                point
                for _, point in line_vs_circle(
                    line_raw["start_xy"], line_raw["end_xy"], circle_raw["center_xy"], circle_raw["radius"]
                )
            ]
        if not candidates:
            return None
        return min(candidates, key=lambda p: math.hypot(p[0] - corner_xy[0], p[1] - corner_xy[1]))

    _PATTERNABLE_ENTITY_TYPES = (Line, Circle, Arc, Ellipse, EllipseArc)

    def _patternable_entities(self, entity_ids: list[str]) -> list["Line | Circle | Arc | Ellipse | EllipseArc"]:
        """Validates `entity_ids` for both `add_pattern_instance` and
        `add_mirror_instance`: non-empty, every id resolves, and every one
        is a Line/Circle/Arc/Ellipse/EllipseArc (Spline/Text/Polygon/Slot/
        Rectangle are still deliberately out of v1 scope here - see
        `SketchPatternInstance`'s own docstring). Unlike
        `offset_line`/`offset_circle`/`offset_arc`/`offset_chain`, which
        this boundary used to match exactly, Ellipse/EllipseArc don't need
        any offset-curve math to be patternable/mirrorable at all - a
        translated or reflected copy of an ellipse is still an ellipse
        (unlike its true offset curve, which generally isn't one) - see
        `_place_transformed_entity`'s own Ellipse/EllipseArc branches."""
        if not entity_ids:
            raise ValueError("At least one source entity is required")
        resolved: list[Line | Circle | Arc | Ellipse | EllipseArc] = []
        for entity_id in entity_ids:
            entity = self.entities.get(entity_id)
            if entity is None:
                raise KeyError(entity_id)
            if not isinstance(entity, self._PATTERNABLE_ENTITY_TYPES):
                raise ValueError(
                    f"Pattern/Mirror only supports Lines, Circles, Arcs, Ellipses and Ellipse Arcs, got {self.describe(entity_id)}"
                )
            resolved.append(entity)
        return resolved

    def _pattern_direction_unit_vector(self, direction: SketchPatternDirection) -> tuple[float, float]:
        """Resolves `direction` to a unit `(dx, dy)` - see
        `SketchPatternDirection`'s own docstring for the "exactly one of
        two" shape this validates. Raises `ValueError` for neither/both set
        or a zero-length direction Line; `KeyError` for a `line_id` that
        isn't a real Line in this Sketch."""
        if direction.fixed_axis is not None:
            if direction.line_id is not None:
                raise ValueError("Provide either 'line_id' or 'fixed_axis', not both")
            return (1.0, 0.0) if direction.fixed_axis == SketchFixedAxis.X else (0.0, 1.0)
        if direction.line_id is None:
            raise ValueError("Provide either 'line_id' or 'fixed_axis'")
        line = self.entities.get(direction.line_id)
        if not isinstance(line, Line):
            raise KeyError(direction.line_id)
        start = self.points[line.start_point_id]
        end = self.points[line.end_point_id]
        dx, dy = end.x - start.x, end.y - start.y
        length = math.hypot(dx, dy)
        if length == 0:
            raise ValueError("Cannot use a zero-length Line as a pattern direction")
        return (dx / length, dy / length)

    def _validate_pattern_fields(
        self,
        source_entity_ids: list[str],
        direction_1: SketchPatternDirection,
        count_1: int,
        spacing_1: float,
        direction_2: SketchPatternDirection | None,
        count_2: int,
        spacing_2: float,
    ) -> None:
        """Shared by `add_pattern_instance`/`update_pattern_instance` - see
        `SketchPatternInstance`'s own docstring for the row-major grid shape
        this validates. `direction_1` is always required and validated;
        `direction_2`/`spacing_2` are only validated when `count_2 > 1`
        (inert otherwise, same shortcut `PatternFeature.direction_2` already
        uses) - mirroring `PatternFeature`'s own `_validate_pattern_counts_
        and_direction_2` split."""
        self._patternable_entities(source_entity_ids)
        self._pattern_direction_unit_vector(direction_1)
        if count_1 < 1 or count_2 < 1:
            raise ValueError("Pattern count must be at least 1 in each direction")
        if count_1 * count_2 < 2:
            raise ValueError("Pattern count must be at least 2 (including the untouched source)")
        if count_1 > 1 and spacing_1 == 0:
            raise ValueError("Pattern spacing must be non-zero")
        if count_2 > 1:
            if direction_2 is None:
                raise ValueError("A second direction is required when count_2 > 1")
            self._pattern_direction_unit_vector(direction_2)
            if spacing_2 == 0:
                raise ValueError("Pattern spacing must be non-zero")

    def add_pattern_instance(
        self,
        source_entity_ids: list[str],
        direction_1: SketchPatternDirection,
        count_1: int,
        spacing_1: float,
        *,
        reverse_1: bool = False,
        direction_2: SketchPatternDirection | None = None,
        count_2: int = 1,
        spacing_2: float = 0.0,
        reverse_2: bool = False,
    ) -> SketchPatternInstance:
        """Sketcher-roadmap Phase 7: registers a new lightweight linear (or,
        with a second direction, grid) pattern of `source_entity_ids` - see
        `SketchPatternInstance`'s own docstring for what this does and
        doesn't do (never creates any real Point/entity here; those only
        ever appear transiently, on read, via `expand_pattern_and_mirror_
        instances`).

        Raises `ValueError` for an empty/invalid `source_entity_ids`, a
        malformed `direction_1`/`direction_2`, `count_1 * count_2 < 2` (a
        no-op - matches `PatternFeature`'s own rejection), a zero spacing
        in a direction whose own count is `> 1`, or `count_2 > 1` with no
        `direction_2`; `KeyError` for a missing `source_entity_ids`/
        direction `line_id`."""
        self._validate_pattern_fields(
            source_entity_ids, direction_1, count_1, spacing_1, direction_2, count_2, spacing_2
        )
        instance = SketchPatternInstance(
            id=str(uuid.uuid4()),
            source_entity_ids=list(source_entity_ids),
            direction_1=direction_1,
            count_1=count_1,
            spacing_1=spacing_1,
            reverse_1=reverse_1,
            direction_2=direction_2,
            count_2=count_2,
            spacing_2=spacing_2,
            reverse_2=reverse_2,
        )
        self.pattern_instances[instance.id] = instance
        return instance

    def update_pattern_instance(
        self,
        instance_id: str,
        *,
        source_entity_ids: list[str] | None = None,
        direction_1: SketchPatternDirection | None = None,
        count_1: int | None = None,
        spacing_1: float | None = None,
        reverse_1: bool | None = None,
        direction_2: SketchPatternDirection | None = None,
        clear_direction_2: bool = False,
        count_2: int | None = None,
        spacing_2: float | None = None,
        reverse_2: bool | None = None,
    ) -> SketchPatternInstance:
        """PATCH semantics: every parameter is optional and, when omitted
        (`None`), leaves the instance's current value untouched - mirrors
        `LineUpdate`/`CircleUpdate`'s own "omitted fields are left
        unchanged" convention. `direction_2` has the same omitted-vs-
        explicitly-cleared ambiguity `PatternFeatureUpdate.skip_indices`
        already established elsewhere in this codebase (`None` alone can't
        distinguish "leave it" from "clear it back to unset") - `clear_
        direction_2=True` is the explicit clear, checked before `direction_2`
        so a caller can never accidentally pass both. Re-validates the
        fully-merged result before committing, so a partial update can
        never leave the instance in an invalid state (e.g. `count_1` alone
        dropping to a product `< 2`)."""
        instance = self.pattern_instances.get(instance_id)
        if instance is None:
            raise KeyError(instance_id)
        new_source_entity_ids = instance.source_entity_ids if source_entity_ids is None else source_entity_ids
        new_direction_1 = instance.direction_1 if direction_1 is None else direction_1
        new_count_1 = instance.count_1 if count_1 is None else count_1
        new_spacing_1 = instance.spacing_1 if spacing_1 is None else spacing_1
        new_reverse_1 = instance.reverse_1 if reverse_1 is None else reverse_1
        if clear_direction_2:
            new_direction_2 = None
        else:
            new_direction_2 = instance.direction_2 if direction_2 is None else direction_2
        new_count_2 = instance.count_2 if count_2 is None else count_2
        new_spacing_2 = instance.spacing_2 if spacing_2 is None else spacing_2
        new_reverse_2 = instance.reverse_2 if reverse_2 is None else reverse_2
        self._validate_pattern_fields(
            new_source_entity_ids, new_direction_1, new_count_1, new_spacing_1, new_direction_2, new_count_2, new_spacing_2
        )
        instance.source_entity_ids = list(new_source_entity_ids)
        instance.direction_1 = new_direction_1
        instance.count_1 = new_count_1
        instance.spacing_1 = new_spacing_1
        instance.reverse_1 = new_reverse_1
        instance.direction_2 = new_direction_2
        instance.count_2 = new_count_2
        instance.spacing_2 = new_spacing_2
        instance.reverse_2 = new_reverse_2
        return instance

    def delete_pattern_instance(self, instance_id: str) -> None:
        if instance_id not in self.pattern_instances:
            raise KeyError(instance_id)
        del self.pattern_instances[instance_id]

    def add_mirror_instance(self, source_entity_ids: list[str], mirror_line_id: str) -> SketchMirrorInstance:
        """Sketcher-roadmap Phase 7: registers a new lightweight mirror
        image of `source_entity_ids` across `mirror_line_id` - see
        `SketchMirrorInstance`'s own docstring. Raises `ValueError`/
        `KeyError` for an invalid `source_entity_ids` (same rules as
        `add_pattern_instance`), and `KeyError` if `mirror_line_id` isn't a
        real Line in this Sketch."""
        self._patternable_entities(source_entity_ids)
        mirror_line = self.entities.get(mirror_line_id)
        if not isinstance(mirror_line, Line):
            raise KeyError(mirror_line_id)
        instance = SketchMirrorInstance(
            id=str(uuid.uuid4()), source_entity_ids=list(source_entity_ids), mirror_line_id=mirror_line_id
        )
        self.mirror_instances[instance.id] = instance
        return instance

    def update_mirror_instance(
        self,
        instance_id: str,
        *,
        source_entity_ids: list[str] | None = None,
        mirror_line_id: str | None = None,
    ) -> SketchMirrorInstance:
        instance = self.mirror_instances.get(instance_id)
        if instance is None:
            raise KeyError(instance_id)
        new_source_entity_ids = instance.source_entity_ids if source_entity_ids is None else source_entity_ids
        new_mirror_line_id = instance.mirror_line_id if mirror_line_id is None else mirror_line_id
        self._patternable_entities(new_source_entity_ids)
        mirror_line = self.entities.get(new_mirror_line_id)
        if not isinstance(mirror_line, Line):
            raise KeyError(new_mirror_line_id)
        instance.source_entity_ids = list(new_source_entity_ids)
        instance.mirror_line_id = new_mirror_line_id
        return instance

    def delete_mirror_instance(self, instance_id: str) -> None:
        if instance_id not in self.mirror_instances:
            raise KeyError(instance_id)
        del self.mirror_instances[instance_id]

    def expand_pattern_and_mirror_instances(self) -> "Sketch":
        """Sketcher-roadmap Phase 7 (§2.9 Option 2) - the one place
        `SketchPatternInstance`/`SketchMirrorInstance` ever turn into real
        geometry: a Sketch whose `points`/`entities` additionally carry
        every instance's own derived copies (pure 2D translate-for-Pattern/
        reflect-for-Mirror math, computed fresh from this Sketch's
        *current* source geometry every time this is called - no caching,
        matching this whole codebase's "re-derive, don't cache"
        philosophy), never written back into `self.points`/`self.entities`
        - so a pattern/mirror instance's own copies never become
        independently draggable/selectable/deletable in the real Sketch.

        Returns `self` unchanged (the exact same object, not a copy) when
        there are no instances at all - the overwhelmingly common case, and
        the load-bearing guarantee that every pre-Phase-7 Sketch's profile
        detection/wire construction is byte-for-byte unaffected: same
        object identity, zero new allocation.

        Deterministic, collision-free synthetic ids (`f"{instance.id}#p
        {index}#{original_point_id}"` for Points, `f"{instance.id}#{index}#
        {original_entity_id}"` for entities - `index` is fixed at `"m"` for
        a Mirror's own single image) - calling this twice against the same
        underlying Sketch state (e.g. once from `detect_profile`, once more
        at the call site that goes on to build OCCT wires from its result -
        see `app.document.extrude`/`revolve`/`sweep`) always produces the
        exact same ids, so a `Profile`'s `point_ids`/`line_ids` computed
        against one expansion still resolve correctly against a second,
        independently-computed one.

        A stale `source_entity_ids`/`direction.line_id`/`mirror_line_id`
        entry (the source was since deleted) is skipped rather than
        raising - the same "tolerate drift at read time" convention every
        other derived-geometry read path in this codebase already follows
        (e.g. `SubShapeRef` resolution's own fail-closed-per-reference, not
        fail-closed-for-everything, shape)."""
        if not self.pattern_instances and not self.mirror_instances:
            return self
        points = dict(self.points)
        entities: dict[str, SketchEntity] = dict(self.entities)
        for instance in self.pattern_instances.values():
            self._expand_pattern_instance(instance, points, entities)
        for instance in self.mirror_instances.values():
            self._expand_mirror_instance(instance, points, entities)
        return replace(self, points=points, entities=entities)

    def _expand_pattern_instance(
        self, instance: SketchPatternInstance, points: dict[str, Point], entities: dict[str, SketchEntity]
    ) -> None:
        """Row-major grid expansion (`index = i * count_2 + j`, `i` along
        `direction_1`, `j` along `direction_2`) - see `SketchPatternInstance`'s
        own docstring. `count_2 == 1` (the overwhelmingly common, single-
        direction case) collapses `range(instance.count_2)` to `[0]`, so
        `index` reduces to plain `i` and the id scheme is byte-for-byte
        identical to this method's own pre-two-direction shape - no
        migration needed for an already-persisted single-direction
        instance."""
        try:
            dx1, dy1 = self._pattern_direction_unit_vector(instance.direction_1)
        except (KeyError, ValueError):
            return  # Stale direction reference - tolerate drift, produce no instances.
        if instance.reverse_1:
            dx1, dy1 = -dx1, -dy1
        dx2 = dy2 = 0.0
        if instance.count_2 > 1:
            if instance.direction_2 is None:
                return  # Malformed (count_2 > 1 with no direction_2) - tolerate drift.
            try:
                dx2, dy2 = self._pattern_direction_unit_vector(instance.direction_2)
            except (KeyError, ValueError):
                return
            if instance.reverse_2:
                dx2, dy2 = -dx2, -dy2

        for i in range(instance.count_1):
            for j in range(instance.count_2):
                index = i * instance.count_2 + j
                if index == 0:
                    continue  # The untouched seed - never recreated.
                offset_x = dx1 * instance.spacing_1 * i + dx2 * instance.spacing_2 * j
                offset_y = dy1 * instance.spacing_1 * i + dy2 * instance.spacing_2 * j

                def transform(
                    x: float, y: float, offset_x: float = offset_x, offset_y: float = offset_y
                ) -> tuple[float, float]:
                    return (x + offset_x, y + offset_y)

                for entity_id in instance.source_entity_ids:
                    entity = self.entities.get(entity_id)
                    if entity is None:
                        continue
                    self._place_transformed_entity(
                        entity,
                        points,
                        entities,
                        new_id_prefix=f"{instance.id}#{index}#",
                        point_id_prefix=f"{instance.id}#p{index}#",
                        transform=transform,
                        swap_arc_endpoints=False,
                    )

    def _expand_mirror_instance(
        self, instance: SketchMirrorInstance, points: dict[str, Point], entities: dict[str, SketchEntity]
    ) -> None:
        mirror_line = self.entities.get(instance.mirror_line_id)
        if not isinstance(mirror_line, Line):
            return  # Stale mirror-line reference - tolerate drift.
        line_start = self.points.get(mirror_line.start_point_id)
        line_end = self.points.get(mirror_line.end_point_id)
        if line_start is None or line_end is None:
            return
        ab_x, ab_y = line_end.x - line_start.x, line_end.y - line_start.y
        ab_len_sq = ab_x * ab_x + ab_y * ab_y
        if ab_len_sq == 0:
            return  # Zero-length mirror line - no well-defined reflection.

        def transform(x: float, y: float) -> tuple[float, float]:
            # Standard point-across-a-line reflection: project onto the
            # (infinite) line through mirror_line's own two Points, then
            # go the same distance again past that foot of perpendicular.
            ap_x, ap_y = x - line_start.x, y - line_start.y
            t = (ap_x * ab_x + ap_y * ab_y) / ab_len_sq
            foot_x, foot_y = line_start.x + t * ab_x, line_start.y + t * ab_y
            return (2 * foot_x - x, 2 * foot_y - y)

        for entity_id in instance.source_entity_ids:
            entity = self.entities.get(entity_id)
            if entity is None:
                continue
            self._place_transformed_entity(
                entity,
                points,
                entities,
                new_id_prefix=f"{instance.id}#m#",
                point_id_prefix=f"{instance.id}#pm#",
                transform=transform,
                # A reflection has negative determinant - it reverses
                # apparent winding, so an Arc's own fixed "CCW from start to
                # end" convention would otherwise trace the wrong (reflex)
                # arc once naively transformed. Swapping which reflected
                # Point plays start vs end restores the correct visual arc -
                # the exact same fix `app.document.extrude.wire_for_profile`
                # already applies for a mirrored 3D basis (see
                # `is_mirrored_basis`'s own doc comment there).
                swap_arc_endpoints=True,
            )

    def _place_transformed_entity(
        self,
        entity: "Line | Circle | Arc | Ellipse | EllipseArc",
        points: dict[str, Point],
        entities: dict[str, SketchEntity],
        *,
        new_id_prefix: str,
        point_id_prefix: str,
        transform,
        swap_arc_endpoints: bool,
    ) -> None:
        """Shared by `_expand_pattern_instance`/`_expand_mirror_instance`:
        places one transformed copy of `entity` into `points`/`entities`.
        Two source entities sharing an original Point (e.g. two connected
        Lines in a picked chain) always produce the same synthetic Point id
        for that shared corner (`point_id_prefix` is fixed per instance/
        index, so the same original id always maps to the same synthetic
        one) - this is what keeps a patterned/mirrored *chain* connected in
        the copy, exactly like the original."""

        def transformed_point(original_point_id: str) -> str:
            original = self.points[original_point_id]
            new_x, new_y = transform(original.x, original.y)
            # Welding fix (found via testing, not anticipated in the
            # original design): a transformed Point that lands back on its
            # own source Point's exact position - always true for a Mirror
            # instance's own axis-crossing Points (the fixed points of a
            # reflection), never true for a Pattern instance's own pure
            # translation unless spacing is degenerate (already rejected at
            # creation) - reuses the *original* Point id instead of minting
            # a synthetic one. Without this, mirroring a half-profile drawn
            # up to its own centerline (the single most common real-world
            # reason to mirror a sketch at all) would leave the real half
            # and its own derived mirror image as two disjoint open chains
            # that only ever *look* connected, never reported as one closed
            # loop by detect_profile's own id-based connectivity walk - see
            # this phase's own status.md/scope-doc entry for the full
            # reasoning. This never changes Pattern's own output (no fixed
            # points under a non-zero translation).
            if math.isclose(new_x, original.x, abs_tol=1e-9) and math.isclose(new_y, original.y, abs_tol=1e-9):
                return original_point_id
            new_id = f"{point_id_prefix}{original_point_id}"
            if new_id not in points:
                points[new_id] = Point(id=new_id, x=new_x, y=new_y)
            return new_id

        new_id = f"{new_id_prefix}{entity.id}"
        if isinstance(entity, Line):
            entities[new_id] = Line(
                id=new_id,
                start_point_id=transformed_point(entity.start_point_id),
                end_point_id=transformed_point(entity.end_point_id),
                construction=entity.construction,
            )
        elif isinstance(entity, Circle):
            entities[new_id] = Circle(
                id=new_id,
                center_point_id=transformed_point(entity.center_point_id),
                radius_point_id=transformed_point(entity.radius_point_id),
                # No real solver constraint backs a synthetic pattern/mirror
                # instance (see this method's own docstring) - these three
                # fields are solver-only bookkeeping that neither
                # `profile.py` nor `wire_for_profile` ever reads (confirmed
                # by direct inspection - both only ever touch
                # center_point_id/radius_point_id/radius()), so placeholder
                # empty values are safe here.
                radius_constraint_id="",
                cardinal_point_ids=[],
                cardinal_constraint_ids=[],
                construction=entity.construction,
            )
        elif isinstance(entity, Arc):
            start_point_id = entity.end_point_id if swap_arc_endpoints else entity.start_point_id
            end_point_id = entity.start_point_id if swap_arc_endpoints else entity.end_point_id
            entities[new_id] = Arc(
                id=new_id,
                center_point_id=transformed_point(entity.center_point_id),
                start_point_id=transformed_point(start_point_id),
                end_point_id=transformed_point(end_point_id),
                radius_constraint_id="",
                end_radius_constraint_id="",
                construction=entity.construction,
            )
        elif isinstance(entity, Ellipse):
            # Every one of the 5 defining Points transformed independently
            # (like Circle's own center/radius pair above), not derived
            # from each other - `transform` is a pure geometric map
            # (translation or reflection) well-defined for any (x, y)
            # regardless of how that Point's original position came to be,
            # and both kinds of transform this module ever applies
            # (translation, reflection) preserve the AtMidpoint symmetry
            # `major_point_neg_id`/`minor_point_neg_id` need automatically
            # (an affine map always sends a midpoint to the midpoint of the
            # transformed endpoints) - so no special-case re-derivation of
            # the negative tips is needed here, unlike what a first glance
            # might suggest.
            entities[new_id] = Ellipse(
                id=new_id,
                center_point_id=transformed_point(entity.center_point_id),
                major_point_id=transformed_point(entity.major_point_id),
                major_point_neg_id=transformed_point(entity.major_point_neg_id),
                major_constraint_id="",
                major_midpoint_constraint_id="",
                minor_point_id=transformed_point(entity.minor_point_id),
                minor_point_neg_id=transformed_point(entity.minor_point_neg_id),
                minor_constraint_id="",
                minor_midpoint_constraint_id="",
                major_axis_line_id="",
                minor_axis_line_id="",
                perpendicular_constraint_id="",
                construction=entity.construction,
            )
        elif isinstance(entity, EllipseArc):
            # Same swap_arc_endpoints reasoning as the Arc branch above - a
            # reflection reverses orientation for *any* curve, ellipse or
            # circle alike, so the same fix applies unchanged. Rotation
            # needs no special handling either: EllipseArc.rotation() is
            # always re-derived from center/major_point's own (now
            # transformed) positions, exactly like Ellipse's above, so a
            # reflected major_point already encodes the correctly-flipped
            # axis direction with no extra intervention.
            start_point_id = entity.end_point_id if swap_arc_endpoints else entity.start_point_id
            end_point_id = entity.start_point_id if swap_arc_endpoints else entity.end_point_id
            entities[new_id] = EllipseArc(
                id=new_id,
                center_point_id=transformed_point(entity.center_point_id),
                major_point_id=transformed_point(entity.major_point_id),
                minor_point_id=transformed_point(entity.minor_point_id),
                start_point_id=transformed_point(start_point_id),
                end_point_id=transformed_point(end_point_id),
                major_constraint_id="",
                minor_constraint_id="",
                major_axis_line_id="",
                minor_axis_line_id="",
                perpendicular_constraint_id="",
                start_on_ellipse_constraint_id="",
                end_on_ellipse_constraint_id="",
                construction=entity.construction,
            )
        # Every other SketchEntity subclass is already excluded by
        # `_patternable_entities` at creation/update time, so nothing else
        # reaches here.

    def _existing_point_at(
        self, x: float, y: float, *, exclude_ids: frozenset[str] = frozenset(), epsilon: float = 1e-6
    ) -> "Point | None":
        """The first existing Point within `epsilon` of `(x, y)` whose id
        isn't in `exclude_ids` and that is not an axis tip, or None.

        On-device feedback (a Line trimmed/extended to meet a Circle, then
        that Circle itself trimmed at the very same spot, formed a wedge
        that visually looked closed but never registered as a closed
        profile): `trim_or_extend_line`/`trim_or_extend_arc`/`trim_circle`
        all place a fresh (or moved) Point at a *computed* target position -
        purely geometric, with no awareness of whether some other entity's
        Point already sits there. Two different Point objects at the same
        `(x, y)` are not topologically connected on their own, so
        `detect_profile`'s connectivity walk (`app.sketch.profile`) never
        saw the two as one loop.

        This is the lookup half of the fix - each trim/extend call site
        checks this *before* creating/moving its own Point, then ties the
        result together with `add_coincident_constraint` if found (see each
        call site). Uses a real Constraint rather than merging the Point
        objects themselves, consistent with how this Sketch always
        represents coincidence elsewhere (`add_coincident_constraint`'s own
        doc comment) - and `_coincident_canonical_ids` (`app.sketch.
        profile`) already treats any such pair as one graph node for loop
        detection, so no change was needed there at all.
        """
        # An axis tip (docs/origin-scope.md 5.1) is never reused: it is pinned, hidden, and would tie the user's geometry to the axis Line's end.
        tips = self.origin_geometry_point_ids - {self.origin_point_id}
        for point in self.points.values():
            if point.id in exclude_ids or point.id in tips:
                continue
            if math.hypot(point.x - x, point.y - y) <= epsilon:
                return point
        return None

    def _point_deletion_blocker(self, point_id: str, *, exclude_entity_id: str | None = None) -> str | None:
        """A human-readable reason this Point cannot be deleted, or None if
        deletion is safe. A Point is only ever deleted explicitly, never as
        an automatic side effect of deleting something that references it -
        so deletion is blocked outright while anything still depends on it.

        [exclude_entity_id], when given, skips that one entity in the
        traversal - not for deletion itself (nothing else calls this with
        it set), but reused as-is by `trim_or_extend_line` to answer a
        different question with the exact same logic: "is this Point
        referenced by anything *other than* the Line I'm about to repoint"
        (the Line obviously references its own endpoint - that's not
        sharing, it's the entity being modified). Constraint references are
        never excluded, even ones that happen to be about this same Line
        (e.g. its own length dimension) - any constraint reference at all
        means the Point is meaningfully constrained/shared, the same
        conservative default `trim_or_extend_line` needs."""
        if point_id == self._origin_point_id:
            return "Cannot delete the sketch's origin point"
        if point_id in self.origin_geometry_point_ids:
            return f"Cannot delete the end of the sketch's {self.world_axis_of(point_id).upper()} axis"
        for entity in self.entities.values():
            if entity.id == exclude_entity_id:
                continue
            if isinstance(entity, Line) and point_id in entity.endpoint_point_ids():
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Circle) and point_id in (entity.center_point_id, entity.radius_point_id):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Arc) and point_id in (
                entity.center_point_id,
                entity.start_point_id,
                entity.end_point_id,
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Ellipse) and point_id in (
                entity.center_point_id,
                entity.major_point_id,
                entity.major_point_neg_id,
                entity.minor_point_id,
                entity.minor_point_neg_id,
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Polygon) and point_id in (
                entity.center_point_id,
                *entity.vertex_point_ids,
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Slot) and point_id in (
                entity.center1_point_id,
                entity.center2_point_id,
                entity.a_point_id,
                entity.b_point_id,
                entity.c_point_id,
                entity.d_point_id,
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Rectangle) and point_id in (
                *entity.corner_point_ids,
                *((entity.center_point_id,) if entity.center_point_id else ()),
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, Spline) and (
                point_id in entity.through_point_ids or point_id in entity.control_point_ids
            ):
                return f"Point is still referenced by {self.describe(entity.id)}"
            if isinstance(entity, TextEntity) and point_id == entity.anchor_point_id:
                return f"Point is still referenced by {self.describe(entity.id)}"
        for constraint in self.constraints.values():
            if point_id in constraint.point_ids():
                return f"Point is still referenced by {self.describe(constraint.id)}"
        return None

    @staticmethod
    def _entity_defining_point_ids(entity: "SketchEntity") -> tuple[str, ...]:
        """Every Point id `entity` itself references - the reverse
        direction of `_point_deletion_blocker`'s own per-type checks above
        (that method asks "does *any* entity reference this Point";
        this asks "which Points does *this* entity reference"). Used by
        `_prune_orphaned_points`'s own callers (`delete_line`/`delete_
        circle`/etc., `trim_circle`) to gather candidate Points to check
        right after removing whatever referenced them - doesn't need to be
        exhaustive to be safe, since `_prune_orphaned_points` always
        re-verifies each candidate via `_point_deletion_blocker` (which
        *is* exhaustive) before actually deleting anything; missing a
        candidate here just means a genuinely orphaned Point survives
        (the pre-existing, safe default), never that a still-needed one
        gets removed."""
        if isinstance(entity, Line):
            return entity.endpoint_point_ids()
        if isinstance(entity, Circle):
            return (entity.center_point_id, entity.radius_point_id, *entity.cardinal_point_ids)
        if isinstance(entity, Arc):
            return (entity.center_point_id, entity.start_point_id, entity.end_point_id)
        if isinstance(entity, Ellipse):
            return (
                entity.center_point_id,
                entity.major_point_id,
                entity.major_point_neg_id,
                entity.minor_point_id,
                entity.minor_point_neg_id,
            )
        if isinstance(entity, EllipseArc):
            return (
                entity.center_point_id,
                entity.major_point_id,
                entity.minor_point_id,
                entity.start_point_id,
                entity.end_point_id,
            )
        if isinstance(entity, Polygon):
            return (entity.center_point_id, *entity.vertex_point_ids)
        if isinstance(entity, Slot):
            return (
                entity.center1_point_id,
                entity.center2_point_id,
                entity.a_point_id,
                entity.b_point_id,
                entity.c_point_id,
                entity.d_point_id,
            )
        if isinstance(entity, Rectangle):
            return (
                *entity.corner_point_ids,
                *((entity.center_point_id,) if entity.center_point_id else ()),
            )
        if isinstance(entity, Spline):
            return (*entity.through_point_ids, *entity.control_point_ids)
        if isinstance(entity, TextEntity):
            return (entity.anchor_point_id,)
        return ()

    def _prune_orphaned_points(self, candidate_ids: Iterable[str]) -> list[str]:
        """On-device feedback ("when deleting lines, curves, trimming I end
        up with floating, redundant points"): deleting/trimming an entity
        has always deliberately left its own defining Points behind (see
        every `delete_line`/`delete_circle`/etc.'s own doc comment - a
        Point might still be shared with something else), which is correct
        as a *default* but leaves genuinely orphaned Points around forever
        once nothing else references them - most visibly `trim_circle`,
        whose old Circle's `radius_point_id`/`cardinal_point_ids` are never
        reused by the Arc it becomes.

        Removes each candidate Point that `_point_deletion_blocker` finds
        no remaining reference to (exactly `delete_point`'s own safety
        check, just applied automatically to a batch of "might now be
        orphaned" candidates instead of raising on a single explicit
        request) - never touches a Point still shared with anything else,
        by construction. Returns the ids actually removed, so callers can
        report them to a client that needs to also drop them from its own
        local cache (and undo needs to know what to recreate)."""
        removed: list[str] = []
        for point_id in candidate_ids:
            if point_id not in self.points:
                continue
            if self._point_deletion_blocker(point_id) is None:
                del self.points[point_id]
                self.external_references.pop(point_id, None)
                removed.append(point_id)
        return removed

    def is_reference(self, item_id: str) -> bool:
        """Whether a Point or an entity is a reference helper (see `reference_ids`)."""
        return item_id in self.reference_ids

    def mark_reference(self, *item_ids: str) -> None:
        """Marks Points / entities as reference helpers."""
        self.reference_ids.update(item_ids)

    def unmark_reference(self, *item_ids: str) -> None:
        """Real geometry took one of these over (a non-reference convert reused it): it is no longer a helper."""
        self.reference_ids.difference_update(item_ids)

    def prune_unused_reference_helpers(self) -> tuple[list[str], list[str]]:
        """Removes every reference helper nothing depends on any more, and returns (removed entity ids, removed Point ids).

        A flagged Line / Circle / Arc is *used* while a constraint reaches any of its Points from outside the shape (a dimension, an at-midpoint, a point-on-line,
        a coincident...: the constraints that only hold the shape together, such as a converted circle's own Fix and radius constraints, do not count) or while any
        other entity, flagged or not, shares one of its Points. A flagged Point is used while any entity or constraint holds it. Nothing unflagged is ever removed,
        and a Sketch with no flagged ids is untouched, so this is safe to call after any deletion. Run to a fixed point: removing one helper can free the next."""
        from app.sketch.reference_dimensions import used_ids as measured_ids

        removed_entities: list[str] = []
        removed_points: list[str] = []
        changed = True
        while changed and self.reference_ids:
            changed = False
            measured = measured_ids(self) if self.reference_dimensions else set()  # a reference dimension keeps what it measures (and the Points it stands on)
            for entity_id in [i for i in self.reference_ids if i in self.entities]:
                entity = self.entities[entity_id]
                if not isinstance(entity, (Line, Circle, Arc)):
                    continue
                own_points = set(self._entity_defining_point_ids(entity))
                if entity_id in measured or own_points & measured or self._reference_helper_in_use(entity, own_points):
                    continue
                internal = [cid for cid, c in self.constraints.items() if c.point_ids() and set(c.point_ids()) <= own_points]
                for constraint_id in internal:
                    del self.constraints[constraint_id]
                del self.entities[entity_id]
                self.reference_ids.discard(entity_id)
                removed_entities.append(entity_id)
                changed = True
            flagged_points = [pid for pid in self.reference_ids if pid in self.points]
            for point_id in flagged_points:
                if point_id not in measured and self._point_deletion_blocker(point_id) is None:
                    del self.points[point_id]
                    self.external_references.pop(point_id, None)
                    self.reference_ids.discard(point_id)
                    removed_points.append(point_id)
                    changed = True
        self.reference_ids.intersection_update(set(self.points) | set(self.entities))
        return removed_entities, removed_points

    def _reference_helper_in_use(self, helper, own_points: set[str]) -> bool:
        if any(helper.id in group.source_entity_ids for group in self.live_offset_groups()):
            return True  # the source of a linked offset (W1): the group holds its members to it
        for constraint in self.constraints.values():
            constraint_points = set(constraint.point_ids())
            if constraint_points & own_points and not constraint_points <= own_points:
                return True
        for other in self.entities.values():
            if other.id == helper.id:
                continue
            if other.id in self.reference_ids:
                continue  # another helper sharing a Point (two converted edges meeting at a corner) is not a reason to keep this one
            if set(self._entity_defining_point_ids(other)) & own_points:
                return True
        return False

    def delete_point(self, point_id: str) -> None:
        if point_id not in self.points:
            raise KeyError(point_id)
        blocker = self._point_deletion_blocker(point_id)
        if blocker is not None:
            raise ValueError(blocker)
        del self.points[point_id]
        self.external_references.pop(point_id, None)

    def add_distance_constraint(
        self,
        point_a_id: str,
        point_b_id: str,
        distance: float,
        orientation: Literal["linear", "horizontal", "vertical"] = "linear",
        *,
        provisional: bool = False,
    ) -> DistanceConstraint:
        if point_a_id not in self.points:
            raise KeyError(point_a_id)
        if point_b_id not in self.points:
            raise KeyError(point_b_id)
        if point_a_id == point_b_id:
            raise ValueError("A distance constraint cannot reference the same point twice")

        constraint = DistanceConstraint(
            id=str(uuid.uuid4()),
            point_a_id=point_a_id,
            point_b_id=point_b_id,
            distance=distance,
            orientation=orientation,
            provisional=provisional,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def _seed_polygon_edge_axis_rotation(self, line_id: str, *, vertical: bool) -> None:
        """Pre-seeds a Regular Polygon's own vertices to the exact rotation
        that makes `line_id` (one of its own `line_ids`) horizontal/
        vertical, before a Horizontal/VerticalConstraint referencing it is
        ever solved. A no-op if `line_id` isn't a Polygon's own edge.

        Bug fix (on-device feedback: "user places polygon > applies
        horizontal constraint to one side > polygon doesn't fully solve
        and looks wrong"): confirmed directly against the real solver that
        an 8-or-more-sided Polygon's own already-redundant EqualRadius/
        Angle chain (see `Polygon`'s own docstring) makes the *exactly*
        rotationally-symmetric seed `add_polygon` itself always leaves
        behind a genuine saddle point for py-slvs's own Newton solve once
        Horizontal/Vertical is added on top - `result_code` 2 (a real,
        non-ambiguous failure, not the 4/5 this module's residual-
        verification override already rescues), the shape never rotating
        at all. A small symmetry-breaking nudge escapes it for a modest
        side count (confirmed working up to ~11 sides, worse at higher
        counts), but the minimum nudge needed to escape keeps growing with
        side count - probed directly up to a 20-gon, where even a nudge
        approaching half a vertex's own angular spacing still failed to
        escape it, so no single fixed-magnitude nudge is a robust fix.

        The actual fix needs no nudge or search at all: equal radii plus
        equal central angles alone already pin everything about a Regular
        Polygon except one remaining rotation (see `Polygon`'s own
        docstring), so the exact rotation Horizontal/Vertical needs is
        closed-form, not something Newton should ever have to find by
        iteration - solved directly here and seeded onto every vertex
        up front, the same "pre-seed the expected answer rather than trust
        Newton's own initial guess" idea `router._reseed_distance_
        constraint_free_point` already uses for a different degenerate-
        seed class. Confirmed empirically across every side count 3-32 and
        every starting edge index: converges in one clean pass
        (`result_code == 0`) every time this way, alone or stacked with a
        further across-flats LineDistanceConstraint (with or without
        reference circles or the centre Coincident to the origin).
        """
        for polygon in self.polygons():
            if line_id not in polygon.line_ids:
                continue
            edge_index = polygon.line_ids.index(line_id)
            center = self.points.get(polygon.center_point_id)
            v0 = self.points.get(polygon.vertex_point_ids[edge_index])
            v1 = self.points.get(polygon.vertex_point_ids[(edge_index + 1) % polygon.sides])
            if center is None or v0 is None or v1 is None:
                return
            a0 = math.atan2(v0.y - center.y, v0.x - center.x)
            a1 = math.atan2(v1.y - center.y, v1.x - center.x)
            # Vector-average mid-angle (not a naive (a0+a1)/2 - that breaks
            # across the +-pi wraparound) - the direction from centre to
            # this edge's own midpoint.
            mid = math.atan2(math.sin(a0) + math.sin(a1), math.cos(a0) + math.cos(a1))
            # A Horizontal edge needs its own midpoint radius pointing
            # straight up or down (+-pi/2); Vertical needs it pointing
            # straight left or right (0 or pi) - whichever of the two is
            # nearer the current mid angle, preserving which side of the
            # Polygon this edge already sits on rather than an arbitrary
            # flip (same "preserve current side" reasoning
            # `_reseed_distance_constraint_free_point` uses).
            candidates = (0.0, math.pi) if vertical else (math.pi / 2, -math.pi / 2)
            target = min(candidates, key=lambda c: abs(((mid - c + math.pi) % (2 * math.pi)) - math.pi))
            theta = target - mid
            cos_t, sin_t = math.cos(theta), math.sin(theta)
            for vertex_id in polygon.vertex_point_ids:
                vertex = self.points.get(vertex_id)
                if vertex is None:
                    continue
                dx, dy = vertex.x - center.x, vertex.y - center.y
                vertex.x = center.x + dx * cos_t - dy * sin_t
                vertex.y = center.y + dx * sin_t + dy * cos_t
            return

    def add_vertical_constraint(self, line_id: str) -> VerticalConstraint:
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        self._seed_polygon_edge_axis_rotation(line_id, vertical=True)

        constraint = VerticalConstraint(
            id=str(uuid.uuid4()),
            line_id=line_id,
            point_a_id=line.start_point_id,
            point_b_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_horizontal_constraint(self, line_id: str) -> HorizontalConstraint:
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        self._seed_polygon_edge_axis_rotation(line_id, vertical=False)

        constraint = HorizontalConstraint(
            id=str(uuid.uuid4()),
            line_id=line_id,
            point_a_id=line.start_point_id,
            point_b_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_angle_constraint(
        self, line1_id: str, line2_id: str, angle_degrees: float, quadrant: int | None = None
    ) -> AngleConstraint:
        """`quadrant` (0-3, see `AngleConstraint.quadrant`) says which of the four angles at the vertex the value is; None keeps the
        nearest-to-the-current-shape rule."""
        if quadrant is not None and quadrant not in (0, 1, 2, 3):
            raise ValueError(f"quadrant must be 0-3, got {quadrant!r}")
        line1 = self.entities.get(line1_id)
        if not isinstance(line1, Line):
            raise KeyError(line1_id)
        line2 = self.entities.get(line2_id)
        if not isinstance(line2, Line):
            raise KeyError(line2_id)
        if line1_id == line2_id:
            raise ValueError("An angle constraint cannot reference the same line twice")

        constraint = AngleConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            angle_degrees=angle_degrees,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
            quadrant=quadrant,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_coincident_constraint(self, point_a_id: str, point_b_id: str) -> CoincidentConstraint:
        if point_a_id not in self.points:
            raise KeyError(point_a_id)
        if point_b_id not in self.points:
            raise KeyError(point_b_id)
        if point_a_id == point_b_id:
            raise ValueError("A coincident constraint cannot reference the same point twice")

        constraint = CoincidentConstraint(
            id=str(uuid.uuid4()), point_a_id=point_a_id, point_b_id=point_b_id
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def _two_lines_or_raise(self, line1_id: str, line2_id: str) -> tuple[Line, Line]:
        line1 = self.entities.get(line1_id)
        if not isinstance(line1, Line):
            raise KeyError(line1_id)
        line2 = self.entities.get(line2_id)
        if not isinstance(line2, Line):
            raise KeyError(line2_id)
        if line1_id == line2_id:
            raise ValueError("A constraint cannot reference the same line twice")
        return line1, line2

    def add_parallel_constraint(self, line1_id: str, line2_id: str) -> ParallelConstraint:
        line1, line2 = self._two_lines_or_raise(line1_id, line2_id)

        constraint = ParallelConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_perpendicular_constraint(self, line1_id: str, line2_id: str) -> PerpendicularConstraint:
        line1, line2 = self._two_lines_or_raise(line1_id, line2_id)

        constraint = PerpendicularConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_equal_length_constraint(self, line1_id: str, line2_id: str) -> EqualLengthConstraint:
        line1, line2 = self._two_lines_or_raise(line1_id, line2_id)

        constraint = EqualLengthConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_line_distance_constraint(
        self, line1_id: str, line2_id: str, distance: float
    ) -> LineDistanceConstraint:
        line1, line2 = self._two_lines_or_raise(line1_id, line2_id)

        # See `_signed_point_line_distance`'s own doc comment for why this
        # can't just store the caller's plain positive magnitude.
        current = _signed_point_line_distance(
            self.points[line2.start_point_id], self.points[line1.start_point_id], self.points[line1.end_point_id]
        )
        signed_distance = -abs(distance) if current < 0 else abs(distance)

        constraint = LineDistanceConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            distance=signed_distance,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_collinear_constraint(self, line1_id: str, line2_id: str) -> CollinearConstraint:
        line1, line2 = self._two_lines_or_raise(line1_id, line2_id)

        constraint = CollinearConstraint(
            id=str(uuid.uuid4()),
            line1_id=line1_id,
            line2_id=line2_id,
            line1_start_id=line1.start_point_id,
            line1_end_id=line1.end_point_id,
            line2_start_id=line2.start_point_id,
            line2_end_id=line2.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def _center_radius_point_ids(
        self, entity_id: str, *, radius_point_id: str | None = None
    ) -> tuple[str, str]:
        """Resolves a Circle or Arc id to its (center, radius-defining rim)
        Point id pair - either rim Point works for TangentConstraint/
        EqualRadiusConstraint's purposes (both are already equidistant from
        center by construction, see Circle's/Arc's own radius
        DistanceConstraint(s)). `radius_point_id` optionally picks which of
        an Arc's two rim Points (start or end) to resolve to - needed when
        more than one independent tie to the same Arc's radius is required
        (e.g. a Slot's second end-cap Arc, whose two rim Points each need
        their own EqualRadiusConstraint back to the first arc, since unlike
        Circle an Arc has no single "the" rim Point)."""
        entity = self.entities.get(entity_id)
        if isinstance(entity, Circle):
            if radius_point_id is not None and radius_point_id != entity.radius_point_id:
                raise ValueError(f"{self.describe(radius_point_id)} is not a rim point of {self.describe(entity_id)}")
            return entity.center_point_id, entity.radius_point_id
        if isinstance(entity, Arc):
            if radius_point_id is not None:
                if radius_point_id not in (entity.start_point_id, entity.end_point_id):
                    raise ValueError(f"{self.describe(radius_point_id)} is not a rim point of {self.describe(entity_id)}")
                return entity.center_point_id, radius_point_id
            return entity.center_point_id, entity.start_point_id
        raise KeyError(entity_id)

    def add_arc_length_constraint(self, arc_id: str, length: float) -> ArcLengthConstraint:
        """Bug report 2026-11-18 part D: pins an Arc's length (see `ArcLengthConstraint`). The value must be more than 0 and less than a
        full turn at the Arc's current radius."""
        arc = self.entities.get(arc_id)
        if not isinstance(arc, Arc):
            raise KeyError(arc_id)
        check_arc_length_value(length, arc.radius(self.points))
        constraint = ArcLengthConstraint(
            id=str(uuid.uuid4()),
            arc_id=arc_id,
            center_point_id=arc.center_point_id,
            start_point_id=arc.start_point_id,
            end_point_id=arc.end_point_id,
            length=length,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_horizontal_angle_constraint(
        self, line_id: str, angle_degrees: float, quadrant: int | None = None
    ) -> HorizontalAngleConstraint:
        """Bug report 2026-11-18 part D: a Line's angle to the horizontal (see `HorizontalAngleConstraint` for `quadrant`)."""
        if quadrant is not None and quadrant not in (0, 1, 2, 3):
            raise ValueError(f"quadrant must be 0-3, got {quadrant!r}")
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        check_angle_value(angle_degrees)
        constraint = HorizontalAngleConstraint(
            id=str(uuid.uuid4()),
            line_id=line_id,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
            angle_degrees=angle_degrees,
            quadrant=quadrant,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_point_angle_constraint(
        self, vertex_point_id: str, point1_id: str, point2_id: str, angle_degrees: float, quadrant: int | None = None
    ) -> PointAngleConstraint:
        """Bug report 2026-11-18 part D: the angle at `vertex_point_id` between the rays to the other two (see `PointAngleConstraint`)."""
        if quadrant is not None and quadrant not in (0, 1, 2, 3):
            raise ValueError(f"quadrant must be 0-3, got {quadrant!r}")
        for point_id in (vertex_point_id, point1_id, point2_id):
            if point_id not in self.points:
                raise KeyError(point_id)
        if len({vertex_point_id, point1_id, point2_id}) != 3:
            raise ValueError("A three-point angle needs three different points")
        check_angle_value(angle_degrees)
        constraint = PointAngleConstraint(
            id=str(uuid.uuid4()),
            vertex_point_id=vertex_point_id,
            point1_id=point1_id,
            point2_id=point2_id,
            angle_degrees=angle_degrees,
            quadrant=quadrant,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def _circle_own_point_ids(self, circle_or_arc_id: str) -> set[str]:
        entity = self.entities.get(circle_or_arc_id)
        return set(self._entity_defining_point_ids(entity)) if entity is not None else set()

    def add_point_circle_distance_constraint(
        self, point_id: str, circle_or_arc_id: str, distance: float, side: str = "min"
    ) -> PointCircleDistanceConstraint:
        """Bug report 2026-11-18 part D: the nearest ("min") or farthest ("max") distance from a Point to a Circle or Arc (see
        `PointCircleDistanceConstraint`). Refused for a Point of the circle itself, a Point on its centre, and a value not above 0."""
        if side not in ("min", "max"):
            raise ValueError(f"side must be 'min' or 'max', got {side!r}")
        if point_id not in self.points:
            raise KeyError(point_id)
        center_point_id, radius_point_id = self._center_radius_point_ids(circle_or_arc_id)
        if point_id in self._circle_own_point_ids(circle_or_arc_id):
            raise ValueError("That point belongs to the circle itself")
        point, center = self.points[point_id], self.points[center_point_id]
        if math.hypot(point.x - center.x, point.y - center.y) < 1e-9:
            raise ValueError("The point is on the centre, so the nearest and farthest points of the circle are not defined")
        check_length_value(distance)
        constraint = PointCircleDistanceConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            circle_or_arc_id=circle_or_arc_id,
            center_point_id=center_point_id,
            radius_point_id=radius_point_id,
            distance=distance,
            side=side,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_circle_circle_distance_constraint(
        self, entity1_id: str, entity2_id: str, distance: float, side: str = "min"
    ) -> CircleCircleDistanceConstraint:
        """Bug report 2026-11-18 part D: the gap ("min") or overall size ("max") of two Circles / Arcs along their centre line (see
        `CircleCircleDistanceConstraint`). Refused for one entity twice, concentric circles, a gap between circles that overlap now, and
        a value not above 0."""
        if side not in ("min", "max"):
            raise ValueError(f"side must be 'min' or 'max', got {side!r}")
        if entity1_id == entity2_id:
            raise ValueError("A distance between circles needs two different circles")
        center1_id, radius1_id = self._center_radius_point_ids(entity1_id)
        center2_id, radius2_id = self._center_radius_point_ids(entity2_id)
        c1, r1, c2, r2 = (self.points[i] for i in (center1_id, radius1_id, center2_id, radius2_id))
        d = math.hypot(c2.x - c1.x, c2.y - c1.y)
        if center1_id == center2_id or d < 1e-9:
            raise ValueError("The circles are concentric, so there is no line between their centres to measure along")
        if side == "min" and d < math.hypot(r1.x - c1.x, r1.y - c1.y) + math.hypot(r2.x - c2.x, r2.y - c2.y):
            raise ValueError("The circles overlap, so there is no gap between them to dimension")
        check_length_value(distance)
        constraint = CircleCircleDistanceConstraint(
            id=str(uuid.uuid4()),
            entity1_id=entity1_id,
            center1_point_id=center1_id,
            radius1_point_id=radius1_id,
            entity2_id=entity2_id,
            center2_point_id=center2_id,
            radius2_point_id=radius2_id,
            distance=distance,
            side=side,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_line_circle_distance_constraint(
        self, line_id: str, circle_or_arc_id: str, distance: float, side: str = "min"
    ) -> LineCircleDistanceConstraint:
        """Bug report 2026-11-18 part D: from a Line to a Circle's / Arc's tangent side ("min") or far side ("max") (see
        `LineCircleDistanceConstraint`). Refused for a Line that cuts the circle now (tangent side only), a Line of no length, and a value
        not above 0."""
        if side not in ("min", "max"):
            raise ValueError(f"side must be 'min' or 'max', got {side!r}")
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        center_point_id, radius_point_id = self._center_radius_point_ids(circle_or_arc_id)
        a, b = self.points[line.start_point_id], self.points[line.end_point_id]
        c, r = self.points[center_point_id], self.points[radius_point_id]
        length = math.hypot(b.x - a.x, b.y - a.y)
        if length < 1e-9:
            raise ValueError("The line has no length")
        if center_point_id in (line.start_point_id, line.end_point_id):
            raise ValueError("The line ends on the circle's centre")
        centre_distance = abs((c.x - a.x) * (b.y - a.y) - (c.y - a.y) * (b.x - a.x)) / length
        if side == "min" and centre_distance <= math.hypot(r.x - c.x, r.y - c.y):
            raise ValueError("The line cuts the circle, so there is no tangent-side distance to dimension")
        check_length_value(distance)
        constraint = LineCircleDistanceConstraint(
            id=str(uuid.uuid4()),
            line_id=line_id,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
            circle_or_arc_id=circle_or_arc_id,
            center_point_id=center_point_id,
            radius_point_id=radius_point_id,
            distance=distance,
            side=side,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    @staticmethod
    def _curve_rim_point_ids(entity: SketchEntity) -> tuple[str, ...]:
        """The Points a Circle's or Arc's own constraints hold on its circle: an Arc's start and end, a Circle's radius and cardinal Points."""
        if isinstance(entity, Arc):
            return (entity.start_point_id, entity.end_point_id)
        if isinstance(entity, Circle):
            return (entity.radius_point_id, *(entity.cardinal_point_ids or ()))
        return ()

    def tangent_solver_form(self, constraint: TangentConstraint) -> TangentConstraint:
        """`constraint` as the solver should state it: when its Line ends on a rim Point of its own curve (the curve with its centre whose rim
        its radius Point is on), that Point as the radius Point, so `TangentConstraint.add_to_solver` states the radius there perpendicular
        to the Line. The centre-to-line distance form is a double root at a shared touch Point (a zero Jacobian row, which py-slvs reports
        as redundant). Applied when solving, not only at creation, so a Tangent stored before this or joined to the curve by a point merge
        since is stated the same way. Returns `constraint` itself when nothing changes."""
        line_point_ids = (constraint.line_start_id, constraint.line_end_id)
        if constraint.radius_point_id in line_point_ids:
            return constraint
        for entity in self.entities.values():
            if getattr(entity, "center_point_id", None) != constraint.center_point_id:
                continue
            rim_point_ids = self._curve_rim_point_ids(entity)
            if constraint.radius_point_id not in rim_point_ids:
                continue
            shared = [point_id for point_id in line_point_ids if point_id in rim_point_ids]
            if len(shared) == 1:
                return replace(constraint, radius_point_id=shared[0])
        return constraint

    def add_tangent_constraint(self, circle_or_arc_id: str, line_id: str) -> TangentConstraint:
        center_point_id, radius_point_id = self._center_radius_point_ids(circle_or_arc_id)
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        # A Line that ends on one of the curve's own rim Points (the tangent arc tool's arc starts on the line's end) is tangent there:
        # that Point is the rim Point, and TangentConstraint solves it as the radius to it perpendicular to the Line
        # (`tangent_solver_form`, which the solver also applies to a Tangent stored before this or joined by a merge since).
        rim_point_ids = self._curve_rim_point_ids(self.entities[circle_or_arc_id])
        shared = [point_id for point_id in (line.start_point_id, line.end_point_id) if point_id in rim_point_ids]
        if len(shared) == 2:
            raise ValueError(f"{self.describe(line_id)} ends on {self.describe(circle_or_arc_id)} at both ends: a chord cannot be tangent")
        if shared:
            radius_point_id = shared[0]

        constraint = TangentConstraint(
            id=str(uuid.uuid4()),
            center_point_id=center_point_id,
            radius_point_id=radius_point_id,
            line_id=line_id,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_curve_tangent_constraint(
        self, entity1_id: str, entity2_id: str, shared_point_id: str
    ) -> CurveTangentConstraint:
        """Two Arcs meeting smoothly at [shared_point_id] - only Arcs can
        use this (a Circle has no endpoint Point to share, see
        `CurveTangentConstraint`'s own docstring). [shared_point_id] must be
        the *same* Point id used as one of each Arc's own start/end Points
        (an explicit-reference check, same "explicit references over
        implicit geometric inference" convention `_isPointOnLine`-style
        combos elsewhere in this codebase already use) - a Point that's
        merely coincident-but-distinct from each Arc's own endpoint doesn't
        qualify."""
        entity1 = self.entities.get(entity1_id)
        entity2 = self.entities.get(entity2_id)
        if not isinstance(entity1, Arc):
            raise KeyError(entity1_id)
        if not isinstance(entity2, Arc):
            raise KeyError(entity2_id)
        if shared_point_id not in (entity1.start_point_id, entity1.end_point_id):
            raise ValueError(f"{self.describe(shared_point_id)} is not an endpoint of {self.describe(entity1_id)}")
        if shared_point_id not in (entity2.start_point_id, entity2.end_point_id):
            raise ValueError(f"{self.describe(shared_point_id)} is not an endpoint of {self.describe(entity2_id)}")

        constraint = CurveTangentConstraint(
            id=str(uuid.uuid4()),
            entity1_id=entity1_id,
            entity2_id=entity2_id,
            center1_point_id=entity1.center_point_id,
            center2_point_id=entity2.center_point_id,
            shared_point_id=shared_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_equal_radius_constraint(
        self, entity1_id: str, entity2_id: str, *, radius2_point_id: str | None = None
    ) -> EqualRadiusConstraint:
        """Ties entity2's radius to entity1's. `radius2_point_id` optionally
        selects which of entity2's rim Points to tie (see
        _center_radius_point_ids) - call this twice with each of an Arc's
        two rim Points to keep it fully circular when both its own radius
        DistanceConstraints have been replaced by ties to another entity
        (e.g. a Slot's second end-cap Arc)."""
        if entity1_id == entity2_id:
            raise ValueError("A constraint cannot reference the same Circle/Arc twice")
        center1_point_id, radius1_point_id = self._center_radius_point_ids(entity1_id)
        center2_point_id, resolved_radius2_point_id = self._center_radius_point_ids(
            entity2_id, radius_point_id=radius2_point_id
        )

        constraint = EqualRadiusConstraint(
            id=str(uuid.uuid4()),
            center1_point_id=center1_point_id,
            radius1_point_id=radius1_point_id,
            center2_point_id=center2_point_id,
            radius2_point_id=resolved_radius2_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_equal_radius_constraint_from_points(
        self,
        center1_point_id: str,
        radius1_point_id: str,
        center2_point_id: str,
        radius2_point_id: str,
    ) -> EqualRadiusConstraint:
        """The raw-Point counterpart to `add_equal_radius_constraint`, for
        callers with no Circle/Arc entity to resolve a center/rim pair from -
        e.g. a Polygon (Point/Line/Constraint-only, per the client's own
        Sketch.add_polygon-equivalent) tying each of its vertices to a
        common center at the same radius, one EqualRadiusConstraint per
        extra vertex, the same "single real DistanceConstraint + N-1
        EqualRadiusConstraint ties" shape Arc/Ellipse/Slot already use for
        their own single-editable-radius design."""
        for point_id in (center1_point_id, radius1_point_id, center2_point_id, radius2_point_id):
            if point_id not in self.points:
                raise KeyError(point_id)
        if center1_point_id == radius1_point_id or center2_point_id == radius2_point_id:
            raise ValueError("A radius tie cannot use the same Point for its center and radius")

        constraint = EqualRadiusConstraint(
            id=str(uuid.uuid4()),
            center1_point_id=center1_point_id,
            radius1_point_id=radius1_point_id,
            center2_point_id=center2_point_id,
            radius2_point_id=radius2_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_concentric_constraint(self, entity1_id: str, entity2_id: str) -> ConcentricConstraint:
        """Ties entity2's centre to entity1's - the curved-entity
        counterpart of add_coincident_constraint. Reuses
        _center_radius_point_ids to resolve each entity's centre Point,
        same as add_equal_radius_constraint above; the radius-defining rim
        Point each entity also resolves to is irrelevant here and
        discarded."""
        if entity1_id == entity2_id:
            raise ValueError("A constraint cannot reference the same Circle/Arc twice")
        center1_point_id, _ = self._center_radius_point_ids(entity1_id)
        center2_point_id, _ = self._center_radius_point_ids(entity2_id)

        constraint = ConcentricConstraint(
            id=str(uuid.uuid4()),
            entity1_id=entity1_id,
            entity2_id=entity2_id,
            center1_point_id=center1_point_id,
            center2_point_id=center2_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_point_line_distance_constraint(
        self, point_id: str, line_id: str, distance: float
    ) -> PointLineDistanceConstraint:
        if point_id not in self.points:
            raise KeyError(point_id)
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)

        # See `_signed_point_line_distance`'s own doc comment for why this
        # can't just store the caller's plain positive magnitude - safe at
        # distance 0 too (the midpoint-fix use above), since 0 has no sign.
        current = _signed_point_line_distance(
            self.points[point_id], self.points[line.start_point_id], self.points[line.end_point_id]
        )
        signed_distance = -abs(distance) if current < 0 else abs(distance)

        constraint = PointLineDistanceConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            line_id=line_id,
            distance=signed_distance,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_point_on_line_constraint(self, point_id: str, line_id: str) -> PointOnLineConstraint:
        """The "Line" half of the sketcher's "point coincident to line/
        curve" context-menu feature (add_point_on_circle_constraint below is
        the curved-entity half) - pins point_id onto line_id's own infinite
        extension via SolverBuilder.point_on_line, the same primitive
        add_collinear_constraint already uses twice per call."""
        if point_id not in self.points:
            raise KeyError(point_id)
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)
        if point_id in (line.start_point_id, line.end_point_id):
            raise ValueError("Point is already an endpoint of this line")

        constraint = PointOnLineConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            line_id=line_id,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_point_on_circle_constraint(
        self, point_id: str, circle_or_arc_id: str
    ) -> PointOnCircleConstraint:
        """The curved-entity half of "point coincident to line/curve" -
        pins point_id onto circle_or_arc_id's own circular locus (see
        PointOnCircleConstraint's own doc comment for why this reuses
        equal_length rather than a native point-on-circle primitive).
        Ellipse is covered separately (see add_point_on_ellipse_constraint)
        - it needs a materially different construction (the Trammel of
        Archimedes), not just this same trick applied to a second curve
        type. Spline remains out of scope - no equivalent construction
        found (see add_point_on_ellipse_constraint's own doc comment for
        why the ellipse case works and spline doesn't)."""
        center_point_id, radius_point_id = self._center_radius_point_ids(circle_or_arc_id)
        if point_id not in self.points:
            raise KeyError(point_id)
        if point_id == center_point_id:
            raise ValueError("Point cannot be coincident with its own circle's/arc's centre")

        constraint = PointOnCircleConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            circle_or_arc_id=circle_or_arc_id,
            center_point_id=center_point_id,
            radius_point_id=radius_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_point_on_ellipse_constraint(
        self, point_id: str, ellipse_id: str
    ) -> PointOnEllipseConstraint:
        """The ellipse half of "point coincident to line/curve" - pins
        point_id onto ellipse_id's own curve via the Trammel of Archimedes
        (see PointOnEllipseConstraint's own doc comment for the full
        construction and its empirical verification). Spline remains out
        of scope: De Casteljau's algorithm (the standard way to evaluate a
        point on a cubic Bezier) needs the same interpolation *ratio*
        shared consistently across multiple independent line segments, and
        no construction from this module's own primitives was found that
        ties two ratios together without already knowing one of them - the
        parallel-line shortcut that works for some similar-triangle
        problems doesn't hold here (checked directly), and unlike the
        ellipse case there's no simpler special-case linkage to fall back
        on, since a general cubic has no comparable single-parameter
        mechanical analogue the way a conic section does."""
        ellipse = self.entities.get(ellipse_id)
        if not isinstance(ellipse, Ellipse):
            raise KeyError(ellipse_id)
        if point_id not in self.points:
            raise KeyError(point_id)
        if point_id == ellipse.center_point_id:
            raise ValueError("Point cannot be coincident with its own ellipse's centre")

        constraint = PointOnEllipseConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            ellipse_id=ellipse_id,
            center_point_id=ellipse.center_point_id,
            major_point_id=ellipse.major_point_id,
            minor_point_id=ellipse.minor_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint

    def add_fixed_constraint(self, entity_id: str) -> FixedConstraint:
        """The sketcher's "Fix" constraint - deployable to any entity
        (entity_id may be a Point directly, or a Line/Circle/Arc/Ellipse/
        Polygon/Slot/Rectangle/Spline/Text, resolved to every Point that
        defines it via `_entity_defining_point_ids`, the same helper the
        deletion-cascade path already uses to answer "which Points does
        this entity reference"). One FixedConstraint per call, covering
        every Point the entity resolves to, so Fix/Unfix on a multi-Point
        entity (e.g. a Line's two endpoints, or a Circle's centre + radius
        + cardinal Points) is a single undoable/deletable action, not one
        per Point.

        Raises KeyError if entity_id resolves to neither a Point nor a
        known SketchEntity, and ValueError if every one of the entity's own
        Points is already covered by an existing FixedConstraint (nothing
        new to fix - see Sketch.is_point_locked)."""
        if entity_id in self.points:
            point_ids: tuple[str, ...] = (entity_id,)
        else:
            entity = self.entities.get(entity_id)
            if entity is None:
                raise KeyError(entity_id)
            point_ids = self._entity_defining_point_ids(entity)
            if not point_ids:
                raise ValueError(f"{self.describe(entity_id)} has no Points of its own to fix")

        # One entry per Point: a Circle's radius Point is also its East cardinal Point, and pinning the same Point twice is a redundancy py-slvs reports as result_code 5.
        new_point_ids = [pid for pid in dict.fromkeys(point_ids) if not self.is_point_locked(pid)]
        if not new_point_ids:
            raise ValueError("Every point of this entity is already fixed or externally referenced")

        constraint = FixedConstraint(id=str(uuid.uuid4()), fixed_point_ids=new_point_ids)
        self.constraints[constraint.id] = constraint
        return constraint

    def add_at_midpoint_constraint(self, point_id: str, line_id: str) -> AtMidpointConstraint:
        if point_id not in self.points:
            raise KeyError(point_id)
        line = self.entities.get(line_id)
        if not isinstance(line, Line):
            raise KeyError(line_id)

        constraint = AtMidpointConstraint(
            id=str(uuid.uuid4()),
            point_id=point_id,
            line_id=line_id,
            line_start_id=line.start_point_id,
            line_end_id=line.end_point_id,
        )
        self.constraints[constraint.id] = constraint
        return constraint
