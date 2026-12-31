"""Native project file format: a pure, lossless serialization of the whole
Document (every Part's ordered Feature list) plus every Sketch referenced by
any SketchFeature in it - no cached mesh/geometry, matching the locked-in
"pure parametric tree" scope for Save/Load. Re-opening a native file means
re-running `app.document.extrude.compute_part_bodies` from this exact
Feature/Sketch data, the same as any other recompute.

This is deliberately a standalone dict<->dataclass mapping, not a reuse of
`app.document.schemas`'s pydantic response models - the native file's own
on-disk shape is its own contract, free to diverge from the HTTP API's
response shape (which already carries API-only fields like `locked`/
`produces`/resolved plane geometry that have no place in a save file).

Client-owned files (locked-in scope): the backend has no persistent project
storage of its own - `export_native`/`import_native` only convert between
this process's in-memory Document/Sketch store and one JSON-serializable
dict; the client is the one that writes/reads the actual file to/from disk.
"""

import base64
import dataclasses
import math
import types
import uuid

from app.document.appearance import SCOPES as APPEARANCE_SCOPES, Appearance, appearance_errors
from app.document.models import (
    ORIGIN_ITEM_IDS,
    AppearanceOverride,
    Scene,
    SceneOverride,
    SceneViewpoint,
    TreeFolder,
    FaceAppearance,
    BevelGearFeature,
    BevelGearType,
    BevelPairFeature,
    BevelPairMemberSpec,
    BooleanFeature,
    BooleanOperation,
    ChamferEdgeOptions,
    ChamferFeature,
    ComponentPattern,
    ComponentPatternAxis,
    ComponentPatternType,
    CreatePlaneFeature,
    CurveFeature,
    HelixPitchPoint,
    HelixSegment,
    CurveType,
    DeleteBodyFeature,
    DeleteFaceFeature,
    Document,
    ExtrudeEnd,
    ExtrudeFeature,
    ExtrudeSide,
    ExtrudeType,
    FabricationFeature,
    Feature,
    FillSurfaceFeature,
    FilletFeature,
    AxisRef,
    FixedAxis,
    FixedPoint,
    GearChainFeature,
    GearChainMemberSpec,
    GearChainMemberType,
    GearChainStage,
    GearFeature,
    GearGroup,
    GearType,
    ImportFeature,
    ImportSourceFormat,
    KnitSurfaceFeature,
    LoftFeature,
    LoftMode,
    LoftSection,
    LoftSurfaceFeature,
    MaterialAssignment,
    LIMIT_TYPES,
    Mate,
    MateEntityRef,
    MidplaneRef,
    MateType,
    MergeFeature,
    MergeMode,
    MirrorFeature,
    MoveBodyFeature,
    MoveFaceFeature,
    Occurrence,
    OffsetSourceRef,
    OffsetSurfaceFeature,
    Part,
    PatternFeature,
    PatternOrientationMode,
    PatternType,
    PlanarSurfaceFeature,
    PlanetaryGearFeature,
    PlaneRef,
    PlaneType,
    PointRef,
    RackFeature,
    SpringEnd,
    Sketch3DEntityRef,
    Sketch3DEntityType,
    Sketch3DFeature,
    Sketch3DPartRef,
    SpringFeature,
    WrapFeature,
    WrapOutput,
    RackType,
    RevolveFeature,
    RevolveMode,
    RevolveSurfaceFeature,
    RigidTransform,
    RuledSurfaceFeature,
    ScaleBodyFeature,
    ShellFeature,
    SketchFeature,
    SketchOrigin,
    SketchOrEdgeRef,
    SolidFromSurfacesFeature,
    SpiralBevelHand,
    SplitFeature,
    SplitToolRef,
    SubShapeRef,
    SubShapeType,
    SurfaceFeature,
    SweepFeature,
    SweepMode,
    SweptSurfaceFeature,
    ThickenFeature,
    ThicknessDirection,
)
from app.fabrication.state import InvalidState, state_from_dict, state_to_dict
from app.sketch3d.models import Bend3D, Line3D, PlaneAt, Point3D, Relation3D, Size3D, Sketch3D, Sketch3DError
from app.sketch3d.validate import check_state
from app.sketch.constraints import (
    AngleConstraint,
    ArcLengthConstraint,
    HorizontalAngleConstraint,
    PointAngleConstraint,
    PointCircleDistanceConstraint,
    CircleCircleDistanceConstraint,
    LineCircleDistanceConstraint,
    AtMidpointConstraint,
    CoincidentConstraint,
    CollinearConstraint,
    ConcentricConstraint,
    Constraint,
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
from app.sketch.models import (
    Arc,
    Circle,
    Ellipse,
    EllipseArc,
    ExternalCurveReference,
    ExternalVertexReference,
    Line,
    Plane,
    ReferenceDimension,
    Point,
    Polygon,
    Rectangle,
    Sketch,
    SketchEntity,
    SketchEntityRef,
    SketchEntityType,
    SketchFixedAxis,
    SketchMirrorInstance,
    SketchOffsetGroup,
    SketchPatternDirection,
    SketchPatternInstance,
    Slot,
    Spline,
    TextEntity,
)
from app.sketch.reference_signature import (
    EdgeSignature,
    FaceSignature,
    LineageOrigin,
    ShapeSignature,
    VertexSignature,
)

# Bumped whenever the on-disk shape changes in a way that breaks reading an
# older file - `import_native` rejects anything else outright rather than
# guessing at a best-effort partial read.
#
# Assembly support (`docs/assembly-scope.md`) did NOT bump this: `Part`
# gained two new optional fields, `occurrences`/`mates`
# (`_part_to_dict`/`_part_from_dict`), the same purely-additive shape every
# other field addition to a persisted dataclass in this file already uses
# (`.get(key, default)` on read, so a pre-assembly file with neither key
# just imports with empty lists) - the top-level `"parts"` list shape is
# unchanged, so a version bump would have been a formality with nothing
# for it to actually gate.
#
# Version 2 (the origin, `docs/origin-scope.md` sections 4.4 and 12): one `AxisRef` (`fixed_axis` / `edge_ref` / `face_ref` /
# `sketch_line_ref`, every key written, null when unset) for every axis field (a Pattern's `direction_1` / `direction_2` / `axis`,
# a Surface's and a Move Face's `direction_ref`, a Move Body's `rotation_axis`, a mate reference's `axis_ref`); a Revolve's and a
# Revolve surface's axis is `axis` (an `AxisRef`, required) instead of `axis_ref` (a Sketch Line); `PointRef.fixed_point`; a Part's
# `hidden_origin_items` instead of `hidden_reference_planes` / `reference_planes_hidden`. No migration (owner decision, 3 Dec 2026):
# version 1 files are refused, and the repos' files were regenerated (by `tools/origin_regen/`, removed in O5a's cleanup: see git history).
SCHEMA_VERSION = 2

_CONSTRAINT_CLASSES: dict[str, type[Constraint]] = {
    "distance": DistanceConstraint,
    "vertical": VerticalConstraint,
    "horizontal": HorizontalConstraint,
    "angle": AngleConstraint,
    "coincident": CoincidentConstraint,
    "concentric": ConcentricConstraint,
    "parallel": ParallelConstraint,
    "perpendicular": PerpendicularConstraint,
    "equal_length": EqualLengthConstraint,
    "collinear": CollinearConstraint,
    "line_distance": LineDistanceConstraint,
    "point_line_distance": PointLineDistanceConstraint,
    "at_midpoint": AtMidpointConstraint,
    "spline_tangent": SplineTangentConstraint,
    "tangent": TangentConstraint,
    "curve_tangent": CurveTangentConstraint,
    "equal_radius": EqualRadiusConstraint,
    "point_on_line": PointOnLineConstraint,
    "point_on_circle": PointOnCircleConstraint,
    "point_on_ellipse": PointOnEllipseConstraint,
    "fixed": FixedConstraint,
    # Bug report 2026-11-18 part D. New types only add entries: a file without them is written and read exactly as before.
    "arc_length": ArcLengthConstraint,
    "horizontal_angle": HorizontalAngleConstraint,
    "point_angle": PointAngleConstraint,
    "point_circle_distance": PointCircleDistanceConstraint,
    "circle_distance": CircleCircleDistanceConstraint,
    "line_circle_distance": LineCircleDistanceConstraint,
}


class NativeFormatError(ValueError):
    """Raised for anything wrong with a native file's own shape/content -
    an unsupported schema_version, an unknown Feature/entity/constraint
    type, or a missing required field. Always a client-supplied-file
    problem, never an internal bug - `app.document.router` maps this to a
    422, mirroring every other structured-validation-error convention in
    this codebase."""


def _require(data: dict, key: str) -> object:
    if key not in data:
        raise NativeFormatError(f"Missing required field: {key!r}")
    return data[key]


# --- Sketch-domain leaves ------------------------------------------------


def _point_to_dict(point: Point) -> dict:
    return {"id": point.id, "x": point.x, "y": point.y}


def _point_from_dict(data: dict) -> Point:
    return Point(id=_require(data, "id"), x=_require(data, "x"), y=_require(data, "y"))


def _entity_to_dict(entity: SketchEntity) -> dict:
    if isinstance(entity, Line):
        return {
            "type": "line",
            "id": entity.id,
            "construction": entity.construction,
            "start_point_id": entity.start_point_id,
            "end_point_id": entity.end_point_id,
        }
    if isinstance(entity, Circle):
        return {
            "type": "circle",
            "id": entity.id,
            "construction": entity.construction,
            "center_point_id": entity.center_point_id,
            "radius_point_id": entity.radius_point_id,
            "radius_constraint_id": entity.radius_constraint_id,
            "cardinal_point_ids": entity.cardinal_point_ids,
            "cardinal_constraint_ids": entity.cardinal_constraint_ids,
        }
    if isinstance(entity, Arc):
        return {
            "type": "arc",
            "id": entity.id,
            "construction": entity.construction,
            "center_point_id": entity.center_point_id,
            "start_point_id": entity.start_point_id,
            "end_point_id": entity.end_point_id,
            "radius_constraint_id": entity.radius_constraint_id,
            "end_radius_constraint_id": entity.end_radius_constraint_id,
        }
    if isinstance(entity, Ellipse):
        return {
            "type": "ellipse",
            "id": entity.id,
            "construction": entity.construction,
            "center_point_id": entity.center_point_id,
            "major_point_id": entity.major_point_id,
            "major_point_neg_id": entity.major_point_neg_id,
            "major_constraint_id": entity.major_constraint_id,
            "major_midpoint_constraint_id": entity.major_midpoint_constraint_id,
            "minor_point_id": entity.minor_point_id,
            "minor_point_neg_id": entity.minor_point_neg_id,
            "minor_constraint_id": entity.minor_constraint_id,
            "minor_midpoint_constraint_id": entity.minor_midpoint_constraint_id,
            "major_axis_line_id": entity.major_axis_line_id,
            "minor_axis_line_id": entity.minor_axis_line_id,
            "perpendicular_constraint_id": entity.perpendicular_constraint_id,
        }
    if isinstance(entity, EllipseArc):
        return {
            "type": "ellipse_arc",
            "id": entity.id,
            "construction": entity.construction,
            "center_point_id": entity.center_point_id,
            "major_point_id": entity.major_point_id,
            "minor_point_id": entity.minor_point_id,
            "start_point_id": entity.start_point_id,
            "end_point_id": entity.end_point_id,
            "major_constraint_id": entity.major_constraint_id,
            "minor_constraint_id": entity.minor_constraint_id,
            "major_axis_line_id": entity.major_axis_line_id,
            "minor_axis_line_id": entity.minor_axis_line_id,
            "perpendicular_constraint_id": entity.perpendicular_constraint_id,
            "start_on_ellipse_constraint_id": entity.start_on_ellipse_constraint_id,
            "end_on_ellipse_constraint_id": entity.end_on_ellipse_constraint_id,
        }
    if isinstance(entity, Polygon):
        return {
            "type": "polygon",
            "id": entity.id,
            "construction": entity.construction,
            "center_point_id": entity.center_point_id,
            "vertex_point_ids": entity.vertex_point_ids,
            "line_ids": entity.line_ids,
            "radial_line_ids": entity.radial_line_ids,
            "radius_constraint_id": entity.radius_constraint_id,
            "equal_radius_constraint_ids": entity.equal_radius_constraint_ids,
            "angle_constraint_ids": entity.angle_constraint_ids,
            "sides": entity.sides,
            "circumscribed_circle_id": entity.circumscribed_circle_id,
            "inscribed_circle_id": entity.inscribed_circle_id,
            "inscribed_tangent_constraint_id": entity.inscribed_tangent_constraint_id,
        }
    if isinstance(entity, Slot):
        return {
            "type": "slot",
            "id": entity.id,
            "construction": entity.construction,
            "center1_point_id": entity.center1_point_id,
            "center2_point_id": entity.center2_point_id,
            "centerline_id": entity.centerline_id,
            "arc1_id": entity.arc1_id,
            "arc2_id": entity.arc2_id,
            "line1_id": entity.line1_id,
            "line2_id": entity.line2_id,
            "a_point_id": entity.a_point_id,
            "b_point_id": entity.b_point_id,
            "c_point_id": entity.c_point_id,
            "d_point_id": entity.d_point_id,
            "radius_constraint_id": entity.radius_constraint_id,
            "equal_radius_constraint_ids": entity.equal_radius_constraint_ids,
            "parallel_constraint_ids": entity.parallel_constraint_ids,
            "chord1_id": entity.chord1_id,
            "chord2_id": entity.chord2_id,
            "chord_constraint_ids": entity.chord_constraint_ids,
            "equal_length_constraint_ids": entity.equal_length_constraint_ids,
        }
    if isinstance(entity, Rectangle):
        return {
            "type": "rectangle",
            "id": entity.id,
            "construction": entity.construction,
            "corner_point_ids": entity.corner_point_ids,
            "line_ids": entity.line_ids,
            "axis_aligned": entity.axis_aligned,
            "axis_constraint_ids": entity.axis_constraint_ids,
            "center_point_id": entity.center_point_id,
            "diagonal_line_id": entity.diagonal_line_id,
            "diagonal2_line_id": entity.diagonal2_line_id,
            "midpoint_constraint_id": entity.midpoint_constraint_id,
        }
    if isinstance(entity, Spline):
        return {
            "type": "spline",
            "id": entity.id,
            "construction": entity.construction,
            "through_point_ids": entity.through_point_ids,
            "control_point_ids": entity.control_point_ids,
            "tangent_constraint_ids": entity.tangent_constraint_ids,
        }
    if isinstance(entity, TextEntity):
        return {
            "type": "text",
            "id": entity.id,
            "construction": entity.construction,
            "content": entity.content,
            "font": entity.font,
            "size": entity.size,
            "anchor_point_id": entity.anchor_point_id,
            "rotation_degrees": entity.rotation_degrees,
            "bold": entity.bold,
            "italic": entity.italic,
            "align": entity.align,
            "vertical_align": entity.vertical_align,
            "letter_spacing": entity.letter_spacing,
            "line_spacing": entity.line_spacing,
            "mirrored": entity.mirrored,
            "path_entity_ids": list(entity.path_entity_ids),
            "path_reversed": entity.path_reversed,
            "path_spread": entity.path_spread,
        }
    raise NativeFormatError(f"No native export mapping for sketch entity type: {entity.type!r}")


def _entity_from_dict(data: dict) -> SketchEntity:
    entity_type = _require(data, "type")
    if entity_type == "line":
        return Line(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            start_point_id=_require(data, "start_point_id"),
            end_point_id=_require(data, "end_point_id"),
        )
    if entity_type == "circle":
        return Circle(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center_point_id=_require(data, "center_point_id"),
            radius_point_id=_require(data, "radius_point_id"),
            radius_constraint_id=_require(data, "radius_constraint_id"),
            cardinal_point_ids=_require(data, "cardinal_point_ids"),
            cardinal_constraint_ids=_require(data, "cardinal_constraint_ids"),
        )
    if entity_type == "arc":
        return Arc(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center_point_id=_require(data, "center_point_id"),
            start_point_id=_require(data, "start_point_id"),
            end_point_id=_require(data, "end_point_id"),
            radius_constraint_id=_require(data, "radius_constraint_id"),
            end_radius_constraint_id=_require(data, "end_radius_constraint_id"),
        )
    if entity_type == "ellipse":
        return Ellipse(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center_point_id=_require(data, "center_point_id"),
            major_point_id=_require(data, "major_point_id"),
            major_point_neg_id=_require(data, "major_point_neg_id"),
            major_constraint_id=_require(data, "major_constraint_id"),
            major_midpoint_constraint_id=_require(data, "major_midpoint_constraint_id"),
            minor_point_id=_require(data, "minor_point_id"),
            minor_point_neg_id=_require(data, "minor_point_neg_id"),
            minor_constraint_id=_require(data, "minor_constraint_id"),
            minor_midpoint_constraint_id=_require(data, "minor_midpoint_constraint_id"),
            major_axis_line_id=_require(data, "major_axis_line_id"),
            minor_axis_line_id=_require(data, "minor_axis_line_id"),
            perpendicular_constraint_id=_require(data, "perpendicular_constraint_id"),
        )
    if entity_type == "ellipse_arc":
        return EllipseArc(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center_point_id=_require(data, "center_point_id"),
            major_point_id=_require(data, "major_point_id"),
            minor_point_id=_require(data, "minor_point_id"),
            start_point_id=_require(data, "start_point_id"),
            end_point_id=_require(data, "end_point_id"),
            major_constraint_id=_require(data, "major_constraint_id"),
            minor_constraint_id=_require(data, "minor_constraint_id"),
            major_axis_line_id=_require(data, "major_axis_line_id"),
            minor_axis_line_id=_require(data, "minor_axis_line_id"),
            perpendicular_constraint_id=_require(data, "perpendicular_constraint_id"),
            start_on_ellipse_constraint_id=_require(data, "start_on_ellipse_constraint_id"),
            end_on_ellipse_constraint_id=_require(data, "end_on_ellipse_constraint_id"),
        )
    if entity_type == "polygon":
        return Polygon(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center_point_id=_require(data, "center_point_id"),
            vertex_point_ids=list(_require(data, "vertex_point_ids")),
            line_ids=list(_require(data, "line_ids")),
            # `radial_line_ids` fallback: a native-format file saved before
            # this Polygon redesign (see that class's own docstring) has no
            # such key at all - those construction Lines never existed for
            # it, so an empty list is the correct, honest read (not a
            # missing-data error).
            radial_line_ids=list(data.get("radial_line_ids", [])),
            radius_constraint_id=_require(data, "radius_constraint_id"),
            equal_radius_constraint_ids=list(_require(data, "equal_radius_constraint_ids")),
            angle_constraint_ids=list(_require(data, "angle_constraint_ids")),
            sides=_require(data, "sides"),
            circumscribed_circle_id=data.get("circumscribed_circle_id"),
            inscribed_circle_id=data.get("inscribed_circle_id"),
            inscribed_tangent_constraint_id=data.get("inscribed_tangent_constraint_id"),
        )
    if entity_type == "slot":
        return Slot(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            center1_point_id=_require(data, "center1_point_id"),
            center2_point_id=_require(data, "center2_point_id"),
            centerline_id=_require(data, "centerline_id"),
            arc1_id=_require(data, "arc1_id"),
            arc2_id=_require(data, "arc2_id"),
            line1_id=_require(data, "line1_id"),
            line2_id=_require(data, "line2_id"),
            a_point_id=_require(data, "a_point_id"),
            b_point_id=_require(data, "b_point_id"),
            c_point_id=_require(data, "c_point_id"),
            d_point_id=_require(data, "d_point_id"),
            radius_constraint_id=_require(data, "radius_constraint_id"),
            equal_radius_constraint_ids=list(_require(data, "equal_radius_constraint_ids")),
            parallel_constraint_ids=list(_require(data, "parallel_constraint_ids")),
            chord1_id=_require(data, "chord1_id"),
            chord2_id=_require(data, "chord2_id"),
            chord_constraint_ids=list(_require(data, "chord_constraint_ids")),
            equal_length_constraint_ids=list(_require(data, "equal_length_constraint_ids")),
        )
    if entity_type == "rectangle":
        return Rectangle(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            corner_point_ids=list(_require(data, "corner_point_ids")),
            line_ids=list(_require(data, "line_ids")),
            axis_aligned=_require(data, "axis_aligned"),
            axis_constraint_ids=list(_require(data, "axis_constraint_ids")),
            center_point_id=data.get("center_point_id"),
            diagonal_line_id=data.get("diagonal_line_id"),
            diagonal2_line_id=data.get("diagonal2_line_id"),
            midpoint_constraint_id=data.get("midpoint_constraint_id"),
        )
    if entity_type == "spline":
        return Spline(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            through_point_ids=list(_require(data, "through_point_ids")),
            control_point_ids=list(_require(data, "control_point_ids")),
            tangent_constraint_ids=list(_require(data, "tangent_constraint_ids")),
        )
    if entity_type == "text":
        return TextEntity(
            id=_require(data, "id"),
            construction=data.get("construction", False),
            content=_require(data, "content"),
            font=_require(data, "font"),
            size=_require(data, "size"),
            anchor_point_id=_require(data, "anchor_point_id"),
            rotation_degrees=data.get("rotation_degrees", 0.0),
            bold=data.get("bold", False),
            italic=data.get("italic", False),
            align=data.get("align", "left"),
            vertical_align=data.get("vertical_align", "baseline"),
            letter_spacing=data.get("letter_spacing", 0.0),
            line_spacing=data.get("line_spacing", 1.0),
            mirrored=data.get("mirrored", False),
            path_entity_ids=list(data.get("path_entity_ids", [])),
            path_reversed=data.get("path_reversed", False),
            path_spread=data.get("path_spread", False),
        )
    raise NativeFormatError(f"Unknown native sketch entity type: {entity_type!r}")


def _constraint_to_dict(constraint: Constraint) -> dict:
    # Every Constraint subclass is a plain dataclass of str/float fields
    # only (no nesting) - dataclasses.asdict round-trips all of them without
    # per-type field lists, unlike Feature/SketchEntity which do nest.
    data = dataclasses.asdict(constraint)
    data["type"] = constraint.type
    return data


def _constraint_from_dict(data: dict) -> Constraint:
    constraint_type = _require(data, "type")
    cls = _CONSTRAINT_CLASSES.get(constraint_type)
    if cls is None:
        raise NativeFormatError(f"Unknown native constraint type: {constraint_type!r}")
    kwargs = {key: value for key, value in data.items() if key != "type"}
    try:
        return cls(**kwargs)
    except TypeError as exc:
        raise NativeFormatError(f"Malformed {constraint_type!r} constraint: {exc}") from exc


def _pattern_direction_to_dict(direction: SketchPatternDirection) -> dict:
    return {
        "line_id": direction.line_id,
        "fixed_axis": direction.fixed_axis.value if direction.fixed_axis is not None else None,
    }


def _pattern_direction_from_dict(data: dict) -> SketchPatternDirection:
    fixed_axis = data.get("fixed_axis")
    return SketchPatternDirection(
        line_id=data.get("line_id"),
        fixed_axis=SketchFixedAxis(fixed_axis) if fixed_axis is not None else None,
    )


def _pattern_instance_to_dict(instance: SketchPatternInstance) -> dict:
    return {
        "id": instance.id,
        "source_entity_ids": instance.source_entity_ids,
        "direction_1": _pattern_direction_to_dict(instance.direction_1),
        "count_1": instance.count_1,
        "spacing_1": instance.spacing_1,
        "reverse_1": instance.reverse_1,
        # On-device feedback ("allow pattern in two directions"): additive,
        # None-safe fields, same "second direction is inert unless count_2
        # > 1" convention `app.document.native_format`'s own `PatternFeature`
        # round-trip already established.
        "direction_2": _pattern_direction_to_dict(instance.direction_2) if instance.direction_2 is not None else None,
        "count_2": instance.count_2,
        "spacing_2": instance.spacing_2,
        "reverse_2": instance.reverse_2,
    }


def _pattern_instance_from_dict(data: dict) -> SketchPatternInstance:
    # `direction_1`/`count_1`/`spacing_1`/`reverse_1` fall back to this
    # phase's own original, pre-two-direction key names ("direction"/
    # "count"/"spacing"/"reverse") for a save made in the brief window
    # between Phase 7's own initial ship and this on-device revision -
    # every other field here is purely additive and needs no such fallback.
    direction_1_data = data.get("direction_1", data.get("direction"))
    if direction_1_data is None:
        raise NativeFormatError("Missing required field: 'direction_1'")
    count_1 = data.get("count_1", data.get("count"))
    if count_1 is None:
        raise NativeFormatError("Missing required field: 'count_1'")
    spacing_1 = data.get("spacing_1", data.get("spacing"))
    if spacing_1 is None:
        raise NativeFormatError("Missing required field: 'spacing_1'")
    direction_2 = data.get("direction_2")
    return SketchPatternInstance(
        id=_require(data, "id"),
        source_entity_ids=list(_require(data, "source_entity_ids")),
        direction_1=_pattern_direction_from_dict(direction_1_data),
        count_1=count_1,
        spacing_1=spacing_1,
        reverse_1=data.get("reverse_1", data.get("reverse", False)),
        direction_2=_pattern_direction_from_dict(direction_2) if direction_2 is not None else None,
        count_2=data.get("count_2", 1),
        spacing_2=data.get("spacing_2", 0.0),
        reverse_2=data.get("reverse_2", False),
    )


def _mirror_instance_to_dict(instance: SketchMirrorInstance) -> dict:
    return {
        "id": instance.id,
        "source_entity_ids": instance.source_entity_ids,
        "mirror_line_id": instance.mirror_line_id,
    }


def _mirror_instance_from_dict(data: dict) -> SketchMirrorInstance:
    return SketchMirrorInstance(
        id=_require(data, "id"),
        source_entity_ids=list(_require(data, "source_entity_ids")),
        mirror_line_id=_require(data, "mirror_line_id"),
    )


def _vec_list(vectors) -> list[list[float]]:
    return [list(v) for v in vectors]


def _signature_to_dict(signature: VertexSignature) -> dict:
    return {
        "position": list(signature.position),
        "valence": signature.valence,
        "face_normals": _vec_list(signature.face_normals),
        "face_kinds": list(signature.face_kinds),
        "edge_directions": _vec_list(signature.edge_directions),
        "body_diagonal": signature.body_diagonal,
    }


def _signature_from_dict(data: dict) -> VertexSignature:
    return VertexSignature(
        position=tuple(data["position"]),
        valence=_whole_int(data["valence"], "valence"),
        face_normals=tuple(tuple(v) for v in data.get("face_normals", [])),
        face_kinds=tuple(data.get("face_kinds", [])),
        edge_directions=tuple(tuple(v) for v in data.get("edge_directions", [])),
        body_diagonal=float(data.get("body_diagonal", 0.0)),
    )


def _shape_signature_to_dict(signature: ShapeSignature) -> dict:
    """A tagged dict for any of the three signature kinds (a sketch's external vertex reference uses `_signature_to_dict` directly, untagged, for
    backward compatibility with the files already written)."""
    if isinstance(signature, VertexSignature):
        return {"kind": "vertex", **_signature_to_dict(signature)}
    if isinstance(signature, EdgeSignature):
        return {
            "kind": "edge",
            "position": list(signature.position),
            "curve_kind": signature.curve_kind,
            "direction": list(signature.direction),
            "length": signature.length,
            "radius": signature.radius,
            "centre": list(signature.centre),
            "face_normals": _vec_list(signature.face_normals),
            "face_kinds": list(signature.face_kinds),
            "body_diagonal": signature.body_diagonal,
        }
    return {
        "kind": "face",
        "position": list(signature.position),
        "surface_kind": signature.surface_kind,
        "direction": list(signature.direction),
        "area": signature.area,
        "body_diagonal": signature.body_diagonal,
        # N1a: the size of a cylinder / sphere / torus / cone face, written only when measured (no schema bump: an older backend ignores the keys, and a file
        # without them reads with no size, which decides exactly as before).
        **({"radius": signature.radius} if signature.radius is not None else {}),
        **({"major_radius": signature.major_radius} if signature.major_radius is not None else {}),
        **({"half_angle": signature.half_angle} if signature.half_angle is not None else {}),
    }


def _shape_signature_from_dict(data: dict) -> ShapeSignature:
    kind = data.get("kind", "vertex")
    if kind == "edge":
        return EdgeSignature(
            position=tuple(data["position"]),
            curve_kind=data["curve_kind"],
            direction=tuple(data.get("direction", (0.0, 0.0, 0.0))),
            length=float(data.get("length", 0.0)),
            radius=float(data.get("radius", 0.0)),
            centre=tuple(data.get("centre", (0.0, 0.0, 0.0))),
            face_normals=tuple(tuple(v) for v in data.get("face_normals", [])),
            face_kinds=tuple(data.get("face_kinds", [])),
            body_diagonal=float(data.get("body_diagonal", 0.0)),
        )
    if kind == "face":
        return FaceSignature(
            position=tuple(data["position"]),
            surface_kind=data["surface_kind"],
            direction=tuple(data.get("direction", (0.0, 0.0, 0.0))),
            area=float(data.get("area", 0.0)),
            body_diagonal=float(data.get("body_diagonal", 0.0)),
            radius=float(data["radius"]) if data.get("radius") is not None else None,
            major_radius=float(data["major_radius"]) if data.get("major_radius") is not None else None,
            half_angle=float(data["half_angle"]) if data.get("half_angle") is not None else None,
        )
    return _signature_from_dict(data)


def _external_reference_to_dict(point_id: str, ref: ExternalVertexReference) -> dict:
    data: dict = {"point_id": point_id, "body_id": ref.body_id, "vertex_index": ref.vertex_index}
    if ref.kind != "vertex":
        data["kind"] = ref.kind  # absent == "vertex": every file written before circle-centre references reads as it always did
    if ref.signature is not None:
        data["signature"] = _signature_to_dict(ref.signature) if ref.kind == "vertex" else _shape_signature_to_dict(ref.signature)
    if ref.copy_circle_id is not None:
        data["copy_circle_id"] = ref.copy_circle_id
    if ref.lineage is not None:
        data["lineage"] = {
            "feature_id": ref.lineage.feature_id,
            "body_id": ref.lineage.body_id,
            "index": ref.lineage.index,
            "signature": _signature_to_dict(ref.lineage.signature) if ref.lineage.kind == "vertex" else _shape_signature_to_dict(ref.lineage.signature),
            **({"kind": ref.lineage.kind} if ref.lineage.kind != "vertex" else {}),
        }
    return data


def _external_reference_from_dict(data: dict) -> ExternalVertexReference:
    kind = data.get("kind", "vertex")
    signature = None
    if data.get("signature"):
        signature = _signature_from_dict(data["signature"]) if kind == "vertex" else _shape_signature_from_dict(data["signature"])
    lineage = None
    if data.get("lineage"):
        raw = data["lineage"]
        lineage_kind = raw.get("kind", "vertex")
        lineage = LineageOrigin(
            feature_id=raw["feature_id"],
            body_id=raw["body_id"],
            index=_whole_int(raw["index"], "index"),
            signature=_signature_from_dict(raw["signature"]) if lineage_kind == "vertex" else _shape_signature_from_dict(raw["signature"]),
            kind=lineage_kind,
        )
    return ExternalVertexReference(
        body_id=data["body_id"],
        vertex_index=data["vertex_index"],
        signature=signature,
        lineage=lineage,
        kind=kind,
        copy_circle_id=data.get("copy_circle_id"),
    )


def _lineage_to_dict(lineage: LineageOrigin) -> dict:
    return {
        "feature_id": lineage.feature_id,
        "body_id": lineage.body_id,
        "index": lineage.index,
        "signature": _signature_to_dict(lineage.signature) if lineage.kind == "vertex" else _shape_signature_to_dict(lineage.signature),
        **({"kind": lineage.kind} if lineage.kind != "vertex" else {}),
    }


def _lineage_from_dict(raw: dict) -> LineageOrigin:
    lineage_kind = raw.get("kind", "vertex")
    return LineageOrigin(
        feature_id=raw["feature_id"],
        body_id=raw["body_id"],
        index=_whole_int(raw["index"], "index"),
        signature=_signature_from_dict(raw["signature"]) if lineage_kind == "vertex" else _shape_signature_from_dict(raw["signature"]),
        kind=lineage_kind,
    )


def _external_curve_to_dict(made_id: str, ref: ExternalCurveReference) -> dict:
    """Plan part C: one projected copy's source. Only the fields its source uses are written."""
    data: dict = {"made_id": made_id, "source": ref.source, "made_kind": ref.made_kind}
    if ref.source == "body_edge":
        data["body_id"] = ref.body_id
        data["edge_index"] = ref.edge_index
        if ref.signature is not None:
            data["signature"] = _shape_signature_to_dict(ref.signature)
        if ref.lineage is not None:
            data["lineage"] = _lineage_to_dict(ref.lineage)
    else:
        data["source_sketch_feature_id"] = ref.source_sketch_feature_id
        data["source_entity_id"] = ref.source_entity_id
    if ref.piece:
        data["piece"] = ref.piece
    if ref.sampled_segments:
        data["sampled_segments"] = ref.sampled_segments
    return data


def _external_curve_from_dict(data: dict) -> tuple[str, ExternalCurveReference]:
    return data["made_id"], ExternalCurveReference(
        source=data["source"],
        made_kind=data["made_kind"],
        body_id=data.get("body_id", ""),
        edge_index=int(data.get("edge_index", -1)),
        source_sketch_feature_id=data.get("source_sketch_feature_id", ""),
        source_entity_id=data.get("source_entity_id", ""),
        piece=int(data.get("piece", 0)),
        sampled_segments=int(data.get("sampled_segments", 0)),
        signature=_shape_signature_from_dict(data["signature"]) if data.get("signature") else None,
        lineage=_lineage_from_dict(data["lineage"]) if data.get("lineage") else None,
    )


def sketch_to_dict(sketch: Sketch) -> dict:
    """A `Sketch`'s full state, serialized to a plain dict - the same shape
    `export_native`'s own `"sketches"` array entries use.

    Public (no leading underscore) since the standalone "2D Drawing" tool's
    own bare-Sketch save/open endpoints (`app.sketch.router`) reuse this
    verbatim rather than re-deriving a second serialization for the exact
    same `Sketch` shape - a bare Sketch has no Part/Document context, so it
    needed a save/open path independent of `export_native`/`import_native`'s
    own Document-level format, but the underlying per-Sketch dict shape is
    identical either way."""
    sketch.ensure_numbers()  # F4 / A1: a sketch is never saved with an unnumbered thing in it
    return {
        "id": sketch.id,
        "plane": sketch.plane.value if sketch.plane is not None else None,
        "origin_point_id": sketch.origin_point_id,
        # docs/origin-scope.md 5.2 (O2): world axis -> its locked construction Line. Written only when there are some (no version bump: a file without it
        # loads as before, and the document layer makes the Lines the next time it refreshes the sketch).
        **(
            {"world_axis_lines": {axis: sketch.world_axis_lines[axis] for axis in sorted(sketch.world_axis_lines) if sketch.world_axis_lines[axis] in sketch.entities}}
            if any(line_id in sketch.entities for line_id in sketch.world_axis_lines.values())
            else {}
        ),
        # Sketcher-roadmap Phase 5.
        "flip": sketch.flip,
        "rotation_quarter_turns": sketch.rotation_quarter_turns,
        "points": [_point_to_dict(p) for p in sketch.points.values()],
        "entities": [_entity_to_dict(e) for e in sketch.entities.values()],
        "constraints": [_constraint_to_dict(c) for c in sketch.constraints.values()],
        # Sketcher-roadmap Phase 4.3 v1.
        # Reference-identity overhaul: `signature` / `lineage` are written only when present, and a file without them loads exactly as before.
        "external_references": [_external_reference_to_dict(point_id, ref) for point_id, ref in sketch.external_references.items()],
        # Bug report 2026-11-18 part C: projected copies and what they follow. Written only when there are some (a copy deleted since is left out); a file
        # without it loads as before.
        **(
            {"external_curves": [_external_curve_to_dict(made_id, ref) for made_id, ref in sketch.external_curves.items() if made_id in sketch.entities or made_id in sketch.points]}
            if any(made_id in sketch.entities or made_id in sketch.points for made_id in sketch.external_curves)
            else {}
        ),
        # DIDSA-VR plan, phase 2: the Points / entities that are only reference helpers. Written only when there are some; a file without it loads as before.
        **({"reference_ids": sorted(sketch.reference_ids)} if sketch.reference_ids else {}),
        # DIDSA-VR plan, phase 3: persistent reference (driven) dimensions (the value is computed on read, not stored). Written only when there are some.
        **(
            {"reference_dimensions": [{"id": d.id, "kind": d.kind, "refs": [{"type": t, "id": i} for t, i in d.refs]} for d in sketch.reference_dimensions.values()]}
            if sketch.reference_dimensions
            else {}
        ),
        # Where the user moved each dimension label (constraint id -> parameters in sketch units). Written only when there are some; a file without it loads as before.
        **({"label_placements": sketch.live_label_placements()} if sketch.live_label_placements() else {}),
        # Parity follow-ups F4: how each dimension is read (radius / diameter, semi / full), and the number of everything (A1). Written only when there are
        # some; a file without them loads as before (the numbers are then given in the stored order).
        **({"label_shows": sketch.live_label_shows()} if sketch.live_label_shows() else {}),
        "numbers": dict(sketch.numbers),
        "number_counters": dict(sketch.number_counters),
        # A converted Arc/Circle centre's own pin (On-device feedback:
        # "converted edges... should be... locked at that projection
        # point") is a `FixedConstraint` now, not a separate field - it
        # round-trips through the ordinary "constraints" list above via
        # `_constraint_to_dict`/`_CONSTRAINT_CLASSES` like any other
        # Constraint. See `sketch_from_dict`'s own backward-compat handling
        # of a pre-FixedConstraint file's now-removed `pinned_point_ids`
        # key.
        # Sketcher-roadmap Phase 7 (2D Pattern/Mirror).
        "pattern_instances": [_pattern_instance_to_dict(i) for i in sketch.pattern_instances.values()],
        "mirror_instances": [_mirror_instance_to_dict(i) for i in sketch.mirror_instances.values()],
        # Bug report 2026-12-16 W1: linked offset groups. Written only when there are some (a group no longer whole is left out); a file without
        # the key reads as no groups.
        **({"offset_groups": [_offset_group_to_dict(g) for g in sketch.live_offset_groups()]} if sketch.live_offset_groups() else {}),
    }


def _offset_group_to_dict(group: SketchOffsetGroup) -> dict:
    return {
        "id": group.id,
        "source_entity_ids": list(group.source_entity_ids),
        "offset_entity_ids": list(group.offset_entity_ids),
        "distance": group.distance,
        "side": list(group.side),
        **({"tangent_point_ids": list(group.tangent_point_ids)} if group.tangent_point_ids else {}),
    }


def _offset_group_from_dict(data: dict) -> SketchOffsetGroup:
    try:
        group = SketchOffsetGroup(
            id=str(data["id"]),
            source_entity_ids=[str(i) for i in data["source_entity_ids"]],
            offset_entity_ids=[str(i) for i in data["offset_entity_ids"]],
            distance=float(data["distance"]),
            side=[1 if int(side) >= 0 else -1 for side in data["side"]],
            tangent_point_ids=[str(i) for i in data.get("tangent_point_ids", [])],
        )
    except (KeyError, TypeError, ValueError) as exc:
        raise NativeFormatError(f"malformed offset group: {exc}") from exc
    if not math.isfinite(group.distance) or group.distance == 0:
        raise NativeFormatError("an offset group's distance must be a non-zero number")
    return group


def sketch_from_dict(data: dict) -> Sketch:
    """The inverse of [sketch_to_dict] - public for the same reason."""
    plane_value = data.get("plane")
    sketch = Sketch(id=_require(data, "id"), plane=Plane(plane_value) if plane_value is not None else None)
    sketch._origin_point_id = data.get("origin_point_id")
    world_axis_lines = data.get("world_axis_lines") or {}
    if not isinstance(world_axis_lines, dict) or any(axis not in ("x", "y", "z") or not isinstance(line_id, str) for axis, line_id in world_axis_lines.items()):
        raise NativeFormatError("world_axis_lines must map 'x' / 'y' / 'z' to a Line id")
    sketch.world_axis_lines = dict(world_axis_lines)
    # Sketcher-roadmap Phase 5 - defaulted (not _require'd), unlike most
    # other fields in this function: a native file saved before this
    # feature existed has no opinion on orientation, and the identity
    # orientation is the correct, harmless default for it.
    sketch.set_orientation(
        flip=data.get("flip", False), rotation_quarter_turns=data.get("rotation_quarter_turns", 0)
    )
    for point_data in data.get("points", []):
        point = _point_from_dict(point_data)
        sketch.points[point.id] = point
    for entity_data in data.get("entities", []):
        entity = _entity_from_dict(entity_data)
        sketch.entities[entity.id] = entity
    for constraint_data in data.get("constraints", []):
        constraint = _constraint_from_dict(constraint_data)
        sketch.constraints[constraint.id] = constraint
    # Sketcher-roadmap Phase 4.3 v1 - defaulted to `[]`, same "a file saved
    # before this feature existed has no opinion on it" reasoning as
    # flip/rotation_quarter_turns above.
    for ref_data in data.get("external_references", []):
        sketch.external_references[ref_data["point_id"]] = _external_reference_from_dict(ref_data)
    for curve_data in data.get("external_curves", []):
        made_id, curve = _external_curve_from_dict(curve_data)
        sketch.external_curves[made_id] = curve
    sketch.reference_ids = set(data.get("reference_ids", []))
    sketch.label_placements = {
        str(cid): {str(key): float(value) for key, value in placement.items()}
        for cid, placement in data.get("label_placements", {}).items()
        if cid in sketch.constraints
    }
    for dimension_data in data.get("reference_dimensions", []):
        dimension = ReferenceDimension(
            id=dimension_data["id"],
            kind=dimension_data["kind"],
            refs=tuple((ref["type"], ref["id"]) for ref in dimension_data["refs"]),
        )
        sketch.reference_dimensions[dimension.id] = dimension
    sketch.label_shows = {
        str(cid): str(show) for cid, show in data.get("label_shows", {}).items() if cid in sketch.constraints and isinstance(show, str)
    }
    # F4 / A1: the saved numbers (only well-formed ones) and counters; whatever has no number yet (a file from before numbers) is numbered at the end, in order.
    sketch.numbers = {str(item_id): number for item_id, number in data.get("numbers", {}).items() if isinstance(number, int) and not isinstance(number, bool) and number > 0}
    sketch.number_counters = {
        str(key): number for key, number in data.get("number_counters", {}).items() if isinstance(number, int) and not isinstance(number, bool) and number > 0
    }
    # Backward compatibility: a file saved before `pinned_point_ids` was
    # replaced by `FixedConstraint` still has that key, naming Points a
    # converted Arc/Circle centre pinned in the old, non-Constraint way
    # (see `sketch_to_dict`'s own doc comment). One FixedConstraint per
    # legacy point id here, not a single one covering all of them, since
    # `Sketch.add_fixed_constraint` also accepts a bare Point id directly
    # and there's no entity grouping information left to recover from the
    # old flat id list - each Point becomes its own independently
    # deletable Fix, which is a strict UX improvement over the un-
    # deletable set entry it replaces, not a behaviour regression. Points
    # are already loaded above, so `add_fixed_constraint` can resolve
    # every id here.
    for point_id in data.get("pinned_point_ids", []):
        if point_id in sketch.points and not sketch.is_point_locked(point_id):
            sketch.add_fixed_constraint(point_id)
    # Sketcher-roadmap Phase 7 (2D Pattern/Mirror) - defaulted to `[]`, same
    # "a file saved before this feature existed has no opinion on it"
    # reasoning as external_references above.
    for instance_data in data.get("pattern_instances", []):
        instance = _pattern_instance_from_dict(instance_data)
        sketch.pattern_instances[instance.id] = instance
    for instance_data in data.get("mirror_instances", []):
        instance = _mirror_instance_from_dict(instance_data)
        sketch.mirror_instances[instance.id] = instance
    # Bug report 2026-12-16 W1: linked offset groups (additive: an older file has none). A group whose entities are not all there is dropped,
    # which is what dissolving it means (the geometry is stored on its own).
    for group_data in data.get("offset_groups", []):
        group = _offset_group_from_dict(group_data)
        sketch.offset_groups[group.id] = group
    sketch.prune_offset_groups()
    sketch.ensure_numbers()
    return sketch


# --- Document-domain reference value types --------------------------------


def _sketch_entity_ref_to_dict(ref: SketchEntityRef) -> dict:
    return {"sketch_id": ref.sketch_id, "entity_type": ref.entity_type.value, "entity_id": ref.entity_id}


def _sketch_entity_ref_from_dict(data: dict) -> SketchEntityRef:
    return SketchEntityRef(
        sketch_id=_require(data, "sketch_id"),
        entity_type=SketchEntityType(_require(data, "entity_type")),
        entity_id=_require(data, "entity_id"),
    )


def _subshape_ref_to_dict(ref: SubShapeRef) -> dict:
    data = {"body_id": ref.body_id, "shape_type": ref.shape_type.value, "index": ref.index}
    if ref.signature is not None:
        data["signature"] = _shape_signature_to_dict(ref.signature)
    if ref.lineage is not None:
        data["lineage"] = {
            "feature_id": ref.lineage.feature_id,
            "body_id": ref.lineage.body_id,
            "index": ref.lineage.index,
            "kind": ref.lineage.kind,
            "signature": _shape_signature_to_dict(ref.lineage.signature),
        }
    return data


def _subshape_ref_from_dict(data: dict) -> SubShapeRef:
    lineage = None
    if data.get("lineage"):
        raw = data["lineage"]
        lineage = LineageOrigin(
            feature_id=raw["feature_id"],
            body_id=raw["body_id"],
            index=_whole_int(raw["index"], "index"),
            signature=_shape_signature_from_dict(raw["signature"]),
            kind=raw.get("kind", "vertex"),
        )
    return SubShapeRef(
        body_id=_require(data, "body_id"),
        shape_type=SubShapeType(_require(data, "shape_type")),
        index=_require(data, "index"),
        signature=_shape_signature_from_dict(data["signature"]) if data.get("signature") else None,
        lineage=lineage,
    )


def _chamfer_edge_options_to_dict(opts: ChamferEdgeOptions) -> dict:
    return {
        "face_ref": _subshape_ref_to_dict(opts.face_ref) if opts.face_ref is not None else None,
        "angle": opts.angle,
        "flip": opts.flip,
    }


def _chamfer_edge_options_from_dict(data: dict) -> ChamferEdgeOptions:
    face_ref = data.get("face_ref")
    return ChamferEdgeOptions(
        face_ref=_subshape_ref_from_dict(face_ref) if face_ref else None,
        angle=data.get("angle"),
        flip=bool(data.get("flip", False)),
    )


def _sketch_3d_entity_ref_to_dict(ref: Sketch3DEntityRef) -> dict:
    return {"feature_id": ref.feature_id, "entity_type": ref.entity_type.value, "entity_id": ref.entity_id}


def _sketch_3d_entity_ref_from_dict(data: dict) -> Sketch3DEntityRef:
    entity_type = _known_value(Sketch3DEntityType, _require(data, "entity_type"), "entity_type")
    return Sketch3DEntityRef(_require(data, "feature_id"), entity_type, _require(data, "entity_id"))


def _sketch_or_edge_ref_to_dict(ref: SketchOrEdgeRef) -> dict:
    """`SketchOrEdgeRef`'s native-export counterpart to `app.document.
    router._sketch_or_edge_ref_to_schema` - same flat-fields-plus-optional-
    edge_ref shape as `SketchOrEdgeRefSchema` (see that class's own doc
    comment for why: so a native file exported before this field existed
    keeps importing unchanged, with `edge_ref` simply absent).

    Curve features: `curve_feature_id` is the third, additive case (a
    Sweep/Swept-Surface path or Loft/Loft-Surface guide curve pointing at a
    Helix/Intersection curve instead of a Sketch entity or Body edge) - same
    "purely additive new key, absent on anything exported before it existed"
    convention `edge_ref` itself already established."""
    if ref.curve_feature_id is not None:
        return {"curve_feature_id": ref.curve_feature_id}
    if ref.edge_ref is not None:
        return {"edge_ref": _subshape_ref_to_dict(ref.edge_ref)}
    if ref.sketch_3d_ref is not None:
        return {"sketch_3d_ref": _sketch_3d_entity_ref_to_dict(ref.sketch_3d_ref)}
    assert ref.sketch_entity_ref is not None
    return _sketch_entity_ref_to_dict(ref.sketch_entity_ref)


def _sketch_or_edge_ref_from_dict(data: dict) -> SketchOrEdgeRef:
    curve_feature_id = data.get("curve_feature_id")
    if curve_feature_id is not None:
        return SketchOrEdgeRef(curve_feature_id=curve_feature_id)
    edge_ref = data.get("edge_ref")
    if edge_ref is not None:
        return SketchOrEdgeRef(edge_ref=_subshape_ref_from_dict(edge_ref))
    if data.get("sketch_3d_ref") is not None:
        return SketchOrEdgeRef(sketch_3d_ref=_sketch_3d_entity_ref_from_dict(data["sketch_3d_ref"]))
    return SketchOrEdgeRef(sketch_entity_ref=_sketch_entity_ref_from_dict(data))


def _loft_section_to_dict(section: LoftSection) -> dict:
    return {
        "sketch_feature_id": section.sketch_feature_id,
        "profile_refs": [_sketch_entity_ref_to_dict(r) for r in section.profile_refs],
        "reference_point": _sketch_entity_ref_to_dict(section.reference_point)
        if section.reference_point
        else None,
        "alignment_point": _sketch_entity_ref_to_dict(section.alignment_point)
        if section.alignment_point
        else None,
        "edge_ref": _subshape_ref_to_dict(section.edge_ref) if section.edge_ref else None,
        "seam_param": section.seam_param,
        "reverse": section.reverse,
    }


def _loft_section_from_dict(data: dict) -> LoftSection:
    return LoftSection(
        sketch_feature_id=data.get("sketch_feature_id"),
        profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
        reference_point=_sketch_entity_ref_from_dict(data["reference_point"])
        if data.get("reference_point")
        else None,
        alignment_point=_sketch_entity_ref_from_dict(data["alignment_point"])
        if data.get("alignment_point")
        else None,
        edge_ref=_subshape_ref_from_dict(data["edge_ref"]) if data.get("edge_ref") else None,
        seam_param=data.get("seam_param"),
        reverse=bool(data.get("reverse", False)),
    )


def _gear_group_to_dict(group: GearGroup) -> dict:
    return {
        "id": group.id,
        "module": group.module,
        "pressure_angle_degrees": group.pressure_angle_degrees,
        "display_color": group.display_color,
    }


def _gear_group_from_dict(data: dict) -> GearGroup:
    return GearGroup(
        id=_require(data, "id"),
        module=_require(data, "module"),
        pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
        display_color=data.get("display_color"),
    )


def _gear_chain_member_to_dict(member: GearChainMemberSpec) -> dict:
    return {
        "member_type": member.member_type.value,
        "group_id": member.group_id,
        "tooth_count": member.tooth_count,
        "face_width": member.face_width,
        "outer_diameter": member.outer_diameter,
    }


def _gear_chain_member_from_dict(data: dict) -> GearChainMemberSpec:
    return GearChainMemberSpec(
        member_type=GearChainMemberType(_require(data, "member_type")),
        group_id=_require(data, "group_id"),
        tooth_count=_require(data, "tooth_count"),
        face_width=_require(data, "face_width"),
        outer_diameter=data.get("outer_diameter"),
    )


def _bevel_pair_member_to_dict(member: BevelPairMemberSpec) -> dict:
    return {
        "tooth_count": member.tooth_count,
        "profile_shift": member.profile_shift,
        "spiral_hand": member.spiral_hand.value,
    }


def _bevel_pair_member_from_dict(data: dict) -> BevelPairMemberSpec:
    return BevelPairMemberSpec(
        tooth_count=_require(data, "tooth_count"),
        # No second arg (defaults to None, not 0.0) - same "missing/null
        # means auto" convention `backing_height`'s own native-format
        # round-trip already uses (data.get("backing_height") above).
        profile_shift=data.get("profile_shift"),
        spiral_hand=SpiralBevelHand(data.get("spiral_hand", "right")),
    )


def _gear_chain_stage_to_dict(stage: GearChainStage) -> dict:
    return {
        "turn_angle_degrees": stage.turn_angle_degrees,
        "member": _gear_chain_member_to_dict(stage.member) if stage.member is not None else None,
        "compound_member_a": _gear_chain_member_to_dict(stage.compound_member_a)
        if stage.compound_member_a is not None
        else None,
        "compound_member_b": _gear_chain_member_to_dict(stage.compound_member_b)
        if stage.compound_member_b is not None
        else None,
        "compound_axial_offset": stage.compound_axial_offset,
        "compound_merge": stage.compound_merge.value,
    }


def _gear_chain_stage_from_dict(data: dict) -> GearChainStage:
    return GearChainStage(
        turn_angle_degrees=data.get("turn_angle_degrees", 0.0),
        member=_gear_chain_member_from_dict(data["member"]) if data.get("member") else None,
        compound_member_a=_gear_chain_member_from_dict(data["compound_member_a"])
        if data.get("compound_member_a")
        else None,
        compound_member_b=_gear_chain_member_from_dict(data["compound_member_b"])
        if data.get("compound_member_b")
        else None,
        compound_axial_offset=data.get("compound_axial_offset", 0.0),
        compound_merge=MergeMode(data.get("compound_merge", MergeMode.FUSE_INTO_ONE.value)),
    )


def _point_ref_to_dict(ref: PointRef) -> dict:
    if ref.sketch_3d_ref is not None:  # its key is written only when it is set: a file without a 3D sketch is byte for byte what it was
        return {"sketch_3d_ref": _sketch_3d_entity_ref_to_dict(ref.sketch_3d_ref)}
    return {
        "vertex_ref": _subshape_ref_to_dict(ref.vertex_ref) if ref.vertex_ref else None,
        "sketch_point_ref": _sketch_entity_ref_to_dict(ref.sketch_point_ref) if ref.sketch_point_ref else None,
        "fixed_point": ref.fixed_point.value if ref.fixed_point else None,
    }


def _known_value(enum_type, value, field_name: str):
    """A reference's enum value (`fixed_point`, `fixed_axis`, ...), or `NativeFormatError` (a 422 on import, not a 500) for one it does not know."""
    try:
        return enum_type(value)
    except ValueError:
        raise NativeFormatError(f"Unknown {field_name}: {value!r}") from None


def _point_ref_from_dict(data: dict) -> PointRef:
    return PointRef(
        vertex_ref=_subshape_ref_from_dict(data["vertex_ref"]) if data.get("vertex_ref") else None,
        sketch_point_ref=_sketch_entity_ref_from_dict(data["sketch_point_ref"])
        if data.get("sketch_point_ref")
        else None,
        fixed_point=_known_value(FixedPoint, data["fixed_point"], "fixed_point") if data.get("fixed_point") else None,
        sketch_3d_ref=_sketch_3d_entity_ref_from_dict(data["sketch_3d_ref"]) if data.get("sketch_3d_ref") else None,
    )


def _sketch_origin_to_dict(origin: SketchOrigin) -> dict:
    return {
        "point_ref": _point_ref_to_dict(origin.point_ref) if origin.point_ref else None,
        "circle_centre_ref": _subshape_ref_to_dict(origin.circle_centre_ref) if origin.circle_centre_ref else None,
    }


def _sketch_origin_from_dict(data: dict) -> SketchOrigin:
    return SketchOrigin(
        point_ref=_point_ref_from_dict(data["point_ref"]) if data.get("point_ref") else None,
        circle_centre_ref=_subshape_ref_from_dict(data["circle_centre_ref"]) if data.get("circle_centre_ref") else None,
    )


def _plane_ref_to_dict(ref: PlaneRef) -> dict:
    return {
        "face_ref": _subshape_ref_to_dict(ref.face_ref) if ref.face_ref else None,
        "fixed_plane": ref.fixed_plane.value if ref.fixed_plane else None,
        "plane_feature_id": ref.plane_feature_id,
    }


def _plane_ref_from_dict(data: dict) -> PlaneRef:
    return PlaneRef(
        face_ref=_subshape_ref_from_dict(data["face_ref"]) if data.get("face_ref") else None,
        fixed_plane=Plane(data["fixed_plane"]) if data.get("fixed_plane") else None,
        plane_feature_id=data.get("plane_feature_id"),
    )


def _split_tool_ref_to_dict(ref: SplitToolRef) -> dict:
    return {
        "plane_ref": _plane_ref_to_dict(ref.plane_ref) if ref.plane_ref else None,
        "surface_feature_id": ref.surface_feature_id,
        "sketch_line_ref": _sketch_entity_ref_to_dict(ref.sketch_line_ref) if ref.sketch_line_ref else None,
    }


def _split_tool_ref_from_dict(data: dict) -> SplitToolRef:
    return SplitToolRef(
        plane_ref=_plane_ref_from_dict(data["plane_ref"]) if data.get("plane_ref") else None,
        surface_feature_id=data.get("surface_feature_id"),
        sketch_line_ref=_sketch_entity_ref_from_dict(data["sketch_line_ref"])
        if data.get("sketch_line_ref")
        else None,
    )


def _axis_ref_to_dict(ref: AxisRef) -> dict:
    if ref.sketch_3d_ref is not None:  # as `_point_ref_to_dict`
        return {"sketch_3d_ref": _sketch_3d_entity_ref_to_dict(ref.sketch_3d_ref)}
    return {
        "fixed_axis": ref.fixed_axis.value if ref.fixed_axis else None,
        "edge_ref": _subshape_ref_to_dict(ref.edge_ref) if ref.edge_ref else None,
        "face_ref": _subshape_ref_to_dict(ref.face_ref) if ref.face_ref else None,
        "sketch_line_ref": _sketch_entity_ref_to_dict(ref.sketch_line_ref) if ref.sketch_line_ref else None,
    }


def _axis_ref_from_dict(data: dict) -> AxisRef:
    if not isinstance(data, dict):
        raise NativeFormatError("An axis reference must be an object")
    return AxisRef(
        fixed_axis=_known_value(FixedAxis, data["fixed_axis"], "fixed_axis") if data.get("fixed_axis") else None,
        edge_ref=_subshape_ref_from_dict(data["edge_ref"]) if data.get("edge_ref") else None,
        face_ref=_subshape_ref_from_dict(data["face_ref"]) if data.get("face_ref") else None,
        sketch_line_ref=_sketch_entity_ref_from_dict(data["sketch_line_ref"]) if data.get("sketch_line_ref") else None,
        sketch_3d_ref=_sketch_3d_entity_ref_from_dict(data["sketch_3d_ref"]) if data.get("sketch_3d_ref") else None,
    )


def _offset_source_ref_to_dict(ref: OffsetSourceRef) -> dict:
    return {
        "face_ref": _subshape_ref_to_dict(ref.face_ref) if ref.face_ref else None,
        "surface_feature_id": ref.surface_feature_id,
    }


def _offset_source_ref_from_dict(data: dict) -> OffsetSourceRef:
    return OffsetSourceRef(
        face_ref=_subshape_ref_from_dict(data["face_ref"]) if data.get("face_ref") else None,
        surface_feature_id=data.get("surface_feature_id"),
    )


# --- Features --------------------------------------------------------------


def _sketch_3d_part_ref_to_dict(ref: Sketch3DPartRef) -> dict:
    if ref.plane is not None:
        return {"plane": _plane_ref_to_dict(ref.plane)}
    name = next(name for name in _SKETCH_3D_SHAPES if getattr(ref, name) is not None)
    return {name: _subshape_ref_to_dict(getattr(ref, name))}


def _sketch_3d_part_ref_from_dict(data: dict) -> Sketch3DPartRef:
    if data.get("plane"):
        return Sketch3DPartRef(plane=_plane_ref_from_dict(data["plane"]))
    return Sketch3DPartRef(**{name: _subshape_ref_from_dict(data[name]) for name in _SKETCH_3D_SHAPES if data.get(name)})


_SKETCH_3D_SHAPES = ("edge", "vertex", "circle_centre", "edge_middle")


def _sketch_3d_to_dict(feature: Sketch3DFeature) -> dict:
    """The state in the shape the API gives it, but that a `part` keeps its signature (as every sub-shape reference in a file does)."""

    def item(one) -> dict:
        data = {f.name: getattr(one, f.name) for f in dataclasses.fields(one)}
        return {**data, "part": _sketch_3d_part_ref_to_dict(one.part) if one.part is not None else None}

    state = feature.state
    data = {
        "type": "sketch_3d",
        "id": feature.id,
        "state": {
            "points": [dataclasses.asdict(point) for point in state.points],
            "lines": [dataclasses.asdict(line) for line in state.lines],
            "bends": [dataclasses.asdict(bend) for bend in state.bends],
            "relations": [item(relation) for relation in state.relations],
            "sizes": [item(size) for size in state.sizes],
        },
    }
    if feature.planes:
        data["planes"] = {
            size_id: {"point": list(plane.point), "normal": list(plane.normal)} for size_id, plane in feature.planes.items()
        }
    return data


def _sketch_3d_from_dict(data: dict) -> Sketch3DFeature:
    def made(kind, one: dict):
        known = {f.name for f in dataclasses.fields(kind)}
        values = {name: value for name, value in one.items() if name in known}
        if values.get("part"):
            values["part"] = _sketch_3d_part_ref_from_dict(values["part"])
        return kind(**values)

    def triple(values) -> tuple[float, float, float]:
        x, y, z = (float(v) for v in values)
        return (x, y, z)

    try:
        saved = _require(data, "state")
        kinds = {"points": Point3D, "lines": Line3D, "bends": Bend3D, "relations": Relation3D, "sizes": Size3D}
        state = Sketch3D(**{name: [made(kind, one) for one in saved.get(name, [])] for name, kind in kinds.items()})
        for one in (*state.relations, *state.sizes):
            if one.part is not None and not one.part.is_well_formed():
                raise NativeFormatError("A 3D sketch takes something from the part that is of the wrong kind")
        check_state(state)
        planes = {
            size_id: PlaneAt(triple(plane["point"]), triple(plane["normal"])) for size_id, plane in (data.get("planes") or {}).items()
        }
    except Sketch3DError as error:
        raise NativeFormatError(f"A 3D sketch that cannot be read: {error.detail}") from None
    except (TypeError, KeyError, AttributeError, ValueError) as error:
        raise NativeFormatError(f"A 3D sketch that cannot be read: {error}") from None
    return Sketch3DFeature(id=_require(data, "id"), state=state, planes=planes)


def _feature_to_dict(feature: Feature) -> dict:
    if isinstance(feature, SketchFeature):
        data = {
            "type": "sketch",
            "id": feature.id,
            "sketch_id": feature.sketch_id,
            "plane_feature_id": feature.plane_feature_id,
        }
        if feature.origin is not None:  # written only when set: a file with no moved origin is byte-for-byte what it was
            data["origin"] = _sketch_origin_to_dict(feature.origin)
        if feature.x_axis_ref is not None:  # likewise: only a Sketch aligned to an edge or line writes its reference
            data["x_axis_ref"] = _sketch_or_edge_ref_to_dict(feature.x_axis_ref)
        return data
    if isinstance(feature, ExtrudeFeature):
        extrude_dict = {
            "type": "extrude",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "extrude_type": feature.extrude_type.value,
            "start_distance": feature.start_distance,
            "end_distance": feature.end_distance,
            "target_body_ids": list(feature.target_body_ids),
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
            "thickness": feature.thickness,
            "thickness_direction": feature.thickness_direction.value,
            "draft_angle": feature.draft_angle,
            "draft_outward": feature.draft_outward,
        }
        if feature.direction_ref is not None:  # written only when set: a file without one is byte-for-byte what it was
            extrude_dict["direction_ref"] = _axis_ref_to_dict(feature.direction_ref)
        if feature.end_type != ExtrudeEnd.DISTANCE:  # likewise, each only when it is not the default
            extrude_dict["end_type"] = feature.end_type.value
        if feature.end_side != ExtrudeSide.POSITIVE:
            extrude_dict["end_side"] = feature.end_side.value
        if feature.end_ref is not None:
            extrude_dict["end_ref"] = _plane_ref_to_dict(feature.end_ref)
        return extrude_dict
    if isinstance(feature, SurfaceFeature):
        return {
            "type": "surface",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "start_distance": feature.start_distance,
            "end_distance": feature.end_distance,
            "direction_ref": _axis_ref_to_dict(feature.direction_ref)
            if feature.direction_ref
            else None,
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
    if isinstance(feature, PlanarSurfaceFeature):
        return {
            "type": "planar_surface",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
    if isinstance(feature, RevolveSurfaceFeature):
        return {
            "type": "revolve_surface",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "axis": _axis_ref_to_dict(feature.axis),
            "angle": feature.angle,
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
    if isinstance(feature, SweptSurfaceFeature):
        return {
            "type": "swept_surface",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "path_refs": [_sketch_or_edge_ref_to_dict(r) for r in feature.path_refs],
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
    if isinstance(feature, LoftSurfaceFeature):
        return {
            "type": "loft_surface",
            "id": feature.id,
            "sections": [_loft_section_to_dict(section) for section in feature.sections],
            "ruled": feature.ruled,
            "guide_curves": [[_sketch_or_edge_ref_to_dict(r) for r in guide] for guide in feature.guide_curves],
        }
    if isinstance(feature, RuledSurfaceFeature):
        return {
            "type": "ruled_surface",
            "id": feature.id,
            "sections": [_loft_section_to_dict(section) for section in feature.sections],
        }
    if isinstance(feature, ThickenFeature):
        return {
            "type": "thicken",
            "id": feature.id,
            "surface_feature_id": feature.surface_feature_id,
            "thickness": feature.thickness,
        }
    if isinstance(feature, KnitSurfaceFeature):
        return {
            "type": "knit_surface",
            "id": feature.id,
            "surface_feature_ids": list(feature.surface_feature_ids),
        }
    if isinstance(feature, SolidFromSurfacesFeature):
        return {
            "type": "solid_from_surfaces",
            "id": feature.id,
            "surface_feature_ids": list(feature.surface_feature_ids),
        }
    if isinstance(feature, OffsetSurfaceFeature):
        return {
            "type": "offset_surface",
            "id": feature.id,
            "source": _offset_source_ref_to_dict(feature.source),
            "distance": feature.distance,
        }
    if isinstance(feature, CreatePlaneFeature):
        return {
            "type": "create_plane",
            "id": feature.id,
            "plane_type": feature.plane_type.value,
            "face_refs": [_plane_ref_to_dict(r) for r in feature.face_refs],
            "offset": feature.offset,
            "line_ref": _sketch_entity_ref_to_dict(feature.line_ref) if feature.line_ref else None,
            "point_ref": _sketch_entity_ref_to_dict(feature.point_ref) if feature.point_ref else None,
            "edge_ref": _subshape_ref_to_dict(feature.edge_ref) if feature.edge_ref else None,
            "vertex_ref": _subshape_ref_to_dict(feature.vertex_ref) if feature.vertex_ref else None,
            "point_refs": [_point_ref_to_dict(r) for r in feature.point_refs],
            "curve_feature_id": feature.curve_feature_id,
            "curve_parameter": feature.curve_parameter,
            # Written only when set: a file without a 3D sketch is byte for byte what it was.
            **{
                key: _sketch_3d_entity_ref_to_dict(ref)
                for key, ref in (("sketch_3d_line_ref", feature.sketch_3d_line_ref), ("sketch_3d_point_ref", feature.sketch_3d_point_ref))
                if ref is not None
            },
            # Square to a line: written only for that type.
            **({"along": _sketch_or_edge_ref_to_dict(feature.along), "from_end": feature.from_end} if feature.along is not None else {}),
            **({"through": _point_ref_to_dict(feature.through)} if feature.through is not None else {}),
            **{key: value for key, value in (("at_fraction", feature.at_fraction), ("at_distance", feature.at_distance)) if value is not None},
            **({"extent": list(feature.extent)} if feature.extent is not None else {}),
        }
    if isinstance(feature, CurveFeature):
        return {
            "type": "curve",
            "id": feature.id,
            "curve_type": feature.curve_type.value,
            "axis_ref": _plane_ref_to_dict(feature.axis_ref) if feature.axis_ref else None,
            "radius": feature.radius,
            "end_radius": feature.end_radius,
            "segments": [{"pitch": seg.pitch, "turns": seg.turns} for seg in feature.segments],
            "pitch_points": [{"at": point.at, "pitch": point.pitch} for point in feature.pitch_points],
            "right_handed": feature.right_handed,
            "sketch_feature_id_a": feature.sketch_feature_id_a,
            "profile_refs_a": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs_a],
            "sketch_feature_id_b": feature.sketch_feature_id_b,
            "profile_refs_b": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs_b],
        }
    if isinstance(feature, Sketch3DFeature):
        return _sketch_3d_to_dict(feature)
    if isinstance(feature, FillSurfaceFeature):
        return {
            "type": "fill_surface",
            "id": feature.id,
            "boundary_refs": [_sketch_or_edge_ref_to_dict(r) for r in feature.boundary_refs],
        }
    if isinstance(feature, FilletFeature):
        return {
            "type": "fillet",
            "id": feature.id,
            "edge_refs": [_subshape_ref_to_dict(r) for r in feature.edge_refs],
            "radius": feature.radius,
        }
    if isinstance(feature, ChamferFeature):
        return {
            "type": "chamfer",
            "id": feature.id,
            "edge_refs": [_subshape_ref_to_dict(r) for r in feature.edge_refs],
            "distance": feature.distance,
            # Feature 3: JSON object keys must be strings - converted back
            # to int on read. Absent in pre-Feature-3 files (read as {}).
            "edge_options": {
                str(i): _chamfer_edge_options_to_dict(opts) for i, opts in sorted(feature.edge_options.items())
            },
        }
    if isinstance(feature, RevolveFeature):
        revolve_dict = {
            "type": "revolve",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "axis": _axis_ref_to_dict(feature.axis),
            "angle": feature.angle,
            "mode": feature.mode.value,
            "target_body_ids": list(feature.target_body_ids),
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
        if feature.thickness is not None:  # thin revolve: written only when set, so a solid revolve's file is unchanged
            revolve_dict["thickness"] = feature.thickness
            revolve_dict["thickness_direction"] = feature.thickness_direction.value
        return revolve_dict
    if isinstance(feature, SweepFeature):
        sweep_dict = {
            "type": "sweep",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "path_refs": [_sketch_or_edge_ref_to_dict(r) for r in feature.path_refs],
            "mode": feature.mode.value,
            "target_body_ids": list(feature.target_body_ids),
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
        }
        if feature.thickness is not None:  # a thin Sweep only, as a thin Revolve above
            sweep_dict["thickness"] = feature.thickness
            sweep_dict["thickness_direction"] = feature.thickness_direction.value
        return sweep_dict
    if isinstance(feature, ImportFeature):
        return {
            "type": "import",
            "id": feature.id,
            "source_format": feature.source_format.value,
            # The Feature's own true source of truth (see its docstring) -
            # base64 inside JSON, same as the create payload over HTTP.
            "source_data_base64": base64.b64encode(feature.source_data).decode("ascii"),
        }
    if isinstance(feature, MirrorFeature):
        return {
            "type": "mirror",
            "id": feature.id,
            "source_body_ids": list(feature.source_body_ids),
            "mirror_plane": _plane_ref_to_dict(feature.mirror_plane),
            "source_feature_ids": list(feature.source_feature_ids),
            "merge": feature.merge.value,
            # Phase 8 (`docs/pattern-mirror-scope.md` §2.11/§4): the third,
            # mutually-exclusive seed-picking mode - `None` for every
            # Mirror persisted before this field existed, or one using the
            # ordinary source_body_ids/source_feature_ids path.
            "tool_feature_id": feature.tool_feature_id,
            "extra_tool_feature_ids": list(feature.extra_tool_feature_ids),
        }
    if isinstance(feature, MergeFeature):
        return {
            "type": "merge",
            "id": feature.id,
            "body_ids": list(feature.body_ids),
        }
    if isinstance(feature, BooleanFeature):
        return {
            "type": "boolean",
            "id": feature.id,
            "operation": feature.operation.value,
            "target_body_ids": list(feature.target_body_ids),
            "tool_body_ids": list(feature.tool_body_ids),
            "consume_tool_bodies": feature.consume_tool_bodies,
        }
    if isinstance(feature, DeleteBodyFeature):
        return {
            "type": "delete_body",
            "id": feature.id,
            "body_ids": list(feature.body_ids),
        }
    if isinstance(feature, ScaleBodyFeature):
        return {
            "type": "scale_body",
            "id": feature.id,
            "body_id": feature.body_id,
            "factor": feature.factor,
        }
    if isinstance(feature, MoveBodyFeature):
        return {
            "type": "move_body",
            "id": feature.id,
            "body_id": feature.body_id,
            "delta": list(feature.delta),
            "rotation_axis": _axis_ref_to_dict(feature.rotation_axis)
            if feature.rotation_axis
            else None,
            "rotation_angle_degrees": feature.rotation_angle_degrees,
            "make_copy": feature.make_copy,
        }
    if isinstance(feature, DeleteFaceFeature):
        return {
            "type": "delete_face",
            "id": feature.id,
            "face_refs": [_subshape_ref_to_dict(r) for r in feature.face_refs],
        }
    if isinstance(feature, ShellFeature):
        return {
            "type": "shell",
            "id": feature.id,
            "body_id": feature.body_id,
            "faces_to_remove": [_subshape_ref_to_dict(r) for r in feature.faces_to_remove],
            "thickness": feature.thickness,
            "thickness_direction": feature.thickness_direction.value,
        }
    if isinstance(feature, MoveFaceFeature):
        return {
            "type": "move_face",
            "id": feature.id,
            "face_refs": [_subshape_ref_to_dict(r) for r in feature.face_refs],
            "offset_distance": feature.offset_distance,
            "delta": list(feature.delta) if feature.delta is not None else None,
            "direction_ref": _axis_ref_to_dict(feature.direction_ref)
            if feature.direction_ref
            else None,
            "direction_distance": feature.direction_distance,
        }
    if isinstance(feature, SplitFeature):
        return {
            "type": "split",
            "id": feature.id,
            "target_body_id": feature.target_body_id,
            "tool": _split_tool_ref_to_dict(feature.tool),
        }
    if isinstance(feature, PatternFeature):
        return {
            "type": "pattern",
            "id": feature.id,
            "source_body_ids": list(feature.source_body_ids),
            "source_feature_ids": list(feature.source_feature_ids),
            "pattern_type": feature.pattern_type.value,
            "direction_1": _axis_ref_to_dict(feature.direction_1)
            if feature.direction_1
            else None,
            "count_1": feature.count_1,
            "spacing_1": feature.spacing_1,
            "reverse_1": feature.reverse_1,
            "direction_2": _axis_ref_to_dict(feature.direction_2)
            if feature.direction_2
            else None,
            "count_2": feature.count_2,
            "spacing_2": feature.spacing_2,
            "reverse_2": feature.reverse_2,
            "axis": _axis_ref_to_dict(feature.axis) if feature.axis else None,
            "count_angular": feature.count_angular,
            "angle_total": feature.angle_total,
            "reverse_angular": feature.reverse_angular,
            "orientation_mode": feature.orientation_mode.value,
            "skip_indices": list(feature.skip_indices),
            "merge": feature.merge.value,
            # Phase 8: mirrors MirrorFeature's own identical field above.
            "tool_feature_id": feature.tool_feature_id,
            "extra_tool_feature_ids": list(feature.extra_tool_feature_ids),
        }
    if isinstance(feature, GearFeature):
        return {
            "type": "gear",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "gear_type": feature.gear_type.value,
            "is_internal": feature.is_internal,
            "module": feature.module,
            "tooth_count": feature.tooth_count,
            "face_width": feature.face_width,
            "pressure_angle_degrees": feature.pressure_angle_degrees,
            "profile_shift": feature.profile_shift,
            "backlash": feature.backlash,
            "root_fillet_radius": feature.root_fillet_radius,
            "outer_diameter": feature.outer_diameter,
            "target_body_ids": list(feature.target_body_ids),
            # Workstream 4a: default 0.0/False for every gear persisted
            # before these two fields existed.
            "helix_angle_degrees": feature.helix_angle_degrees,
            "herringbone": feature.herringbone,
            # On-device feedback (herringbone/complex-gear timeout
            # investigation): default 12 for every gear persisted before
            # this field existed - see GearFeature.points_per_flank's own
            # docstring.
            "points_per_flank": feature.points_per_flank,
            # Written only when set, so a gear without a bore saves
            # byte-identically to before the field existed.
            **({"bore_diameter": feature.bore_diameter} if feature.bore_diameter > 0 else {}),
        }
    if isinstance(feature, RackFeature):
        return {
            "type": "rack",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "rack_type": feature.rack_type.value,
            "module": feature.module,
            "tooth_count": feature.tooth_count,
            "face_width": feature.face_width,
            "pressure_angle_degrees": feature.pressure_angle_degrees,
            "backlash": feature.backlash,
            "backing_height": feature.backing_height,
            "target_body_ids": list(feature.target_body_ids),
        }
    if isinstance(feature, SpringFeature):
        return {
            "type": "spring",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "mean_diameter": feature.mean_diameter,
            "wire_diameter": feature.wire_diameter,
            "free_length": feature.free_length,
            "active_coils": feature.active_coils,
            "start_end": feature.start_end.value,
            "finish_end": feature.finish_end.value,
            "right_handed": feature.right_handed,
        }
    if isinstance(feature, FabricationFeature):
        return {"type": "fabrication", "id": feature.id, "state": state_to_dict(feature.state, _sketch_or_edge_ref_to_dict)}
    if isinstance(feature, WrapFeature):
        return {
            "type": "wrap",
            "id": feature.id,
            "sketch_feature_id": feature.sketch_feature_id,
            "profile_refs": [_sketch_entity_ref_to_dict(r) for r in feature.profile_refs],
            "face_ref": _subshape_ref_to_dict(feature.face_ref),
            "output": feature.output.value,
            "height": feature.height,
            "other_side": feature.other_side,
            "turn_degrees": feature.turn_degrees,
            "mirrored": feature.mirrored,
        }
    if isinstance(feature, BevelGearFeature):
        return {
            "type": "bevel_gear",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "bevel_type": feature.bevel_type.value,
            "module": feature.module,
            "tooth_count": feature.tooth_count,
            "face_width": feature.face_width,
            "pitch_cone_angle_degrees": feature.pitch_cone_angle_degrees,
            "pressure_angle_degrees": feature.pressure_angle_degrees,
            "backlash": feature.backlash,
            "profile_shift": feature.profile_shift,
            "target_body_ids": list(feature.target_body_ids),
            "points_per_flank": feature.points_per_flank,
            "spiral_angle_degrees": feature.spiral_angle_degrees,
            "spiral_hand": feature.spiral_hand.value,
            **({"bore_diameter": feature.bore_diameter} if feature.bore_diameter > 0 else {}),
        }
    if isinstance(feature, BevelPairFeature):
        return {
            "type": "bevel_pair",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "module": feature.module,
            "member_1": _bevel_pair_member_to_dict(feature.member_1),
            "member_2": _bevel_pair_member_to_dict(feature.member_2),
            "face_width": feature.face_width,
            "pressure_angle_degrees": feature.pressure_angle_degrees,
            "shaft_angle_degrees": feature.shaft_angle_degrees,
            "backlash": feature.backlash,
            "points_per_flank": feature.points_per_flank,
            "spiral_angle_degrees": feature.spiral_angle_degrees,
        }
    if isinstance(feature, LoftFeature):
        return {
            "type": "loft",
            "id": feature.id,
            "sections": [_loft_section_to_dict(section) for section in feature.sections],
            "mode": feature.mode.value,
            "ruled": feature.ruled,
            "target_body_ids": list(feature.target_body_ids),
            "thickness": feature.thickness,
            "thin_from_closed_profile": feature.thin_from_closed_profile,
            "guide_curves": [[_sketch_or_edge_ref_to_dict(r) for r in guide] for guide in feature.guide_curves],
        }
    if isinstance(feature, GearChainFeature):
        return {
            "type": "gear_chain",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "groups": [_gear_group_to_dict(g) for g in feature.groups],
            "stages": [_gear_chain_stage_to_dict(s) for s in feature.stages],
            "start_direction_degrees": feature.start_direction_degrees,
            "print_clearance_margin": feature.print_clearance_margin,
        }
    if isinstance(feature, PlanetaryGearFeature):
        return {
            "type": "planetary_gear",
            "id": feature.id,
            "plane_ref": _plane_ref_to_dict(feature.plane_ref),
            "module": feature.module,
            "sun_tooth_count": feature.sun_tooth_count,
            "ring_tooth_count": feature.ring_tooth_count,
            "planet_count": feature.planet_count,
            "face_width": feature.face_width,
            "ring_outer_diameter": feature.ring_outer_diameter,
            "pressure_angle_degrees": feature.pressure_angle_degrees,
        }
    raise NativeFormatError(f"No native export mapping for feature type: {feature.type!r}")


def _feature_from_dict(data: dict) -> Feature:
    feature_type = _require(data, "type")
    feature_id = _require(data, "id")
    if feature_type == "sketch":
        return SketchFeature(
            id=feature_id,
            sketch_id=_require(data, "sketch_id"),
            plane_feature_id=data.get("plane_feature_id"),
            origin=_sketch_origin_from_dict(data["origin"]) if data.get("origin") else None,
            x_axis_ref=_sketch_or_edge_ref_from_dict(data["x_axis_ref"]) if data.get("x_axis_ref") else None,
        )
    if feature_type == "extrude":
        return ExtrudeFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            extrude_type=ExtrudeType(_require(data, "extrude_type")),
            start_distance=_require(data, "start_distance"),
            end_distance=_require(data, "end_distance"),
            target_body_ids=list(data.get("target_body_ids", [])),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
            thickness=data.get("thickness"),
            thickness_direction=ThicknessDirection(data.get("thickness_direction", ThicknessDirection.OUTWARD.value)),
            draft_angle=data.get("draft_angle"),
            draft_outward=data.get("draft_outward", True),
            direction_ref=_axis_ref_from_dict(data["direction_ref"]) if data.get("direction_ref") else None,
            end_type=ExtrudeEnd(data.get("end_type", ExtrudeEnd.DISTANCE.value)),
            end_side=ExtrudeSide(data.get("end_side", ExtrudeSide.POSITIVE.value)),
            end_ref=_plane_ref_from_dict(data["end_ref"]) if data.get("end_ref") else None,
        )
    if feature_type == "surface":
        return SurfaceFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            start_distance=_require(data, "start_distance"),
            end_distance=_require(data, "end_distance"),
            direction_ref=_axis_ref_from_dict(data["direction_ref"])
            if data.get("direction_ref")
            else None,
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
        )
    if feature_type == "planar_surface":
        return PlanarSurfaceFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
        )
    if feature_type == "revolve_surface":
        return RevolveSurfaceFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            axis=_axis_ref_from_dict(_require(data, "axis")),
            angle=_require(data, "angle"),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
        )
    if feature_type == "swept_surface":
        return SweptSurfaceFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            path_refs=[_sketch_or_edge_ref_from_dict(r) for r in data.get("path_refs", [])],
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
        )
    if feature_type == "loft_surface":
        return LoftSurfaceFeature(
            id=feature_id,
            sections=[_loft_section_from_dict(s) for s in data.get("sections", [])],
            ruled=data.get("ruled", False),
            guide_curves=[[_sketch_or_edge_ref_from_dict(r) for r in guide] for guide in data.get("guide_curves", [])],
        )
    if feature_type == "ruled_surface":
        return RuledSurfaceFeature(
            id=feature_id,
            sections=[_loft_section_from_dict(s) for s in data.get("sections", [])],
        )
    if feature_type == "thicken":
        return ThickenFeature(
            id=feature_id,
            surface_feature_id=_require(data, "surface_feature_id"),
            thickness=_require(data, "thickness"),
        )
    if feature_type == "knit_surface":
        return KnitSurfaceFeature(
            id=feature_id,
            surface_feature_ids=list(data.get("surface_feature_ids", [])),
        )
    if feature_type == "solid_from_surfaces":
        return SolidFromSurfacesFeature(
            id=feature_id,
            surface_feature_ids=list(data.get("surface_feature_ids", [])),
        )
    if feature_type == "offset_surface":
        return OffsetSurfaceFeature(
            id=feature_id,
            source=_offset_source_ref_from_dict(_require(data, "source")),
            distance=_require(data, "distance"),
        )
    if feature_type == "create_plane":
        from app.document.plane_extent import saved_extent  # here, not above: it needs OCCT, and this module does not

        return CreatePlaneFeature(
            id=feature_id,
            plane_type=PlaneType(_require(data, "plane_type")),
            face_refs=[_plane_ref_from_dict(r) for r in data.get("face_refs", [])],
            offset=data.get("offset"),
            line_ref=_sketch_entity_ref_from_dict(data["line_ref"]) if data.get("line_ref") else None,
            point_ref=_sketch_entity_ref_from_dict(data["point_ref"]) if data.get("point_ref") else None,
            edge_ref=_subshape_ref_from_dict(data["edge_ref"]) if data.get("edge_ref") else None,
            vertex_ref=_subshape_ref_from_dict(data["vertex_ref"]) if data.get("vertex_ref") else None,
            point_refs=[_point_ref_from_dict(r) for r in data.get("point_refs", [])],
            curve_feature_id=data.get("curve_feature_id"),
            curve_parameter=data.get("curve_parameter"),
            sketch_3d_line_ref=_sketch_3d_entity_ref_from_dict(data["sketch_3d_line_ref"]) if data.get("sketch_3d_line_ref") else None,
            sketch_3d_point_ref=_sketch_3d_entity_ref_from_dict(data["sketch_3d_point_ref"]) if data.get("sketch_3d_point_ref") else None,
            along=_sketch_or_edge_ref_from_dict(data["along"]) if data.get("along") else None,
            through=_point_ref_from_dict(data["through"]) if data.get("through") else None,
            at_fraction=data.get("at_fraction"),
            at_distance=data.get("at_distance"),
            from_end=bool(data.get("from_end", False)),
            extent=saved_extent(data["extent"]) if data.get("extent") else None,
        )
    if feature_type == "curve":
        return CurveFeature(
            id=feature_id,
            curve_type=CurveType(_require(data, "curve_type")),
            axis_ref=_plane_ref_from_dict(data["axis_ref"]) if data.get("axis_ref") else None,
            radius=data.get("radius"),
            end_radius=data.get("end_radius"),
            segments=[HelixSegment(pitch=seg["pitch"], turns=seg["turns"]) for seg in data.get("segments", [])],
            pitch_points=[HelixPitchPoint(at=p["at"], pitch=p["pitch"]) for p in data.get("pitch_points", [])],
            right_handed=data.get("right_handed", True),
            sketch_feature_id_a=data.get("sketch_feature_id_a"),
            profile_refs_a=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs_a", [])],
            sketch_feature_id_b=data.get("sketch_feature_id_b"),
            profile_refs_b=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs_b", [])],
        )
    if feature_type == "sketch_3d":
        return _sketch_3d_from_dict(data)
    if feature_type == "fill_surface":
        return FillSurfaceFeature(
            id=feature_id,
            boundary_refs=[_sketch_or_edge_ref_from_dict(r) for r in data.get("boundary_refs", [])],
        )
    if feature_type == "fillet":
        return FilletFeature(
            id=feature_id,
            edge_refs=[_subshape_ref_from_dict(r) for r in data.get("edge_refs", [])],
            radius=data.get("radius", 0.0),
        )
    if feature_type == "chamfer":
        return ChamferFeature(
            id=feature_id,
            edge_refs=[_subshape_ref_from_dict(r) for r in data.get("edge_refs", [])],
            distance=data.get("distance", 0.0),
            edge_options={
                int(i): _chamfer_edge_options_from_dict(opts) for i, opts in data.get("edge_options", {}).items()
            },
        )
    if feature_type == "revolve":
        return RevolveFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            axis=_axis_ref_from_dict(_require(data, "axis")),
            angle=_require(data, "angle"),
            mode=RevolveMode(_require(data, "mode")),
            target_body_ids=list(data.get("target_body_ids", [])),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
            thickness=data.get("thickness"),
            thickness_direction=ThicknessDirection(data.get("thickness_direction", ThicknessDirection.OUTWARD.value)),
        )
    if feature_type == "sweep":
        return SweepFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            path_refs=[_sketch_or_edge_ref_from_dict(r) for r in data.get("path_refs", [])],
            mode=SweepMode(_require(data, "mode")),
            target_body_ids=list(data.get("target_body_ids", [])),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in data.get("profile_refs", [])],
            thickness=data.get("thickness"),
            thickness_direction=ThicknessDirection(data.get("thickness_direction", ThicknessDirection.OUTWARD.value)),
        )
    if feature_type == "import":
        try:
            source_data = base64.b64decode(_require(data, "source_data_base64"), validate=True)
        except (ValueError, TypeError) as exc:
            raise NativeFormatError(f"Malformed import feature source_data_base64: {exc}") from exc
        return ImportFeature(
            id=feature_id,
            source_format=ImportSourceFormat(_require(data, "source_format")),
            source_data=source_data,
        )
    if feature_type == "mirror":
        return MirrorFeature(
            id=feature_id,
            source_body_ids=list(data.get("source_body_ids", [])),
            mirror_plane=_plane_ref_from_dict(_require(data, "mirror_plane")),
            source_feature_ids=list(data.get("source_feature_ids", [])),
            # `merge` (Phase 5) defaults to KEEP_SEPARATE for any Mirror
            # persisted before this field existed (Phase 1-4).
            merge=MergeMode(data.get("merge", MergeMode.KEEP_SEPARATE.value)),
            # `tool_feature_id` (Phase 8) defaults to None for any Mirror
            # persisted before this field existed.
            tool_feature_id=data.get("tool_feature_id"),
            extra_tool_feature_ids=list(data.get("extra_tool_feature_ids", [])),
        )
    if feature_type == "merge":
        return MergeFeature(
            id=feature_id,
            body_ids=list(data.get("body_ids", [])),
        )
    if feature_type == "boolean":
        return BooleanFeature(
            id=feature_id,
            operation=BooleanOperation(_require(data, "operation")),
            target_body_ids=list(data.get("target_body_ids", [])),
            tool_body_ids=list(data.get("tool_body_ids", [])),
            consume_tool_bodies=data.get("consume_tool_bodies", True),
        )
    if feature_type == "delete_body":
        return DeleteBodyFeature(
            id=feature_id,
            body_ids=list(data.get("body_ids", [])),
        )
    if feature_type == "scale_body":
        return ScaleBodyFeature(
            id=feature_id,
            body_id=_require(data, "body_id"),
            factor=data.get("factor", 1.0),
        )
    if feature_type == "move_body":
        raw_delta = data.get("delta", [0.0, 0.0, 0.0])
        return MoveBodyFeature(
            id=feature_id,
            body_id=_require(data, "body_id"),
            delta=(raw_delta[0], raw_delta[1], raw_delta[2]),
            rotation_axis=_axis_ref_from_dict(data["rotation_axis"])
            if data.get("rotation_axis")
            else None,
            rotation_angle_degrees=data.get("rotation_angle_degrees", 0.0),
            make_copy=data.get("make_copy", False),
        )
    if feature_type == "delete_face":
        return DeleteFaceFeature(
            id=feature_id,
            face_refs=[_subshape_ref_from_dict(r) for r in data.get("face_refs", [])],
        )
    if feature_type == "shell":
        return ShellFeature(
            id=feature_id,
            body_id=_require(data, "body_id"),
            faces_to_remove=[_subshape_ref_from_dict(r) for r in data.get("faces_to_remove", [])],
            thickness=data.get("thickness", 0.0),
            thickness_direction=ThicknessDirection(data.get("thickness_direction", ThicknessDirection.OUTWARD.value)),
        )
    if feature_type == "move_face":
        raw_delta = data.get("delta")
        return MoveFaceFeature(
            id=feature_id,
            face_refs=[_subshape_ref_from_dict(r) for r in data.get("face_refs", [])],
            offset_distance=data.get("offset_distance"),
            delta=(raw_delta[0], raw_delta[1], raw_delta[2]) if raw_delta is not None else None,
            direction_ref=_axis_ref_from_dict(data["direction_ref"])
            if data.get("direction_ref")
            else None,
            direction_distance=data.get("direction_distance"),
        )
    if feature_type == "split":
        return SplitFeature(
            id=feature_id,
            target_body_id=_require(data, "target_body_id"),
            tool=_split_tool_ref_from_dict(_require(data, "tool")),
        )
    if feature_type == "pattern":
        return PatternFeature(
            id=feature_id,
            source_body_ids=list(data.get("source_body_ids", [])),
            # `source_feature_ids` (Phase 6) defaults to empty for any
            # Pattern persisted before this field existed (Phase 2-5).
            source_feature_ids=list(data.get("source_feature_ids", [])),
            # `pattern_type` (Phase 4) defaults to RECTANGULAR for any
            # Pattern persisted before this field existed (Phase 2) - see
            # `PatternType`'s own docstring.
            pattern_type=PatternType(data.get("pattern_type", PatternType.RECTANGULAR.value)),
            direction_1=_axis_ref_from_dict(data["direction_1"])
            if data.get("direction_1")
            else None,
            count_1=data.get("count_1", 1),
            spacing_1=data.get("spacing_1", 0.0),
            reverse_1=data.get("reverse_1", False),
            direction_2=_axis_ref_from_dict(data["direction_2"])
            if data.get("direction_2")
            else None,
            count_2=data.get("count_2", 1),
            spacing_2=data.get("spacing_2", 0.0),
            reverse_2=data.get("reverse_2", False),
            axis=_axis_ref_from_dict(data["axis"]) if data.get("axis") else None,
            count_angular=data.get("count_angular", 1),
            angle_total=data.get("angle_total", 360.0),
            reverse_angular=data.get("reverse_angular", False),
            # `orientation_mode` defaults to ROTATE_WITH_PATTERN (the only
            # behavior that existed before this field) for older files.
            orientation_mode=PatternOrientationMode(
                data.get("orientation_mode", PatternOrientationMode.ROTATE_WITH_PATTERN.value)
            ),
            # `skip_indices` (Phase 3) defaults to empty for any Pattern
            # persisted before this field existed (Phase 2/4).
            skip_indices=list(data.get("skip_indices", [])),
            # `merge` (Phase 5) defaults to KEEP_SEPARATE for any Pattern
            # persisted before this field existed (Phase 2-4).
            merge=MergeMode(data.get("merge", MergeMode.KEEP_SEPARATE.value)),
            # `tool_feature_id` (Phase 8) defaults to None for any Pattern
            # persisted before this field existed.
            tool_feature_id=data.get("tool_feature_id"),
            extra_tool_feature_ids=list(data.get("extra_tool_feature_ids", [])),
        )
    if feature_type == "gear":
        return GearFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            gear_type=GearType(_require(data, "gear_type")),
            is_internal=_require(data, "is_internal"),
            module=_require(data, "module"),
            tooth_count=_require(data, "tooth_count"),
            face_width=_require(data, "face_width"),
            pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
            profile_shift=data.get("profile_shift", 0.0),
            backlash=data.get("backlash", 0.0),
            root_fillet_radius=data.get("root_fillet_radius", 0.0),
            outer_diameter=data.get("outer_diameter"),
            target_body_ids=list(data.get("target_body_ids", [])),
            # Workstream 4a: default 0.0/False for any GearFeature persisted
            # before these two fields existed - byte-identical straight-tooth
            # behaviour, per that field's own docstring.
            helix_angle_degrees=data.get("helix_angle_degrees", 0.0),
            herringbone=data.get("herringbone", False),
            points_per_flank=data.get("points_per_flank", 12),
            bore_diameter=data.get("bore_diameter", 0.0),
        )
    if feature_type == "rack":
        return RackFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            rack_type=RackType(_require(data, "rack_type")),
            module=_require(data, "module"),
            tooth_count=_require(data, "tooth_count"),
            face_width=_require(data, "face_width"),
            pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
            backlash=data.get("backlash", 0.0),
            backing_height=data.get("backing_height"),
            target_body_ids=list(data.get("target_body_ids", [])),
        )
    if feature_type == "spring":
        return SpringFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            mean_diameter=_require(data, "mean_diameter"),
            wire_diameter=_require(data, "wire_diameter"),
            free_length=_require(data, "free_length"),
            active_coils=_require(data, "active_coils"),
            start_end=SpringEnd(data.get("start_end", SpringEnd.CLOSED_GROUND.value)),
            finish_end=SpringEnd(data.get("finish_end", SpringEnd.CLOSED_GROUND.value)),
            right_handed=data.get("right_handed", True),
        )
    if feature_type == "fabrication":
        try:
            return FabricationFeature(id=feature_id, state=state_from_dict(_require(data, "state"), _sketch_or_edge_ref_from_dict))
        except InvalidState as error:
            raise NativeFormatError(f"A fabrication that cannot be read: {error}") from None
    if feature_type == "wrap":
        return WrapFeature(
            id=feature_id,
            sketch_feature_id=_require(data, "sketch_feature_id"),
            profile_refs=[_sketch_entity_ref_from_dict(r) for r in _require(data, "profile_refs")],
            face_ref=_subshape_ref_from_dict(_require(data, "face_ref")),
            output=WrapOutput(_require(data, "output")),
            height=_require(data, "height"),
            other_side=_require(data, "other_side"),
            turn_degrees=_require(data, "turn_degrees"),
            mirrored=_require(data, "mirrored"),
        )
    if feature_type == "bevel_gear":
        return BevelGearFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            bevel_type=BevelGearType(_require(data, "bevel_type")),
            module=_require(data, "module"),
            tooth_count=_require(data, "tooth_count"),
            face_width=_require(data, "face_width"),
            pitch_cone_angle_degrees=_require(data, "pitch_cone_angle_degrees"),
            pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
            backlash=data.get("backlash", 0.0),
            profile_shift=data.get("profile_shift", 0.0),
            target_body_ids=list(data.get("target_body_ids", [])),
            points_per_flank=data.get("points_per_flank", 12),
            spiral_angle_degrees=data.get("spiral_angle_degrees", 0.0),
            spiral_hand=SpiralBevelHand(data.get("spiral_hand", "right")),
            bore_diameter=data.get("bore_diameter", 0.0),
        )
    if feature_type == "bevel_pair":
        return BevelPairFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            module=_require(data, "module"),
            member_1=_bevel_pair_member_from_dict(_require(data, "member_1")),
            member_2=_bevel_pair_member_from_dict(_require(data, "member_2")),
            face_width=_require(data, "face_width"),
            pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
            shaft_angle_degrees=data.get("shaft_angle_degrees", 90.0),
            backlash=data.get("backlash", 0.0),
            points_per_flank=data.get("points_per_flank", 12),
            spiral_angle_degrees=data.get("spiral_angle_degrees", 0.0),
        )
    if feature_type == "loft":
        return LoftFeature(
            id=feature_id,
            sections=[_loft_section_from_dict(s) for s in data.get("sections", [])],
            mode=LoftMode(_require(data, "mode")),
            ruled=data.get("ruled", False),
            target_body_ids=list(data.get("target_body_ids", [])),
            thickness=data.get("thickness"),
            thin_from_closed_profile=data.get("thin_from_closed_profile", False),
            guide_curves=[[_sketch_or_edge_ref_from_dict(r) for r in guide] for guide in data.get("guide_curves", [])],
        )
    if feature_type == "gear_chain":
        return GearChainFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            groups=[_gear_group_from_dict(g) for g in data.get("groups", [])],
            stages=[_gear_chain_stage_from_dict(s) for s in data.get("stages", [])],
            start_direction_degrees=data.get("start_direction_degrees", 0.0),
            print_clearance_margin=data.get("print_clearance_margin", 0.2),
        )
    if feature_type == "planetary_gear":
        return PlanetaryGearFeature(
            id=feature_id,
            plane_ref=_plane_ref_from_dict(_require(data, "plane_ref")),
            module=_require(data, "module"),
            sun_tooth_count=_require(data, "sun_tooth_count"),
            ring_tooth_count=_require(data, "ring_tooth_count"),
            planet_count=_require(data, "planet_count"),
            face_width=_require(data, "face_width"),
            ring_outer_diameter=_require(data, "ring_outer_diameter"),
            pressure_angle_degrees=data.get("pressure_angle_degrees", 20.0),
        )
    raise NativeFormatError(f"Unknown native feature type: {feature_type!r}")


# --- Part / Document ---------------------------------------------------------


def _material_assignment_to_dict(assignment: MaterialAssignment) -> dict:
    return {
        "material_id": assignment.material_id,
        "name": assignment.name,
        "density_g_cm3": assignment.density_g_cm3,
    }


def _material_assignment_from_dict(data: dict) -> MaterialAssignment:
    return MaterialAssignment(
        material_id=_require(data, "material_id"),
        name=_require(data, "name"),
        density_g_cm3=_require(data, "density_g_cm3"),
    )


def _rigid_transform_to_dict(transform: RigidTransform) -> dict:
    return {
        "translation": list(transform.translation),
        "rotation_axis": list(transform.rotation_axis),
        "rotation_angle_degrees": transform.rotation_angle_degrees,
    }


def _rigid_transform_from_dict(data: dict | None) -> RigidTransform:
    if not data:
        return RigidTransform()
    translation = data.get("translation", [0.0, 0.0, 0.0])
    rotation_axis = data.get("rotation_axis", [0.0, 0.0, 1.0])
    return RigidTransform(
        translation=(translation[0], translation[1], translation[2]),
        rotation_axis=(rotation_axis[0], rotation_axis[1], rotation_axis[2]),
        rotation_angle_degrees=data.get("rotation_angle_degrees", 0.0),
    )


def _occurrence_to_dict(occurrence: Occurrence) -> dict:
    """`part_id` round-trips as `"resolved_part_id"` - see `Occurrence`'s
    own docstring for the full mechanism: `import_native` only trusts this
    when it actually matches another Part's `id` present in the *same*
    import payload (validated in a second pass after every Part in that
    payload has been built - see `import_native`'s own `_resolve_
    occurrence_part_ids`), so a single-file save's Occurrences (whose
    targets necessarily live in other files, not in that solo payload)
    naturally lose it again on any later standalone reimport, exactly as
    intended - `external_ref` remains the only identity portable across a
    single-file save/reload."""
    return {
        "id": occurrence.id,
        "external_ref": occurrence.external_ref,
        "resolved_part_id": occurrence.part_id,
        "name_override": occurrence.name_override,
        "transform": _rigid_transform_to_dict(occurrence.transform),
        "suppressed": occurrence.suppressed,
        "hidden": occurrence.hidden,
        "fixed": occurrence.fixed,
        # Bug report (assembly testing): purely additive, same `.get(key,
        # default)` evolutionary-field convention every other field here
        # already uses - a file saved before this existed simply lacks the
        # key and imports as `None` (no colour override), matching every
        # pre-existing Occurrence's actual unset state exactly.
        "color": occurrence.color,
        # Finding moved files (`docs/moved-files-scope.md` F1): the placed file's root Part id, written only when known,
        # so a reference that was never resolved writes nothing new.
        **({"ref_part_id": occurrence.placed_part_id} if occurrence.placed_part_id else {}),
    }


def _occurrence_from_dict(data: dict) -> Occurrence:
    """`part_id` is read tentatively from `"resolved_part_id"` here - not
    yet validated, since at this point not every Part in the payload has
    necessarily been built yet. `import_native` validates it afterward
    (`_resolve_occurrence_part_ids`), clearing it back to `None` unless it
    actually names another Part present in this same payload.

    `ref_part_id` is kept whether or not the target is in the payload (the
    point of it, `docs/moved-files-scope.md`). A file saved before it existed
    seeds it from the stored `resolved_part_id`, before that is checked: the
    id the target had when the file was last saved."""
    ref_part_id = data.get("ref_part_id")
    if ref_part_id is None:
        ref_part_id = data.get("resolved_part_id")
    if ref_part_id is not None and not isinstance(ref_part_id, str):
        raise NativeFormatError(f"Occurrence {data.get('id')!r}: ref_part_id must be a string")
    resolved = data.get("resolved_part_id")
    if resolved is not None and not isinstance(resolved, str):
        # (an unhashable value would otherwise reach the `in document.parts` check and raise a TypeError: a 500)
        raise NativeFormatError(f"Occurrence {data.get('id')!r}: resolved_part_id must be a string")
    return Occurrence(
        id=_require(data, "id"),
        part_id=data.get("resolved_part_id"),
        external_ref=data.get("external_ref"),
        name_override=data.get("name_override"),
        transform=_rigid_transform_from_dict(data.get("transform")),
        suppressed=data.get("suppressed", False),
        hidden=data.get("hidden", False),
        fixed=data.get("fixed", False),
        color=data.get("color"),
        ref_part_id=ref_part_id or None,
    )


def _mate_entity_ref_to_dict(ref: MateEntityRef) -> dict:
    return {
        "occurrence_id": ref.occurrence_id,
        "subshape_ref": _subshape_ref_to_dict(ref.subshape_ref) if ref.subshape_ref else None,
        "plane_ref": _plane_ref_to_dict(ref.plane_ref) if ref.plane_ref else None,
        "point_ref": _point_ref_to_dict(ref.point_ref) if ref.point_ref else None,
        "axis_ref": _axis_ref_to_dict(ref.axis_ref) if ref.axis_ref else None,
        # Only written when set, so files without a Width reference are byte-identical to before.
        **(
            {
                "midplane": {
                    "a": _plane_ref_to_dict(ref.midplane.a),
                    "b": _plane_ref_to_dict(ref.midplane.b),
                    "b_occurrence_id": ref.midplane.b_occurrence_id,
                }
            }
            if ref.midplane
            else {}
        ),
    }


def _mate_entity_ref_from_dict(data: dict) -> MateEntityRef:
    return MateEntityRef(
        occurrence_id=_require(data, "occurrence_id"),
        subshape_ref=_subshape_ref_from_dict(data["subshape_ref"]) if data.get("subshape_ref") else None,
        plane_ref=_plane_ref_from_dict(data["plane_ref"]) if data.get("plane_ref") else None,
        point_ref=_point_ref_from_dict(data["point_ref"]) if data.get("point_ref") else None,
        axis_ref=_axis_ref_from_dict(data["axis_ref"]) if data.get("axis_ref") else None,
        midplane=MidplaneRef(
            a=_plane_ref_from_dict(data["midplane"]["a"]),
            b=_plane_ref_from_dict(data["midplane"]["b"]),
            b_occurrence_id=data["midplane"].get("b_occurrence_id"),
        )
        if data.get("midplane")
        else None,
    )


def _mate_to_dict(mate: Mate) -> dict:
    out = _mate_base_dict(mate)
    if mate.type in LIMIT_TYPES:
        # only a limit mate carries the keys: every other mate (and so every file without limits) is written exactly as before
        out["limit_min"] = mate.limit_min
        out["limit_max"] = mate.limit_max
    return out


def _mate_base_dict(mate: Mate) -> dict:
    return {
        "id": mate.id,
        "type": mate.type.value,
        "references": [_mate_entity_ref_to_dict(ref) for ref in mate.references],
        "value": mate.value,
        "flipped": mate.flipped,
        "suppressed": mate.suppressed,
        "allow_rotation": mate.allow_rotation,
        # The branch the mate stands for (`Mate.alignment` / `Mate.secondary_flip`, null = Closest). `flipped` above is
        # their deprecated single-flag form: both are written so an older reader still sees a coherent mate.
        "alignment": mate.alignment,
        "secondary_flip": mate.secondary_flip,
        "branch_source": mate.branch_source,
    }


def _mate_from_dict(data: dict) -> Mate:
    mate_type = MateType(_require(data, "type"))
    value = data.get("value")
    flipped = data.get("flipped", False)
    # Evolutionary fields, the usual `.get` convention: a file saved before they existed lacks the keys, which reads as
    # "Closest" - resolved from the stored pose at the first solve, which reproduces the stored placement exactly (a stored
    # pose already sits on one branch). Two legacy meanings are carried over here instead, because they were never a pose
    # question: an ANGLE's `flipped` WAS its supplement, and a DISTANCE's sign never meant anything (the old residual used
    # the square) - a negative value is its length, and its side is Closest.
    alignment = data.get("alignment")
    secondary_flip = data.get("secondary_flip")
    if "secondary_flip" not in data and mate_type == MateType.ANGLE:
        secondary_flip = bool(flipped)
    if mate_type == MateType.DISTANCE and value is not None and value < 0:
        value = abs(value)
    return Mate(
        id=_require(data, "id"),
        type=mate_type,
        references=[_mate_entity_ref_from_dict(ref) for ref in data.get("references", [])],
        value=value,
        flipped=flipped,
        suppressed=data.get("suppressed", False),
        alignment=alignment,
        secondary_flip=secondary_flip,
        # Who chose the branch; a file that predates the key reads as "auto" (offered for an automatic change, with confirmation).
        branch_source=data.get("branch_source", "auto"),
        # Test report item 4: purely additive, same `.get(key, default)`
        # evolutionary-field convention every other Mate field already uses -
        # a file saved before this existed simply lacks the key and imports
        # as `True` (free spin), matching the dataclass field's own default
        # and every pre-existing Mate's actual solved behavior exactly.
        allow_rotation=data.get("allow_rotation", True),
        limit_min=data.get("limit_min"),
        limit_max=data.get("limit_max"),
    )


def _component_pattern_axis_to_dict(axis: ComponentPatternAxis | None) -> dict | None:
    if axis is None:
        return None
    return {"origin": list(axis.origin), "direction": list(axis.direction)}


def _component_pattern_axis_from_dict(data: dict | None) -> ComponentPatternAxis | None:
    if not data:
        return None
    origin = data.get("origin", [0.0, 0.0, 0.0])
    direction = data.get("direction", [0.0, 0.0, 1.0])
    return ComponentPatternAxis(origin=(origin[0], origin[1], origin[2]), direction=(direction[0], direction[1], direction[2]))


def _component_pattern_to_dict(pattern: ComponentPattern) -> dict:
    return {
        "id": pattern.id,
        "source_occurrence_ids": list(pattern.source_occurrence_ids),
        "pattern_type": pattern.pattern_type.value,
        "direction": list(pattern.direction),
        "count": pattern.count,
        "spacing": pattern.spacing,
        "reverse": pattern.reverse,
        # Bug report (assembly testing): the optional second direction -
        # see `ComponentPattern`'s own doc comment on these four fields.
        "direction_2": list(pattern.direction_2),
        "count_2": pattern.count_2,
        "spacing_2": pattern.spacing_2,
        "reverse_2": pattern.reverse_2,
        "axis": _component_pattern_axis_to_dict(pattern.axis),
        "count_angular": pattern.count_angular,
        "angle_total": pattern.angle_total,
        "reverse_angular": pattern.reverse_angular,
        "skip_indices": list(pattern.skip_indices),
        "orient_with_rotation": pattern.orient_with_rotation,
        "suppressed": pattern.suppressed,
    }


def _component_pattern_from_dict(data: dict) -> ComponentPattern:
    direction = data.get("direction", [1.0, 0.0, 0.0])
    direction_2 = data.get("direction_2", [0.0, 1.0, 0.0])
    return ComponentPattern(
        id=_require(data, "id"),
        source_occurrence_ids=list(data.get("source_occurrence_ids", [])),
        pattern_type=ComponentPatternType(data.get("pattern_type", ComponentPatternType.LINEAR.value)),
        direction=(direction[0], direction[1], direction[2]),
        count=data.get("count", 1),
        spacing=data.get("spacing", 0.0),
        reverse=data.get("reverse", False),
        # Bug report (assembly testing): purely additive, same `.get(key,
        # default)` evolutionary-field convention every other field here
        # already uses - a file saved before this existed simply lacks the
        # keys and imports with `count_2 == 1` (inert), matching every
        # pre-existing pattern's actual single-direction behavior exactly.
        direction_2=(direction_2[0], direction_2[1], direction_2[2]),
        count_2=data.get("count_2", 1),
        spacing_2=data.get("spacing_2", 0.0),
        reverse_2=data.get("reverse_2", False),
        axis=_component_pattern_axis_from_dict(data.get("axis")),
        count_angular=data.get("count_angular", 1),
        angle_total=data.get("angle_total", 360.0),
        reverse_angular=data.get("reverse_angular", False),
        skip_indices=list(data.get("skip_indices", [])),
        orient_with_rotation=data.get("orient_with_rotation", True),
        suppressed=data.get("suppressed", False),
    )


def _part_to_dict(part: Part) -> dict:
    data = {
        "id": part.id,
        "name": part.name,
        "features": [_feature_to_dict(f) for f in part.features],
        # Part Properties (MBD metadata) - see `Part`'s own docstring for
        # why `remarks`/`supplier`/`supplier_part_number` live here too even
        # though STEP export never writes them.
        "part_number": part.part_number,
        "description": part.description,
        "revision": part.revision,
        "remarks": part.remarks,
        "supplier": part.supplier,
        "supplier_part_number": part.supplier_part_number,
        "default_material": (
            _material_assignment_to_dict(part.default_material) if part.default_material is not None else None
        ),
        "body_material_assignments": {
            body_id: _material_assignment_to_dict(assignment)
            for body_id, assignment in part.body_material_assignments.items()
        },
        # Assembly support (`docs/assembly-scope.md`): a Part's own
        # occurrences/mates, coexisting with `features` above rather than
        # living on a separate node type - see `Part`'s own docstring.
        # Purely additive: absent on any file saved before assembly
        # support existed, defaulting to empty lists below, no
        # SCHEMA_VERSION bump needed for that (see this module's own
        # `SCHEMA_VERSION` comment).
        "occurrences": [_occurrence_to_dict(o) for o in part.occurrences],
        "mates": [_mate_to_dict(m) for m in part.mates],
        # Phase 7 (`docs/assembly-scope.md` §3 item 7): purely additive, same
        # `.get(key, [])` fallback convention as `occurrences`/`mates` above -
        # a file saved before Phase 7 existed simply lacks this key.
        "component_patterns": [_component_pattern_to_dict(p) for p in part.component_patterns],
    }
    # The Appearance tool (`docs/appearance-tool-scope.md` section 5): written only when set, so a file without any
    # appearance stays byte-identical (no SCHEMA_VERSION bump, the `component_patterns` precedent).
    if part.appearance is not None:
        data["appearance"] = part.appearance.to_dict()
    if part.body_appearances:
        data["body_appearances"] = {body_id: a.to_dict() for body_id, a in part.body_appearances.items()}
    if part.face_appearances:
        data["face_appearances"] = [
            {"face": _subshape_ref_to_dict(entry.face), "appearance": entry.appearance.to_dict()}
            for entry in part.face_appearances
        ]
    if part.appearance_overrides:
        data["appearance_overrides"] = [_appearance_override_to_dict(o) for o in part.appearance_overrides]
    # Scenes (`docs/scenes-scope.md` section 4): written only when there is one, so files without scenes stay byte-identical.
    if part.scenes:
        data["scenes"] = [_scene_to_dict(scene) for scene in part.scenes]
    # Hide / Show (`docs/touch-viewport-ux-plan.md` section 6.1): likewise only when there is something hidden.
    if part.hidden_feature_ids:
        data["hidden_feature_ids"] = sorted(part.hidden_feature_ids)
    if part.hidden_body_ids:
        data["hidden_body_ids"] = sorted(part.hidden_body_ids)
    # User folders (`docs/assembly-tree/spec.md` section 15): likewise only when there is one, so an older file and an older
    # client see nothing new.
    if part.tree_folders:
        data["tree_folders"] = [
            {"id": f.id, "name": f.name, "occurrence_ids": list(f.occurrence_ids)} for f in part.tree_folders
        ]
    if part.hidden_origin_items:
        # The hidden Origin items (`docs/origin-scope.md` section 4.4), in `ORIGIN_ITEM_IDS` order, only when there is one.
        data["hidden_origin_items"] = [item for item in ORIGIN_ITEM_IDS if item in part.hidden_origin_items]
    return data


def _scene_override_to_dict(override: SceneOverride) -> dict:
    data: dict = {"path": override.path}
    if override.body_id is not None:
        data["body_id"] = override.body_id
    if override.face is not None:
        data["face"] = _subshape_ref_to_dict(override.face)
    if override.transform is not None:
        data["transform"] = _rigid_transform_to_dict(override.transform)
    if override.hidden is not None:
        data["hidden"] = override.hidden
    if override.appearance is not None:
        data["appearance"] = override.appearance.to_dict()
    return data


def _scene_to_dict(scene: Scene) -> dict:
    data: dict = {"id": scene.id, "name": scene.name, "overrides": [_scene_override_to_dict(o) for o in scene.overrides]}
    if scene.section_planes:
        data["section_planes"] = [dict(p) for p in scene.section_planes]
    if scene.viewpoint is not None:
        data["viewpoint"] = {"eye": list(scene.viewpoint.eye), "target": list(scene.viewpoint.target), "up": list(scene.viewpoint.up)}
    return data


def _scene_from_dict(data: dict) -> Scene:
    overrides = []
    for o in data.get("overrides") or []:
        overrides.append(
            SceneOverride(
                path=o.get("path") or "",
                transform=_rigid_transform_from_dict(o["transform"]) if o.get("transform") is not None else None,
                hidden=o.get("hidden"),
                appearance=_appearance_from_dict(o["appearance"]) if o.get("appearance") is not None else None,
                body_id=o.get("body_id"),
                face=_subshape_ref_from_dict(o["face"]) if o.get("face") else None,
            )
        )
    viewpoint = data.get("viewpoint")
    return Scene(
        id=_require(data, "id"),
        name=_require(data, "name"),
        overrides=overrides,
        section_planes=list(data.get("section_planes") or []),
        viewpoint=SceneViewpoint(
            eye=tuple(viewpoint["eye"]), target=tuple(viewpoint["target"]), up=tuple(viewpoint.get("up", (0.0, 1.0, 0.0)))
        ) if viewpoint else None,
    )


def _appearance_override_to_dict(override: AppearanceOverride) -> dict:
    data: dict = {"path": override.path}
    for key in ("scope", "pattern_id", "part_id", "body_id"):
        if getattr(override, key) is not None:
            data[key] = getattr(override, key)
    if override.face is not None:
        data["face"] = _subshape_ref_to_dict(override.face)
    data["appearance"] = override.appearance.to_dict()
    return data


def _appearance_from_dict(data: dict) -> Appearance:
    errors = appearance_errors(data)
    if errors:
        raise NativeFormatError(f"Invalid appearance: {'; '.join(errors)}")
    return Appearance.from_dict(data)


def _appearance_override_from_dict(data: dict) -> AppearanceOverride:
    scope = data.get("scope")
    if scope is not None and scope not in APPEARANCE_SCOPES:
        raise NativeFormatError(f"Unknown appearance override scope: {scope!r}")
    return AppearanceOverride(
        appearance=_appearance_from_dict(_require(data, "appearance")),
        path=data.get("path") or "",
        body_id=data.get("body_id"),
        face=_subshape_ref_from_dict(data["face"]) if data.get("face") else None,
        scope=scope,
        pattern_id=data.get("pattern_id"),
        part_id=data.get("part_id"),
    )


# User folder names (spec section 15): trimmed, 1 to 80 code points; the calls refuse others, a load mends them (D1-5).
TREE_FOLDER_NAME_MAX = 80
TREE_FOLDER_DEFAULT_NAME = "Folder"


def _tree_folders_from_dict(entries: list, part: Part) -> list[TreeFolder]:
    """`tree_folders` (spec section 15) as written. Kept forgiving, like the rest of a hand-editable file: an entry without an id is
    skipped, and a member id that is not one of the Part's occurrences, or is already in an earlier folder, is dropped, so the
    stored rule (an occurrence of this Part, in at most one folder) holds after a load. A folder whose id an earlier one has is skipped;
    a member list that is not a list, or a member that is not a string, is read as nothing. An id holding `#` or `/` (a row key is
    built from it, spec 8) gets a new one; a name is trimmed and cut to 80 code points, and a blank one reads "Folder" (D1-5)."""
    placed = {o.id for o in part.occurrences}
    taken: set[str] = set()
    folders: list[TreeFolder] = []
    ids: set[str] = set()
    for entry in entries if isinstance(entries, list) else []:
        if not isinstance(entry, dict) or not isinstance(entry.get("id"), str) or entry["id"] == "" or entry["id"] in ids:
            continue  # no id, or one an earlier folder has (two rows would share a key): skipped
        ids.add(entry["id"])
        folder_id = entry["id"] if "#" not in entry["id"] and "/" not in entry["id"] else str(uuid.uuid4())
        members = []
        listed = entry.get("occurrence_ids")
        for occurrence_id in listed if isinstance(listed, list) else []:
            if isinstance(occurrence_id, str) and occurrence_id in placed and occurrence_id not in taken:
                taken.add(occurrence_id)
                members.append(occurrence_id)
        name = entry["name"].strip()[:TREE_FOLDER_NAME_MAX].strip() if isinstance(entry.get("name"), str) else ""
        folders.append(TreeFolder(id=folder_id, name=name or TREE_FOLDER_DEFAULT_NAME, occurrence_ids=members))
    return folders


# --- One Part's assembly state, for the occurrence move's undo (`docs/assembly-tree/spec.md` section 16) ---------------------

def assembly_state_to_dict(part: Part) -> dict:
    """What an occurrence move can change in one Part, in this file's own shapes: its occurrences (ids, order, transforms), its mates,
    its user folders, its appearance overrides and its scenes. JSON-serialisable; the move's undo snapshot carries it back."""
    return {
        "occurrences": [_occurrence_to_dict(o) for o in part.occurrences],
        "mates": [_mate_to_dict(m) for m in part.mates],
        "tree_folders": [{"id": f.id, "name": f.name, "occurrence_ids": list(f.occurrence_ids)} for f in part.tree_folders],
        "appearance_overrides": [_appearance_override_to_dict(o) for o in part.appearance_overrides],
        "scenes": [_scene_to_dict(scene) for scene in part.scenes],
    }


@dataclasses.dataclass
class AssemblyState:
    occurrences: list[Occurrence]
    mates: list[Mate]
    tree_folders: list[TreeFolder]
    appearance_overrides: list[AppearanceOverride]
    scenes: list[Scene]


def assembly_state_from_dict(data: dict, part: Part, known_part_ids: set[str]) -> AssemblyState:
    """`assembly_state_to_dict`'s inverse, read for `part` (nothing is assigned: the caller commits every Part at once). An
    occurrence's `resolved_part_id` is kept only when it names a Part of `known_part_ids` (the import's rule). Raises
    `NativeFormatError` for a shape this file format would refuse."""
    if not isinstance(data, dict):
        raise NativeFormatError("an assembly state must be an object")
    try:
        occurrences = [_occurrence_from_dict(o) for o in data.get("occurrences") or []]
        for occurrence in occurrences:
            if occurrence.part_id is not None and occurrence.part_id not in known_part_ids:
                occurrence.part_id = None
        mates = [_mate_from_dict(m) for m in data.get("mates") or []]
        scratch = dataclasses.replace(part, occurrences=occurrences)
        entries = data.get("tree_folders") or []
        folders = _tree_folders_from_dict(entries, scratch)
        if len(folders) != len(entries) or [f.id for f in folders] != [e.get("id") for e in entries]:
            raise NativeFormatError("tree_folders do not read back as written")
        overrides = [_appearance_override_from_dict(o) for o in data.get("appearance_overrides") or []]
        scenes = [_scene_from_dict(sc) for sc in data.get("scenes") or []]
        for item in (*occurrences, *mates, *folders, *overrides, *scenes):
            _coerce_ints(item)
    except NativeFormatError:
        raise
    except (KeyError, TypeError, AttributeError, ValueError) as error:
        raise NativeFormatError(f"assembly state: {error!r}") from None
    return AssemblyState(occurrences, mates, folders, overrides, scenes)


_INT_FIELDS: dict[type, tuple[str, ...]] = {}


def _whole_int(value, name: str) -> int:
    """`int(value)` that refuses a non-whole number rather than cutting it (`3.5` is not face 3; `3.0` is, from a float-only client)."""
    if isinstance(value, float) and not value.is_integer():
        raise NativeFormatError(f"{name} must be a whole number, not {value!r}")
    return int(value)


def _int_fields(cls: type) -> tuple[str, ...]:
    """The fields of a dataclass typed `int` or `int | None`."""
    if cls not in _INT_FIELDS:
        import typing

        hints = typing.get_type_hints(cls)
        _INT_FIELDS[cls] = tuple(
            name for name, hint in hints.items() if hint is int or (typing.get_origin(hint) in (typing.Union, types.UnionType) and set(typing.get_args(hint)) == {int, type(None)})
        )
    return _INT_FIELDS[cls]


def _coerce_ints(value) -> None:
    """A snapshot that went through a client which reads every JSON number as a float (GDScript) comes back with `3.0` where the file
    has `3` (a face index): put an integral float back in an `int` field, refuse any other (manager review of D2+D3, item 3)."""
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        for name in _int_fields(type(value)):
            field_value = getattr(value, name)
            if isinstance(field_value, float):
                if not field_value.is_integer():
                    raise NativeFormatError(f"{type(value).__name__}.{name} must be a whole number, not {field_value!r}")
                object.__setattr__(value, name, int(field_value))  # (some of these dataclasses are frozen)
        for f in dataclasses.fields(value):
            _coerce_ints(getattr(value, f.name))
    elif isinstance(value, (list, tuple)):
        for item in value:
            _coerce_ints(item)
    elif isinstance(value, dict):
        for item in value.values():
            _coerce_ints(item)


def _part_from_dict(data: dict) -> Part:
    part = Part(id=_require(data, "id"), name=_require(data, "name"))
    part.features = [_feature_from_dict(f) for f in data.get("features", [])]
    part.part_number = data.get("part_number")
    part.description = data.get("description")
    part.revision = data.get("revision")
    part.remarks = data.get("remarks")
    part.supplier = data.get("supplier")
    part.supplier_part_number = data.get("supplier_part_number")
    default_material = data.get("default_material")
    part.default_material = _material_assignment_from_dict(default_material) if default_material else None
    part.body_material_assignments = {
        body_id: _material_assignment_from_dict(assignment)
        for body_id, assignment in data.get("body_material_assignments", {}).items()
    }
    part.occurrences = [_occurrence_from_dict(o) for o in data.get("occurrences", [])]
    part.mates = [_mate_from_dict(m) for m in data.get("mates", [])]
    part.component_patterns = [_component_pattern_from_dict(p) for p in data.get("component_patterns", [])]
    part.appearance = _appearance_from_dict(data["appearance"]) if data.get("appearance") else None
    part.body_appearances = {
        body_id: _appearance_from_dict(a) for body_id, a in (data.get("body_appearances") or {}).items()
    }
    part.face_appearances = [
        FaceAppearance(face=_subshape_ref_from_dict(_require(entry, "face")), appearance=_appearance_from_dict(_require(entry, "appearance")))
        for entry in data.get("face_appearances") or []
    ]
    part.appearance_overrides = [_appearance_override_from_dict(o) for o in data.get("appearance_overrides") or []]
    part.scenes = [_scene_from_dict(sc) for sc in data.get("scenes") or []]
    part.tree_folders = _tree_folders_from_dict(data.get("tree_folders") or [], part)
    part.hidden_feature_ids = {fid for fid in data.get("hidden_feature_ids") or [] if isinstance(fid, str)}
    part.hidden_body_ids = {bid for bid in data.get("hidden_body_ids") or [] if isinstance(bid, str)}
    part.hidden_origin_items = {item for item in data.get("hidden_origin_items") or [] if item in ORIGIN_ITEM_IDS}
    return part


def export_native(document: Document, sketches: dict[str, Sketch], part_id: str | None = None) -> dict:
    """Serializes `document` plus every Sketch referenced by any
    SketchFeature across whichever Parts get exported, into a plain
    JSON-serializable dict - no cached mesh/geometry, no API-only fields
    (`locked`/`produces`/resolved plane geometry), matching the locked-in
    "pure parametric tree" scope. `sketches` is the full sketch store (see
    `app.sketch.store.all_sketches`) - only the ids actually referenced are
    included, sorted for a deterministic, diff-friendly output.

    `part_id=None` (default) exports every Part currently in `document.
    parts` - a full session snapshot, useful for debug/backup or for a
    session whose root is the only file that exists. `part_id=<id>` exports
    just that one Part's own data - what an individual file in a multi-file
    assembly actually saves on disk, since each file must be independently
    saveable (`docs/assembly-scope.md`): that Part's own features *and* its
    own occurrences/mates (both coexist - see `Part`'s own docstring) -
    never the resolved subtree those occurrences' `external_ref`s point at,
    since that lives in its own separate file."""
    if part_id is not None:
        part = document.parts.get(part_id)
        if part is None:
            raise NativeFormatError(f"Unknown part_id: {part_id!r}")
        parts: dict[str, Part] = {part_id: part}
        root_part_id = part_id
    else:
        parts = document.parts
        root_part_id = document.root_part_id

    # N1b: the mates' references are re-validated first, so the saved index and signature are the current ones (a Part edited since the mate was made may have
    # renumbered its faces). Persists into the live Document, as a listing does; never fails the export.
    for part in parts.values():
        if part.mates:
            try:
                from app.document.subshape_identity import refresh_mate_references

                refresh_mate_references(document, part)
            except Exception:  # pragma: no cover - a refresh problem must not stop a save
                logging.getLogger(__name__).warning("Part %s: could not refresh its mate references before export", part.id, exc_info=True)

    referenced_sketch_ids: set[str] = {
        feature.sketch_id
        for part in parts.values()
        for feature in part.features
        if isinstance(feature, SketchFeature)
    }
    exported = {
        "schema_version": SCHEMA_VERSION,
        "document": {
            "id": document.id,
            "root_part_id": root_part_id,
            "parts": [_part_to_dict(part) for part in parts.values()],
        },
        "sketches": [
            sketch_to_dict(sketches[sketch_id])
            for sketch_id in sorted(referenced_sketch_ids)
            if sketch_id in sketches
        ],
    }
    # The legacy top-level key (the root Part's set) older app builds and the VR client read; see `import_native`.
    root_part = parts.get(root_part_id) if root_part_id is not None else None
    if root_part is not None and root_part.hidden_feature_ids:
        exported["hidden_feature_ids"] = sorted(root_part.hidden_feature_ids)
    return exported


def import_native(data: dict) -> tuple[Document, dict[str, Sketch]]:
    """The inverse of `export_native`: parses a native file's dict back into
    a fresh `Document` and its own standalone `sketches` dict - neither is
    written into this process's live stores here, that's the caller's own
    (`app.document.router`) explicit "full replace" step, mirroring
    `export_native` reading from the live stores rather than writing to
    them. Raises `NativeFormatError` for anything malformed; never partially
    populates its return value on failure.

    `document_data`'s `"root_part_id"` key is new (assembly support) but
    optional - a file saved before it existed simply has no key, and
    `.get(...)` below leaves `document.root_part_id` as `None`, the same
    "no root concept" state a pre-assembly multi-Part Document already had
    (every existing caller already picks a specific Part by id, e.g.
    `NativeImportResponse.part_ids`, rather than relying on a root)."""
    if not isinstance(data, dict):
        raise NativeFormatError("Native file must be a JSON object")
    schema_version = data.get("schema_version")
    if schema_version != SCHEMA_VERSION:
        raise NativeFormatError(f"Unsupported native file schema_version: {schema_version!r}")

    sketches: dict[str, Sketch] = {}
    for sketch_data in data.get("sketches", []):
        sketch = sketch_from_dict(sketch_data)
        sketches[sketch.id] = sketch

    document_data = _require(data, "document")
    document = Document(id=_require(document_data, "id"))
    for part_data in document_data.get("parts", []):
        part = _part_from_dict(part_data)
        document.parts[part.id] = part
    document.root_part_id = document_data.get("root_part_id")
    _resolve_occurrence_part_ids(document)
    _migrate_legacy_hidden_feature_ids(data, document)

    return document, sketches


def _migrate_legacy_hidden_feature_ids(data: dict, document: Document) -> None:
    """A file saved before Hide / Show became Part state (`docs/touch-viewport-ux-plan.md` section 6.1) has the root
    Part's hidden set only as the client's top-level `hidden_feature_ids` key. When the root Part carries no hidden
    state of its own, move that key's ids (those naming a real Feature) into it. A file with per-Part state wins."""
    legacy = data.get("hidden_feature_ids")
    root_part = document.parts.get(document.root_part_id) if document.root_part_id is not None else None
    if root_part is None and len(document.parts) == 1:
        root_part = next(iter(document.parts.values()))
    if not isinstance(legacy, list) or root_part is None or root_part.hidden_feature_ids:
        return
    known_ids = {f.id for f in root_part.features}
    root_part.hidden_feature_ids = {fid for fid in legacy if isinstance(fid, str) and fid in known_ids}


def _resolve_occurrence_part_ids(document: Document) -> None:
    """The validation half of `Occurrence.part_id`'s round-trip (see that
    field's own docstring, and `_occurrence_to_dict`/`_occurrence_from_
    dict`'s): every Occurrence's tentative `part_id` (read from the wire's
    `"resolved_part_id"`) is trusted only if it names a Part actually
    present in `document.parts` - i.e. included in this *same* import
    payload, exactly what the client's multi-file compose step
    (`docs/assembly-scope.md`) produces when it bundles N resolved `.didsa`
    files into one `/import/native` call. Anything else (a single-file
    save's stale echo, a hand-edited or foreign id) is cleared back to
    `None` rather than trusted - the safe, `resolve-before-use` default the
    rest of this codebase already applies everywhere a reference might not
    resolve (`resolve_subshape`'s own fail-closed behaviour is the
    precedent)."""
    for part in document.parts.values():
        for occurrence in part.occurrences:
            if occurrence.part_id is not None and occurrence.part_id not in document.parts:
                occurrence.part_id = None
