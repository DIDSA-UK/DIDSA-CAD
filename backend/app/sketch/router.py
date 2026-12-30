import copy
import dataclasses
import json
import math
import uuid

from fastapi import APIRouter, Depends, HTTPException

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
    Line,
    NoIntersectionFoundError,
    Point,
    Polygon,
    Rectangle,
    Sketch,
    SketchFixedAxis,
    SketchMirrorInstance,
    SketchPatternDirection,
    SketchPatternInstance,
    Slot,
    Spline,
    TextEntity,
    _signed_point_line_distance,
    check_angle_value,
    check_length_value,
    check_arc_length_value,
)
from app.sketch.point_merge import MergeRefused, merge_points
from app.sketch.profile import OpenChainStatus, Profile, ProfileStatus, detect_open_chain, detect_profile
from app.sketch.dimension_geometry import ccw_sweep, rotate_about
from app.sketch.schemas import (
    ArcLengthConstraintCreate,
    ArcLengthConstraintResponse,
    HorizontalAngleConstraintCreate,
    HorizontalAngleConstraintResponse,
    PointAngleConstraintCreate,
    PointAngleConstraintResponse,
    PointCircleDistanceConstraintCreate,
    PointCircleDistanceConstraintResponse,
    CircleCircleDistanceConstraintCreate,
    CircleCircleDistanceConstraintResponse,
    LineCircleDistanceConstraintCreate,
    LineCircleDistanceConstraintResponse,
    MergePointsRequest,
    MergePointsResponse,
    ReferenceDimensionCreate,
    ReferenceDimensionRef,
    ReferenceDimensionResponse,
    ReferenceDimensionUpdate,
    AngleConstraintCreate,
    AngleConstraintResponse,
    ArcCreate,
    ArcResponse,
    ArcTrimRequest,
    ArcTrimResponse,
    ArcUpdate,
    AtMidpointConstraintCreate,
    AtMidpointConstraintResponse,
    CircleCreate,
    CircleResponse,
    CircleTrimRequest,
    CircleTrimResponse,
    CircleUpdate,
    CoincidentConstraintCreate,
    CoincidentConstraintResponse,
    CollinearConstraintCreate,
    CollinearConstraintResponse,
    ConcentricConstraintCreate,
    ConcentricConstraintResponse,
    ConstraintCreate,
    ConstraintResponse,
    ConstraintValueUpdate,
    LabelPlacementUpdate,
    CurveTangentConstraintCreate,
    CurveTangentConstraintResponse,
    DeleteEntityResponse,
    DeletePatternMirrorInstanceResponse,
    DistanceConstraintCreate,
    DistanceConstraintResponse,
    EllipseArcCreate,
    EllipseArcResponse,
    EllipseArcUpdate,
    EllipseCreate,
    EllipseResponse,
    EllipseTrimRequest,
    EllipseTrimResponse,
    EllipseUpdate,
    EqualLengthConstraintCreate,
    EqualLengthConstraintResponse,
    EqualRadiusConstraintCreate,
    EqualRadiusConstraintResponse,
    EqualRadiusPointsConstraintCreate,
    FixedConstraintCreate,
    FixedConstraintResponse,
    HorizontalConstraintCreate,
    HorizontalConstraintResponse,
    LineCreate,
    LineDistanceConstraintCreate,
    LineDistanceConstraintResponse,
    LineResponse,
    LineSplitTrimRequest,
    LineSplitTrimResponse,
    LineTrimRequest,
    LineTrimResponse,
    LineUpdate,
    OffsetArcResponse,
    OffsetChainRequest,
    OffsetGroupResponse,
    OffsetGroupUpdate,
    OffsetChainResponse,
    OffsetCircleResponse,
    OffsetLineResponse,
    OffsetRequest,
    ParallelConstraintCreate,
    ParallelConstraintResponse,
    PerpendicularConstraintCreate,
    PerpendicularConstraintResponse,
    PointCreate,
    PointLineDistanceConstraintCreate,
    PointLineDistanceConstraintResponse,
    PointOnCircleConstraintCreate,
    PointOnCircleConstraintResponse,
    PointOnEllipseConstraintCreate,
    PointOnEllipseConstraintResponse,
    PointOnLineConstraintCreate,
    PointOnLineConstraintResponse,
    PointResponse,
    PointUpdate,
    PolygonCreate,
    PolygonResponse,
    PolygonUpdate,
    ProfileDetectionResponse,
    ProfileResponse,
    RectangleCreate,
    RectangleResponse,
    RectangleUpdate,
    SketchCreate,
    SketchMirrorInstanceCreate,
    SketchMirrorInstanceResponse,
    SketchMirrorInstanceUpdate,
    SketchOrientationUpdate,
    SketchPatternDirectionSchema,
    SketchPatternInstanceCreate,
    SketchPatternInstanceResponse,
    SketchPatternInstanceUpdate,
    SketchResponse,
    SketchStateResponse,
    SlotCreate,
    SlotResponse,
    SlotUpdate,
    SolveRequest,
    SolveResultResponse,
    SplineCreate,
    SplineResponse,
    SplineTangentConstraintResponse,
    SplineUpdate,
    TangentConstraintCreate,
    TangentConstraintResponse,
    TextContourResponse,
    TextCreate,
    TextFontResponse,
    TextPathPlaceResponse,
    TextPreviewResponse,
    TextResponse,
    TextUpdate,
    VerticalConstraintCreate,
    VerticalConstraintResponse,
)
from app.session_context import bind_session_id
from app.sketch.redundancy import check_redundancy
from app.sketch.solver import OffsetGroupSolverForm, SolveResult, pinned_point_ids, solve_sketch
from app.sketch.store import add_sketch as _add_sketch
from app.sketch import reference_dimensions
from app.sketch.store import all_sketches
from app.sketch.store import create_sketch as _create_sketch
from app.sketch.store import get_sketch_or_404 as _get_sketch_or_404
from app.sketch.text_fonts import FONT_ALLOWLIST
from app.sketch.text_geometry import place_local_point, text_to_polygons
from app.sketch.text_layout import MAX_SIZE, MIN_SIZE, TextStyle, lay_out
from app.sketch.text_path import follow_trimmed, path_of, place_on_path, placed_text

# `bind_session_id` (not "default" for every caller) is what keeps this
# router's Sketch state from being shared across every connection to the
# backend - see app.session_context's docstring.
router = APIRouter(prefix="/sketch", tags=["sketch"], dependencies=[Depends(bind_session_id)])


def _get_point_or_404(sketch: Sketch, point_id: str) -> Point:
    point = sketch.points.get(point_id)
    if point is None:
        raise HTTPException(status_code=404, detail="Point not found")
    return point


def _get_line_or_404(sketch: Sketch, line_id: str) -> Line:
    entity = sketch.entities.get(line_id)
    if not isinstance(entity, Line):
        raise HTTPException(status_code=404, detail="Line not found")
    return entity


def _get_circle_or_404(sketch: Sketch, circle_id: str) -> Circle:
    entity = sketch.entities.get(circle_id)
    if not isinstance(entity, Circle):
        raise HTTPException(status_code=404, detail="Circle not found")
    return entity


def _get_arc_or_404(sketch: Sketch, arc_id: str) -> Arc:
    entity = sketch.entities.get(arc_id)
    if not isinstance(entity, Arc):
        raise HTTPException(status_code=404, detail="Arc not found")
    return entity


def _get_ellipse_or_404(sketch: Sketch, ellipse_id: str) -> Ellipse:
    entity = sketch.entities.get(ellipse_id)
    if not isinstance(entity, Ellipse):
        raise HTTPException(status_code=404, detail="Ellipse not found")
    return entity


def _get_ellipse_arc_or_404(sketch: Sketch, ellipse_arc_id: str) -> EllipseArc:
    entity = sketch.entities.get(ellipse_arc_id)
    if not isinstance(entity, EllipseArc):
        raise HTTPException(status_code=404, detail="Ellipse arc not found")
    return entity


def _get_polygon_or_404(sketch: Sketch, polygon_id: str) -> Polygon:
    entity = sketch.entities.get(polygon_id)
    if not isinstance(entity, Polygon):
        raise HTTPException(status_code=404, detail="Polygon not found")
    return entity


def _get_slot_or_404(sketch: Sketch, slot_id: str) -> Slot:
    entity = sketch.entities.get(slot_id)
    if not isinstance(entity, Slot):
        raise HTTPException(status_code=404, detail="Slot not found")
    return entity


def _get_rectangle_or_404(sketch: Sketch, rectangle_id: str) -> Rectangle:
    entity = sketch.entities.get(rectangle_id)
    if not isinstance(entity, Rectangle):
        raise HTTPException(status_code=404, detail="Rectangle not found")
    return entity


def _get_spline_or_404(sketch: Sketch, spline_id: str) -> Spline:
    entity = sketch.entities.get(spline_id)
    if not isinstance(entity, Spline):
        raise HTTPException(status_code=404, detail="Spline not found")
    return entity


def _get_text_or_404(sketch: Sketch, text_id: str) -> TextEntity:
    entity = sketch.entities.get(text_id)
    if not isinstance(entity, TextEntity):
        raise HTTPException(status_code=404, detail="Text not found")
    return entity


def _prune_reference_helpers_after(sketch_id: str):
    """A deletion may have freed a reference helper (a pinned corner / edge / hole made only to point the sketch at the part, `Sketch.reference_ids`): once the
    response is built, remove the ones nothing depends on any more. A sketch with no helpers is untouched; a sketch that no longer exists is ignored."""
    yield
    sketch = all_sketches().get(sketch_id)
    if sketch is not None:
        sketch.prune_unused_reference_helpers()


def _get_constraint_or_404(sketch: Sketch, constraint_id: str) -> Constraint:
    constraint = sketch.constraints.get(constraint_id)
    if constraint is None:
        raise HTTPException(status_code=404, detail="Constraint not found")
    return constraint


def _restore_number(sketch: Sketch, item_id: str, payload) -> None:
    """F4 / A1: a create route may carry the `number` the thing had before (an undo that re-creates a deleted thing); give it back unless that number is
    taken by another thing of the same kind."""
    number = getattr(payload, "number", None)
    if number is not None:
        sketch.set_number(item_id, number)


def _point_response(sketch: Sketch, point: Point) -> PointResponse:
    return PointResponse(id=point.id, number=sketch.number_of(point.id), x=point.x, y=point.y, is_locked=sketch.is_point_locked(point.id), is_reference=sketch.is_reference(point.id))


def _line_response(sketch: Sketch, line: Line) -> LineResponse:
    return LineResponse(
        id=line.id,
        number=sketch.number_of(line.id),
        start_point_id=line.start_point_id,
        end_point_id=line.end_point_id,
        length=line.length(sketch.points),
        construction=line.construction,
        is_reference=sketch.is_reference(line.id),
    )


def _own_constraint_ids(entity) -> list[str]:
    """Every constraint id an entity records on itself (any dataclass field named `*_constraint_id`
    or `*_constraint_ids`): the constraints `Sketch.add_*` created purely to give the shape its form."""
    ids: list[str] = []
    for field in dataclasses.fields(entity):
        value = getattr(entity, field.name)
        if field.name.endswith("_constraint_id") and isinstance(value, str) and value:
            ids.append(value)
        elif field.name.endswith("_constraint_ids") and isinstance(value, list):
            ids.extend(item for item in value if isinstance(item, str) and item)
    return ids


def _structural_constraint_ids(sketch: Sketch, entity, *nested_entity_ids: str | None) -> list[str]:
    """The constraints that only hold [entity] (and any [nested_entity_ids] it is built from, such as a
    Slot's end-cap Arcs or a Polygon's reference circles) together. A drag treats every other
    constraint touching the shape as a user constraint it must honour. Ids no longer in the sketch
    are dropped."""
    ids = _own_constraint_ids(entity)
    for nested_id in nested_entity_ids:
        nested = sketch.entities.get(nested_id) if nested_id is not None else None
        if nested is not None:
            ids.extend(_own_constraint_ids(nested))
    return [constraint_id for constraint_id in dict.fromkeys(ids) if constraint_id in sketch.constraints]


def _circle_response(sketch: Sketch, circle: Circle) -> CircleResponse:
    return CircleResponse(
        id=circle.id,
        number=sketch.number_of(circle.id),
        center_point_id=circle.center_point_id,
        radius_point_id=circle.radius_point_id,
        radius=circle.radius(sketch.points),
        construction=circle.construction,
        is_reference=sketch.is_reference(circle.id),
        cardinal_point_ids=circle.cardinal_point_ids,
        radius_constraint_id=circle.radius_constraint_id,
        structural_constraint_ids=_structural_constraint_ids(sketch, circle),
    )


def _arc_response(sketch: Sketch, arc: Arc) -> ArcResponse:
    return ArcResponse(
        id=arc.id,
        number=sketch.number_of(arc.id),
        center_point_id=arc.center_point_id,
        start_point_id=arc.start_point_id,
        end_point_id=arc.end_point_id,
        radius=arc.radius(sketch.points),
        construction=arc.construction,
        is_reference=sketch.is_reference(arc.id),
        radius_constraint_id=arc.radius_constraint_id,
        structural_constraint_ids=_structural_constraint_ids(sketch, arc),
    )


def _ellipse_response(sketch: Sketch, ellipse: Ellipse) -> EllipseResponse:
    return EllipseResponse(
        id=ellipse.id,
        number=sketch.number_of(ellipse.id),
        center_point_id=ellipse.center_point_id,
        major_point_id=ellipse.major_point_id,
        major_point_neg_id=ellipse.major_point_neg_id,
        minor_point_id=ellipse.minor_point_id,
        minor_point_neg_id=ellipse.minor_point_neg_id,
        major_axis_line_id=ellipse.major_axis_line_id,
        minor_axis_line_id=ellipse.minor_axis_line_id,
        major_radius=ellipse.major_radius(sketch.points),
        minor_radius=ellipse.minor_radius(sketch.points),
        rotation=ellipse.rotation(sketch.points),
        construction=ellipse.construction,
        major_constraint_id=ellipse.major_constraint_id,
        minor_constraint_id=ellipse.minor_constraint_id,
        structural_constraint_ids=_structural_constraint_ids(sketch, ellipse),
    )


def _ellipse_arc_response(sketch: Sketch, ellipse_arc: EllipseArc) -> EllipseArcResponse:
    return EllipseArcResponse(
        id=ellipse_arc.id,
        number=sketch.number_of(ellipse_arc.id),
        center_point_id=ellipse_arc.center_point_id,
        major_point_id=ellipse_arc.major_point_id,
        minor_point_id=ellipse_arc.minor_point_id,
        start_point_id=ellipse_arc.start_point_id,
        end_point_id=ellipse_arc.end_point_id,
        major_axis_line_id=ellipse_arc.major_axis_line_id,
        minor_axis_line_id=ellipse_arc.minor_axis_line_id,
        major_radius=ellipse_arc.major_radius(sketch.points),
        minor_radius=ellipse_arc.minor_radius(sketch.points),
        rotation=ellipse_arc.rotation(sketch.points),
        construction=ellipse_arc.construction,
        structural_constraint_ids=_structural_constraint_ids(sketch, ellipse_arc),
    )


def _polygon_structural_constraint_ids(sketch: Sketch, polygon: Polygon) -> list[str]:
    return _structural_constraint_ids(
        sketch, polygon, polygon.circumscribed_circle_id, polygon.inscribed_circle_id
    )


def _polygon_response(sketch: Sketch, polygon: Polygon) -> PolygonResponse:
    return PolygonResponse(
        id=polygon.id,
        number=sketch.number_of(polygon.id),
        center_point_id=polygon.center_point_id,
        vertex_point_ids=polygon.vertex_point_ids,
        line_ids=polygon.line_ids,
        radial_line_ids=polygon.radial_line_ids,
        radius=polygon.radius(sketch.points),
        sides=polygon.sides,
        construction=polygon.construction,
        circumscribed_circle_id=polygon.circumscribed_circle_id,
        inscribed_circle_id=polygon.inscribed_circle_id,
        radius_constraint_id=polygon.radius_constraint_id,
        structural_constraint_ids=_polygon_structural_constraint_ids(sketch, polygon),
    )


def _slot_response(sketch: Sketch, slot: Slot) -> SlotResponse:
    return SlotResponse(
        id=slot.id,
        number=sketch.number_of(slot.id),
        center1_point_id=slot.center1_point_id,
        center2_point_id=slot.center2_point_id,
        centerline_id=slot.centerline_id,
        arc1_id=slot.arc1_id,
        arc2_id=slot.arc2_id,
        line1_id=slot.line1_id,
        line2_id=slot.line2_id,
        a_point_id=slot.a_point_id,
        b_point_id=slot.b_point_id,
        c_point_id=slot.c_point_id,
        d_point_id=slot.d_point_id,
        radius=slot.radius(sketch.points),
        construction=slot.construction,
        radius_constraint_id=slot.radius_constraint_id,
        structural_constraint_ids=_structural_constraint_ids(sketch, slot, slot.arc1_id, slot.arc2_id),
        chord1_id=slot.chord1_id,
        chord2_id=slot.chord2_id,
    )


def _rectangle_response(sketch: Sketch, rectangle: Rectangle) -> RectangleResponse:
    return RectangleResponse(
        id=rectangle.id,
        number=sketch.number_of(rectangle.id),
        corner_point_ids=rectangle.corner_point_ids,
        line_ids=rectangle.line_ids,
        axis_aligned=rectangle.axis_aligned,
        center_point_id=rectangle.center_point_id,
        diagonal_line_id=rectangle.diagonal_line_id,
        diagonal2_line_id=rectangle.diagonal2_line_id,
        construction=rectangle.construction,
        structural_constraint_ids=_structural_constraint_ids(sketch, rectangle),
    )


def _spline_response(sketch: Sketch, spline: Spline) -> SplineResponse:
    return SplineResponse(
        id=spline.id,
        number=sketch.number_of(spline.id),
        through_point_ids=spline.through_point_ids,
        control_point_ids=spline.control_point_ids,
        construction=spline.construction,
    )


def _text_response(sketch: Sketch, text: TextEntity) -> TextResponse:
    return TextResponse(
        id=text.id,
        number=sketch.number_of(text.id),
        content=text.content,
        font=text.font,
        size=text.size,
        anchor_point_id=text.anchor_point_id,
        rotation_degrees=text.rotation_degrees,
        construction=text.construction,
        bold=text.bold,
        italic=text.italic,
        align=text.align,
        vertical_align=text.vertical_align,
        letter_spacing=text.letter_spacing,
        line_spacing=text.line_spacing,
        mirrored=text.mirrored,
        path_entity_ids=text.path_entity_ids,
        path_reversed=text.path_reversed,
        path_spread=text.path_spread,
    )


def _profile_response(profile: Profile) -> ProfileResponse:
    return ProfileResponse(
        point_ids=profile.point_ids,
        line_ids=profile.line_ids,
        inner_loops=[_profile_response(inner) for inner in profile.inner_loops],
        islands=[_profile_response(island) for island in profile.islands],
        text_vertices=profile.text_vertices,
    )


def _constraint_response_with_label(sketch: Sketch, constraint: Constraint) -> ConstraintResponse:
    """`_constraint_response`, plus the label placement the user saved for it (null when none)."""
    response = _constraint_response(constraint)
    response.number = sketch.number_of(constraint.id)
    response.label = sketch.label_record(constraint.id)
    return response


def _constraint_response(constraint: Constraint) -> ConstraintResponse:
    if isinstance(constraint, DistanceConstraint):
        return DistanceConstraintResponse(
            id=constraint.id,
            point_a_id=constraint.point_a_id,
            point_b_id=constraint.point_b_id,
            distance=constraint.distance,
            orientation=constraint.orientation,
            provisional=constraint.provisional,
        )
    if isinstance(constraint, VerticalConstraint):
        return VerticalConstraintResponse(
            id=constraint.id,
            line_id=constraint.line_id,
            point_a_id=constraint.point_a_id,
            point_b_id=constraint.point_b_id,
        )
    if isinstance(constraint, HorizontalConstraint):
        return HorizontalConstraintResponse(
            id=constraint.id,
            line_id=constraint.line_id,
            point_a_id=constraint.point_a_id,
            point_b_id=constraint.point_b_id,
        )
    if isinstance(constraint, AngleConstraint):
        return AngleConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
            angle_degrees=constraint.angle_degrees,
            quadrant=constraint.quadrant,
        )
    if isinstance(constraint, CoincidentConstraint):
        return CoincidentConstraintResponse(
            id=constraint.id,
            point_a_id=constraint.point_a_id,
            point_b_id=constraint.point_b_id,
        )
    if isinstance(constraint, ConcentricConstraint):
        return ConcentricConstraintResponse(
            id=constraint.id,
            entity1_id=constraint.entity1_id,
            entity2_id=constraint.entity2_id,
            center1_point_id=constraint.center1_point_id,
            center2_point_id=constraint.center2_point_id,
        )
    if isinstance(constraint, ParallelConstraint):
        return ParallelConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
        )
    if isinstance(constraint, PerpendicularConstraint):
        return PerpendicularConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
        )
    if isinstance(constraint, EqualLengthConstraint):
        return EqualLengthConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
        )
    if isinstance(constraint, CollinearConstraint):
        return CollinearConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
        )
    if isinstance(constraint, LineDistanceConstraint):
        return LineDistanceConstraintResponse(
            id=constraint.id,
            line1_id=constraint.line1_id,
            line2_id=constraint.line2_id,
            distance=constraint.distance,
        )
    if isinstance(constraint, PointLineDistanceConstraint):
        return PointLineDistanceConstraintResponse(
            id=constraint.id,
            point_id=constraint.point_id,
            line_id=constraint.line_id,
            distance=constraint.distance,
        )
    if isinstance(constraint, AtMidpointConstraint):
        return AtMidpointConstraintResponse(
            id=constraint.id,
            point_id=constraint.point_id,
            line_id=constraint.line_id,
        )
    if isinstance(constraint, SplineTangentConstraint):
        return SplineTangentConstraintResponse(
            id=constraint.id,
            spline_id=constraint.spline_id,
            segment_a_p0=constraint.segment_a_p0,
            segment_a_p1=constraint.segment_a_p1,
            segment_a_p2=constraint.segment_a_p2,
            segment_a_p3=constraint.segment_a_p3,
            segment_b_p0=constraint.segment_b_p0,
            segment_b_p1=constraint.segment_b_p1,
            segment_b_p2=constraint.segment_b_p2,
            segment_b_p3=constraint.segment_b_p3,
        )
    if isinstance(constraint, TangentConstraint):
        return TangentConstraintResponse(
            id=constraint.id,
            center_point_id=constraint.center_point_id,
            radius_point_id=constraint.radius_point_id,
            line_id=constraint.line_id,
        )
    if isinstance(constraint, CurveTangentConstraint):
        return CurveTangentConstraintResponse(
            id=constraint.id,
            entity1_id=constraint.entity1_id,
            entity2_id=constraint.entity2_id,
            center1_point_id=constraint.center1_point_id,
            center2_point_id=constraint.center2_point_id,
            shared_point_id=constraint.shared_point_id,
        )
    if isinstance(constraint, EqualRadiusConstraint):
        return EqualRadiusConstraintResponse(
            id=constraint.id,
            center1_point_id=constraint.center1_point_id,
            radius1_point_id=constraint.radius1_point_id,
            center2_point_id=constraint.center2_point_id,
            radius2_point_id=constraint.radius2_point_id,
        )
    if isinstance(constraint, PointOnLineConstraint):
        return PointOnLineConstraintResponse(
            id=constraint.id,
            point_id=constraint.point_id,
            line_id=constraint.line_id,
        )
    if isinstance(constraint, PointOnCircleConstraint):
        return PointOnCircleConstraintResponse(
            id=constraint.id,
            point_id=constraint.point_id,
            circle_or_arc_id=constraint.circle_or_arc_id,
            center_point_id=constraint.center_point_id,
            radius_point_id=constraint.radius_point_id,
        )
    if isinstance(constraint, PointOnEllipseConstraint):
        return PointOnEllipseConstraintResponse(
            id=constraint.id,
            point_id=constraint.point_id,
            ellipse_id=constraint.ellipse_id,
            center_point_id=constraint.center_point_id,
            major_point_id=constraint.major_point_id,
            minor_point_id=constraint.minor_point_id,
        )
    if isinstance(constraint, FixedConstraint):
        return FixedConstraintResponse(
            id=constraint.id,
            point_ids=list(constraint.fixed_point_ids),
        )
    response_type = _FIELD_COPY_RESPONSES.get(type(constraint))
    if response_type is not None:
        return response_type(**dataclasses.asdict(constraint))
    raise NotImplementedError(f"No response mapping for constraint type: {constraint.type}")


# Bug report 2026-11-18 part D: constraint types whose response is exactly their own fields (every Point id they hold included, so a client
# can draw and model one without looking its entities up).
_FIELD_COPY_RESPONSES: dict[type, type] = {
    ArcLengthConstraint: ArcLengthConstraintResponse,
    HorizontalAngleConstraint: HorizontalAngleConstraintResponse,
    PointAngleConstraint: PointAngleConstraintResponse,
    PointCircleDistanceConstraint: PointCircleDistanceConstraintResponse,
    CircleCircleDistanceConstraint: CircleCircleDistanceConstraintResponse,
    LineCircleDistanceConstraint: LineCircleDistanceConstraintResponse,
}


def _solve_result_response(result: SolveResult) -> SolveResultResponse:
    return SolveResultResponse(
        converged=result.converged,
        dof=result.dof,
        result_code=result.result_code,
        blamed_constraint_ids=result.blamed_constraint_ids,
        solver_reported_failed_constraint_ids=result.solver_reported_failed_constraint_ids,
        detail=result.detail,
        dof_is_lower_bound=result.dof_is_lower_bound,
        free_point_ids=result.free_point_ids,
    )


def _reference_dimension_response(sketch: Sketch, dimension) -> ReferenceDimensionResponse:
    try:
        value = reference_dimensions.measure(sketch, dimension.kind, list(dimension.refs))
    except reference_dimensions.ReferenceDimensionError:
        value = None
    return ReferenceDimensionResponse(
        id=dimension.id,
        number=sketch.number_of(dimension.id),
        kind=dimension.kind,
        refs=[ReferenceDimensionRef(type=t, id=i) for t, i in dimension.refs],
        value=value,
    )


def _reference_dimension_responses(sketch: Sketch) -> list[ReferenceDimensionResponse]:
    reference_dimensions.drop_dangling(sketch)  # something it measured was deleted
    return [_reference_dimension_response(sketch, d) for d in sketch.reference_dimensions.values()]


def _sketch_response(sketch: Sketch) -> SketchResponse:
    return SketchResponse(
        id=sketch.id,
        plane=sketch.plane,
        origin_point_id=sketch.origin_point().id,
        flip=sketch.flip,
        rotation_quarter_turns=sketch.rotation_quarter_turns,
        world_axis_lines={axis: line_id for axis, line_id in sketch.world_axis_lines.items() if line_id in sketch.world_axis_line_ids},
    )


def _refuse_origin_geometry(sketch: Sketch, item_ids, what: str) -> None:
    """422 `origin_geometry_locked` when any of `item_ids` is an axis Line or its tip (docs/origin-scope.md 5.3): the document layer places them, so
    no edit may move, delete, trim, split, extend, offset or restyle them. The origin Point itself keeps its older 400 refusals where it had one."""
    locked = [item_id for item_id in item_ids if item_id is not None and item_id != sketch.origin_point_id and sketch.is_origin_geometry(item_id)]
    if locked:
        axis = sketch.world_axis_of(locked[0])
        raise HTTPException(
            status_code=422,
            detail={
                "type": "origin_geometry_locked",
                "message": f"The {axis.upper() if axis else 'origin'} axis is part of the sketch's origin: it cannot be {what}.",
                "ids": locked,
            },
        )


def _offset_group_response(sketch: Sketch, group) -> OffsetGroupResponse:
    return OffsetGroupResponse(
        id=group.id,
        number=sketch.number_of(group.id),
        source_entity_ids=list(group.source_entity_ids),
        offset_entity_ids=list(group.offset_entity_ids),
        distance=group.distance,
        side=list(group.side),
        tangent_point_ids=list(group.tangent_point_ids),
    )


def _offset_group_responses(sketch: Sketch) -> list[OffsetGroupResponse]:
    sketch.prune_offset_groups()  # a group a member or source of which has gone (any path) is dissolved
    return [_offset_group_response(sketch, group) for group in sketch.offset_groups.values()]


def _link_offset(sketch: Sketch, source_ids: list[str], offset_ids: list[str], distance: float, linked: bool) -> OffsetGroupResponse | None:
    """W1: the group an offset route adds when the request says `linked` (the default). The geometry is already made, so a result the group
    cannot pair up (it never should) is not an error: it is returned unlinked (`offset_group` None), as a frozen copy."""
    if not linked:
        return None
    try:
        group = sketch.link_offset_group(source_ids, offset_ids, distance)
    except ValueError:
        return None
    return _offset_group_response(sketch, group)


def _entity_and_nested_ids(sketch: Sketch, entity_id: str) -> set[str]:
    """`entity_id` and the entities a composite shape (Polygon, Slot, Rectangle, ...) records on itself (any of its fields naming an entity of
    this sketch): what deleting the shape removes, for `dissolve_offset_groups_touching`."""
    ids = {entity_id}
    entity = sketch.entities.get(entity_id)
    if entity is None:
        return ids
    for f in dataclasses.fields(entity):
        value = getattr(entity, f.name)
        for item in value if isinstance(value, list) else [value]:
            if isinstance(item, str) and item != entity_id and item in sketch.entities:
                ids.add(item)
    return ids


def _dissolve_offsets_touching(sketch: Sketch, *entity_ids: str) -> dict:
    """W1 item 3: the one call every trim / split / extend / delete route makes before it changes an entity. Dissolves (drops the record, keeps
    the geometry where it is) each linked offset group that has the entity, or a shape's own entities, as a member or a source. Returns the
    dissolved groups, so a route whose edit is then refused (nothing changed) can put them back (`_undissolve`)."""
    ids: set[str] = set()
    for entity_id in entity_ids:
        ids |= _entity_and_nested_ids(sketch, entity_id)
    before = dict(sketch.offset_groups)
    gone = sketch.dissolve_offset_groups_touching(ids)
    return {group_id: before[group_id] for group_id in gone}


def _undissolve(sketch: Sketch, dissolved: dict) -> None:
    """The edit `_dissolve_offsets_touching` was called for was refused and changed nothing: the link stays."""
    sketch.offset_groups.update(dissolved)


@router.post("/sketches", response_model=SketchResponse, status_code=201)
def create_sketch(payload: SketchCreate) -> SketchResponse:
    sketch = _create_sketch(payload.plane, flip=payload.flip, rotation_quarter_turns=payload.rotation_quarter_turns)
    return _sketch_response(sketch)


@router.get("/sketches/{sketch_id}", response_model=SketchResponse)
def get_sketch(sketch_id: str) -> SketchResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _sketch_response(sketch)


@router.get("/sketches/{sketch_id}/export")
def export_sketch(sketch_id: str) -> dict:
    """Standalone "2D Drawing" tool save: a bare Sketch's own full state as
    a plain JSON dict, for the client to write straight to a local file -
    mirrors `app.document.router.export_native_document`'s identical
    "hand back a dict, client owns the actual file" shape, just scoped to
    one Sketch instead of a whole Document (a bare Sketch, reached via this
    standalone `/sketch` API rather than the Document/Part/Feature layer,
    has no Part to export *with* - see `app.document.native_format.
    sketch_to_dict`'s own doc comment for why this reuses that exact
    serialization rather than inventing a second one).

    Function-local import (not module-level): `app.document.native_format`
    imports from `app.sketch.models`/`constraints`, so a module-level
    import back the other way would be a real circular dependency between
    the `app.sketch` and `app.document` packages - the same avoidance
    `app.document.sweep`'s own docstring documents for its own
    `app.document.extrude` import."""
    from app.document.native_format import sketch_to_dict

    sketch = _get_sketch_or_404(sketch_id)
    return sketch_to_dict(sketch)


@router.post("/sketches/import", response_model=SketchResponse, status_code=201)
def import_sketch(payload: dict) -> SketchResponse:
    """Standalone "2D Drawing" tool open: the inverse of [export_sketch] -
    creates a brand-new Sketch in the store from a previously-exported
    dict, *not* a full-store replace the way `app.document.router.
    import_native_document` is (that one owns the entire process's state;
    this is one Sketch among however many already exist). Always assigns a
    fresh id (never the id the export happened to carry) so re-opening the
    same save file twice, or opening it alongside the Sketch it was
    originally exported from, never collides with an existing entry.

    Fails closed with a 422 for anything malformed, same convention
    `import_native_document` uses for the Document-level format."""
    from app.document.native_format import NativeFormatError, sketch_from_dict

    try:
        sketch = sketch_from_dict(payload)
    except NativeFormatError as exc:
        raise HTTPException(status_code=422, detail=f"Invalid sketch file: {exc}")
    sketch.id = str(uuid.uuid4())
    _add_sketch(sketch)
    return _sketch_response(sketch)


@router.put("/sketches/{sketch_id}/state", response_model=SketchResponse)
def restore_sketch_state(sketch_id: str, payload: dict) -> SketchResponse:
    """Puts a Sketch's whole state back **in place**: the body is a `sketch_to_dict` object (the `before` text of a Point merge, sent unchanged) whose `id`
    must be this Sketch's. Unlike [import_sketch] this keeps the Sketch's id, which a Part's `SketchFeature` points at, so it is a snapshot undo for any edit
    that has no inverse call. The fields are copied onto the live `Sketch` object rather than replacing the store entry, so anything holding it stays valid.

    Same wording as import for a malformed body (422). Known limit: a restore puts back the *whole* sketch, so an edit another client made to the same
    session between the change and its undo is lost. Every undo in both clients already assumes a single editor."""
    from app.document.native_format import NativeFormatError, sketch_from_dict

    sketch = _get_sketch_or_404(sketch_id)
    try:
        restored = sketch_from_dict(payload)
    except NativeFormatError as exc:
        raise HTTPException(status_code=422, detail=f"Invalid sketch file: {exc}")
    if restored.id != sketch_id:
        raise HTTPException(status_code=422, detail="Invalid sketch file: it is the state of a different sketch")
    sketch.copy_state_from(restored)
    return _sketch_response(sketch)


@router.patch("/sketches/{sketch_id}/orientation", response_model=SketchResponse)
def update_sketch_orientation(sketch_id: str, payload: SketchOrientationUpdate) -> SketchResponse:
    """Sketcher-roadmap Phase 5: the retrospective-redefine entry point -
    just flips two fields (see `Sketch.set_orientation`'s own doc comment
    for why this needs no re-projection of any existing Point). Works
    identically for a `plane is None` Sketch (one anchored to a custom
    `CreatePlaneFeature` rather than a fixed `Plane`) - `app.document.
    create_plane._basis_for_sketch` applies these fields via
    `apply_orientation` for that case too (bug fix: it used to silently
    ignore them for a custom-plane Sketch), matching this project's
    general "store what's given, resolve meaning at read time" pattern."""
    sketch = _get_sketch_or_404(sketch_id)
    sketch.set_orientation(flip=payload.flip, rotation_quarter_turns=payload.rotation_quarter_turns)
    # The frame turned: a Part's Sketch has its origin Point and axis Lines placed again now (docs/origin-scope.md 5.3), and what is tied to them re-solved.
    from app.document.router import refresh_sketch_after_frame_change

    refresh_sketch_after_frame_change(sketch_id)
    return _sketch_response(sketch)


@router.post("/sketches/{sketch_id}/points", response_model=PointResponse, status_code=201)
def create_point(sketch_id: str, payload: PointCreate) -> PointResponse:
    sketch = _get_sketch_or_404(sketch_id)
    point = sketch.add_point(payload.x, payload.y)
    _restore_number(sketch, point.id, payload)
    return _point_response(sketch, point)


@router.get("/sketches/{sketch_id}/points", response_model=list[PointResponse])
def list_points(sketch_id: str) -> list[PointResponse]:
    """Every Point currently in this Sketch - the only way a client can
    learn what a Sketch contains without already knowing specific ids (e.g.
    re-entering a Sketch it didn't just create), mirroring list_constraints."""
    sketch = _get_sketch_or_404(sketch_id)
    return [_point_response(sketch, point) for point in sketch.points.values()]


@router.post(
    "/sketches/{sketch_id}/points/merge",
    response_model=MergePointsResponse,
    dependencies=[Depends(_prune_reference_helpers_after)],
)
def merge_sketch_points(sketch_id: str, payload: MergePointsRequest) -> MergePointsResponse:
    """Merges two or more Points into one (see `app.sketch.point_merge`). `point_ids` are in selection order. Which Point is kept: a pinned one (a Fix, an
    external reference, or one a Part feature or a Mate references), then the one with the most constraints, then the first listed; the others are absorbed, their
    references move to the kept Point, and the Sketch is solved. Atomic: a refusal (400, `detail` = `{"type": "merge_refused", "reason", "message", "ids"}`)
    changes nothing. `before` is the Sketch before the merge as a JSON string, for `PUT .../state` (undo)."""
    from app.document.graph import points_referenced_by_features
    from app.document.native_format import sketch_to_dict

    sketch = _get_sketch_or_404(sketch_id)
    for point_id in payload.point_ids:
        _get_point_or_404(sketch, point_id)
    before = json.dumps(sketch_to_dict(sketch))
    try:
        result = merge_points(sketch, payload.point_ids, anchored_ids=points_referenced_by_features(sketch_id))
    except MergeRefused as exc:
        raise HTTPException(status_code=400, detail={"type": "merge_refused", "reason": exc.reason, "message": exc.message, "ids": exc.ids}) from exc
    return MergePointsResponse(
        kept_id=result.kept_id,
        absorbed_ids=result.absorbed_ids,
        dropped_constraint_ids=result.dropped_constraint_ids,
        dropped_reference_dimension_ids=result.dropped_reference_dimension_ids,
        converged=result.converged,
        before=before,
    )


@router.get("/sketches/{sketch_id}/points/{point_id}", response_model=PointResponse)
def get_point(sketch_id: str, point_id: str) -> PointResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _point_response(sketch, _get_point_or_404(sketch, point_id))


@router.patch("/sketches/{sketch_id}/points/{point_id}", response_model=PointResponse)
def update_point(sketch_id: str, point_id: str, payload: PointUpdate) -> PointResponse:
    sketch = _get_sketch_or_404(sketch_id)
    point = _get_point_or_404(sketch, point_id)
    if point_id == sketch.origin_point_id:
        raise HTTPException(status_code=400, detail="Cannot move the sketch's origin point")
    _refuse_origin_geometry(sketch, [point_id], "moved")
    if sketch.is_point_locked(point_id):
        raise HTTPException(status_code=400, detail="Cannot move a point pinned to the part or fixed in place")
    point.x = payload.x
    point.y = payload.y
    return _point_response(sketch, point)


@router.delete("/sketches/{sketch_id}/points/{point_id}", status_code=204, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_point(sketch_id: str, point_id: str) -> None:
    sketch = _get_sketch_or_404(sketch_id)
    _get_point_or_404(sketch, point_id)
    _refuse_origin_geometry(sketch, [point_id], "deleted")
    try:
        sketch.delete_point(point_id)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/sketches/{sketch_id}/lines", response_model=LineResponse, status_code=201)
def create_line(sketch_id: str, payload: LineCreate) -> LineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        line = sketch.add_line(
            payload.start_point_id,
            payload.end_point_id,
            length=payload.length,
            angle=payload.angle,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, line.id, payload)
    return _line_response(sketch, line)


@router.get("/sketches/{sketch_id}/lines", response_model=list[LineResponse])
def list_lines(sketch_id: str) -> list[LineResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_line_response(sketch, line) for line in sketch.lines()]


@router.get("/sketches/{sketch_id}/lines/{line_id}", response_model=LineResponse)
def get_line(sketch_id: str, line_id: str) -> LineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _line_response(sketch, _get_line_or_404(sketch, line_id))


@router.delete("/sketches/{sketch_id}/lines/{line_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_line(sketch_id: str, line_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_line_or_404(sketch, line_id)
    _refuse_origin_geometry(sketch, [line_id], "deleted")
    _dissolve_offsets_touching(sketch, line_id)
    pruned_point_ids = sketch.delete_line(line_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.patch("/sketches/{sketch_id}/lines/{line_id}", response_model=LineResponse)
def update_line(sketch_id: str, line_id: str, payload: LineUpdate) -> LineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    line = _get_line_or_404(sketch, line_id)
    _refuse_origin_geometry(sketch, [line_id], "changed")
    if payload.length is not None:
        try:
            line.set_length(sketch.points, payload.length)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
    if payload.construction is not None:
        line.construction = payload.construction
    return _line_response(sketch, line)


@router.post("/sketches/{sketch_id}/lines/{line_id}/trim", response_model=LineTrimResponse)
def trim_line(sketch_id: str, line_id: str, payload: LineTrimRequest) -> LineTrimResponse:
    """Sketcher-roadmap Phase 11: trims/extends [line_id] - see
    `Sketch.trim_or_extend_line`'s own doc comment for the full behaviour.
    404 for a missing Point/Line (a real lookup failure); 422 specifically
    for `NoIntersectionFoundError` (a real, expected "nothing to trim/
    extend to" outcome, not a client error); every other `ValueError`
    (invalid endpoint, Polygon-owned edge) stays the usual 400."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_line_or_404(sketch, line_id)
    _get_point_or_404(sketch, payload.moved_point_id)
    _refuse_origin_geometry(sketch, [line_id], "trimmed or extended")
    dissolved = _dissolve_offsets_touching(sketch, line_id)
    try:
        line, moved_point, created_new_point = sketch.trim_or_extend_line(line_id, payload.moved_point_id)
    except NoIntersectionFoundError as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (KeyError, ValueError) as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return LineTrimResponse(
        line=_line_response(sketch, line),
        moved_point=_point_response(sketch, moved_point),
        created_new_point=created_new_point,
    )


@router.post("/sketches/{sketch_id}/lines/{line_id}/split-trim", response_model=LineSplitTrimResponse)
def split_trim_line(sketch_id: str, line_id: str, payload: LineSplitTrimRequest) -> LineSplitTrimResponse:
    """On-device feedback follow-up ("trim/extend should prioritize the
    part of the line clicked, it maybe the middle, eg. a line completely
    crossing through a circle"): see `Sketch.split_trim_line`'s own doc
    comment for the full behaviour and why this is a separate endpoint
    from `POST .../trim` rather than a rewrite of it.

    404 for a missing Line; 422 specifically for `NoIntersectionFoundError`
    - a real, expected "the click isn't bracketed by two interior
    crossings" outcome, not a client error, and the specific signal the
    client uses to fall back to `POST .../trim` instead (see that
    endpoint's own `moved_point_id` contract); every other `ValueError`
    (Polygon-owned edge, zero-length Line) stays the usual 400."""
    sketch = _get_sketch_or_404(sketch_id)
    line = _get_line_or_404(sketch, line_id)
    start, end = sketch.points[line.start_point_id], sketch.points[line.end_point_id]
    ends = ((start.x, start.y), (end.x, end.y))
    _refuse_origin_geometry(sketch, [line_id], "split or trimmed")
    dissolved = _dissolve_offsets_touching(sketch, line_id)
    try:
        line1, line2 = sketch.split_trim_line(line_id, payload.click_x, payload.click_y)
    except NoIntersectionFoundError as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (KeyError, ValueError) as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    follow_trimmed(sketch, line_id, [line1.id, line2.id], (payload.click_x, payload.click_y), ends)
    return LineSplitTrimResponse(line1=_line_response(sketch, line1), line2=_line_response(sketch, line2))


@router.post("/sketches/{sketch_id}/lines/{line_id}/offset", response_model=OffsetLineResponse, status_code=201)
def offset_line(sketch_id: str, line_id: str, payload: OffsetRequest) -> OffsetLineResponse:
    """Sketcher-roadmap Phase 9 v1 (Offset Entities): a new, real Line
    parallel to [line_id] - see `Sketch.offset_line`'s own doc comment for
    the sign convention and v1's single-entity (no corner-join) scope.
    404 for a missing Line; every `ValueError` (zero-length Line, zero
    distance) is a 400."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_line_or_404(sketch, line_id)
    _refuse_origin_geometry(sketch, [line_id], "offset")
    try:
        line = sketch.offset_line(line_id, payload.distance, construction=payload.construction, reuse_points=not payload.linked)
    except (KeyError, ValueError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    group = _link_offset(sketch, [line_id], [line.id], payload.distance, payload.linked)
    return OffsetLineResponse(
        line=_line_response(sketch, line),
        start_point=_point_response(sketch, sketch.points[line.start_point_id]),
        end_point=_point_response(sketch, sketch.points[line.end_point_id]),
        offset_group=group,
    )


@router.post("/sketches/{sketch_id}/offset-chain", response_model=OffsetChainResponse, status_code=201)
def offset_chain(sketch_id: str, payload: OffsetChainRequest) -> OffsetChainResponse:
    """Offset Entities v2 (on-device feedback: "offset should allow the
    selection of multiple entities... if the origin lines are connected,
    the offset lines should be connected") - see `Sketch.offset_chain`'s
    own doc comment for the corner-joining algorithm and its v1 limits.
    404 for any entity id in the payload that doesn't exist; 400 for a
    non-Line/Arc entity id, a zero-length Line, a collapsing Arc radius,
    zero distance, or a join that collapsed an entity to a single Point."""
    sketch = _get_sketch_or_404(sketch_id)
    _refuse_origin_geometry(sketch, payload.entity_ids, "offset")
    try:
        results = sketch.offset_chain(payload.entity_ids, payload.distance, construction=payload.construction, reuse_points=not payload.linked)
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc

    lines: list[LineResponse] = []
    arcs: list[ArcResponse] = []
    seen_point_ids: set[str] = set()
    points: list[PointResponse] = []
    for entity in results:
        point_ids: tuple[str, str]
        if isinstance(entity, Line):
            lines.append(_line_response(sketch, entity))
            point_ids = (entity.start_point_id, entity.end_point_id)
        else:
            arcs.append(_arc_response(sketch, entity))
            point_ids = (entity.start_point_id, entity.end_point_id)
        for point_id in point_ids:
            if point_id in seen_point_ids:
                continue
            seen_point_ids.add(point_id)
            points.append(_point_response(sketch, sketch.points[point_id]))
    # `offset_chain` returns one result per requested id, in the request's order (a repeated id is offset once).
    group = _link_offset(sketch, list(dict.fromkeys(payload.entity_ids)), [entity.id for entity in results], payload.distance, payload.linked)
    return OffsetChainResponse(lines=lines, arcs=arcs, points=points, offset_group=group)


@router.post("/sketches/{sketch_id}/circles", response_model=CircleResponse, status_code=201)
def create_circle(sketch_id: str, payload: CircleCreate) -> CircleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        circle = sketch.add_circle(
            payload.center_point_id,
            payload.radius_point_id,
            radius=payload.radius,
            angle=payload.angle,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, circle.id, payload)
    return _circle_response(sketch, circle)


@router.get("/sketches/{sketch_id}/circles", response_model=list[CircleResponse])
def list_circles(sketch_id: str) -> list[CircleResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_circle_response(sketch, circle) for circle in sketch.circles()]


@router.get("/sketches/{sketch_id}/circles/{circle_id}", response_model=CircleResponse)
def get_circle(sketch_id: str, circle_id: str) -> CircleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _circle_response(sketch, _get_circle_or_404(sketch, circle_id))


@router.patch("/sketches/{sketch_id}/circles/{circle_id}", response_model=CircleResponse)
def update_circle(sketch_id: str, circle_id: str, payload: CircleUpdate) -> CircleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    circle = _get_circle_or_404(sketch, circle_id)
    if payload.construction is not None:
        circle.construction = payload.construction
    return _circle_response(sketch, circle)


@router.delete("/sketches/{sketch_id}/circles/{circle_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_circle(sketch_id: str, circle_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_circle_or_404(sketch, circle_id)
    _dissolve_offsets_touching(sketch, circle_id)
    pruned_point_ids = sketch.delete_circle(circle_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/circles/{circle_id}/trim", response_model=CircleTrimResponse)
def trim_circle(sketch_id: str, circle_id: str, payload: CircleTrimRequest) -> CircleTrimResponse:
    """On-device feedback ("trim/extend should work on circles curves and
    splines"): see `Sketch.trim_circle`'s own doc comment - converts
    [circle_id] into an Arc excluding whichever segment was clicked. 404
    for a missing Circle; 422 specifically for `NoIntersectionFoundError`
    (fewer than 2 real crossings found - nothing to trim against, a real
    expected outcome, not a client error)."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_circle_or_404(sketch, circle_id)
    dissolved = _dissolve_offsets_touching(sketch, circle_id)
    try:
        arc, pruned_point_ids = sketch.trim_circle(circle_id, payload.click_x, payload.click_y)
    except NoIntersectionFoundError as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (KeyError, ValueError) as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    follow_trimmed(sketch, circle_id, [arc.id], (payload.click_x, payload.click_y))
    return CircleTrimResponse(arc=_arc_response(sketch, arc), pruned_point_ids=pruned_point_ids)


@router.post(
    "/sketches/{sketch_id}/circles/{circle_id}/offset", response_model=OffsetCircleResponse, status_code=201
)
def offset_circle(sketch_id: str, circle_id: str, payload: OffsetRequest) -> OffsetCircleResponse:
    """Offset Entities' Circle-shaped sibling to `offset_line` - see
    `Sketch.offset_circle`'s own doc comment. 404 for a missing Circle;
    every `ValueError` (zero distance, resulting radius <= 0) is a 400."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_circle_or_404(sketch, circle_id)
    try:
        circle = sketch.offset_circle(circle_id, payload.distance, construction=payload.construction)
    except (KeyError, ValueError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    group = _link_offset(sketch, [circle_id], [circle.id], payload.distance, payload.linked)
    return OffsetCircleResponse(
        circle=_circle_response(sketch, circle),
        radius_point=_point_response(sketch, sketch.points[circle.radius_point_id]),
        offset_group=group,
    )


@router.post("/sketches/{sketch_id}/arcs", response_model=ArcResponse, status_code=201)
def create_arc(sketch_id: str, payload: ArcCreate) -> ArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        arc = sketch.add_arc(
            payload.center_point_id,
            payload.start_point_id,
            payload.end_point_id,
            end_angle=payload.end_angle,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, arc.id, payload)
    return _arc_response(sketch, arc)


@router.get("/sketches/{sketch_id}/arcs", response_model=list[ArcResponse])
def list_arcs(sketch_id: str) -> list[ArcResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_arc_response(sketch, arc) for arc in sketch.arcs()]


@router.get("/sketches/{sketch_id}/arcs/{arc_id}", response_model=ArcResponse)
def get_arc(sketch_id: str, arc_id: str) -> ArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _arc_response(sketch, _get_arc_or_404(sketch, arc_id))


@router.patch("/sketches/{sketch_id}/arcs/{arc_id}", response_model=ArcResponse)
def update_arc(sketch_id: str, arc_id: str, payload: ArcUpdate) -> ArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    arc = _get_arc_or_404(sketch, arc_id)
    if payload.construction is not None:
        arc.construction = payload.construction
    return _arc_response(sketch, arc)


@router.delete("/sketches/{sketch_id}/arcs/{arc_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_arc(sketch_id: str, arc_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_arc_or_404(sketch, arc_id)
    _dissolve_offsets_touching(sketch, arc_id)
    pruned_point_ids = sketch.delete_arc(arc_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/arcs/{arc_id}/trim", response_model=ArcTrimResponse)
def trim_arc(sketch_id: str, arc_id: str, payload: ArcTrimRequest) -> ArcTrimResponse:
    """On-device feedback ("trim/extend should work on circles curves and
    splines"): see `Sketch.trim_or_extend_arc`'s own doc comment - mirrors
    `POST .../lines/{line_id}/trim` exactly, just for an Arc's own start/
    end Point. 404 for a missing Point/Arc; 422 specifically for
    `NoIntersectionFoundError`; every other `ValueError` (invalid endpoint,
    degenerate arc) stays the usual 400."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_arc_or_404(sketch, arc_id)
    _get_point_or_404(sketch, payload.moved_point_id)
    dissolved = _dissolve_offsets_touching(sketch, arc_id)
    try:
        arc, moved_point, created_new_point = sketch.trim_or_extend_arc(arc_id, payload.moved_point_id)
    except NoIntersectionFoundError as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (KeyError, ValueError) as exc:
        _undissolve(sketch, dissolved)
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return ArcTrimResponse(
        arc=_arc_response(sketch, arc),
        moved_point=_point_response(sketch, moved_point),
        created_new_point=created_new_point,
    )


@router.post("/sketches/{sketch_id}/arcs/{arc_id}/offset", response_model=OffsetArcResponse, status_code=201)
def offset_arc(sketch_id: str, arc_id: str, payload: OffsetRequest) -> OffsetArcResponse:
    """Offset Entities' Arc-shaped sibling to `offset_circle` - see
    `Sketch.offset_arc`'s own doc comment. 404 for a missing Arc; every
    `ValueError` (zero distance, resulting radius <= 0) is a 400."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_arc_or_404(sketch, arc_id)
    try:
        arc = sketch.offset_arc(arc_id, payload.distance, construction=payload.construction, reuse_points=not payload.linked)
    except (KeyError, ValueError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    group = _link_offset(sketch, [arc_id], [arc.id], payload.distance, payload.linked)
    return OffsetArcResponse(
        arc=_arc_response(sketch, arc),
        start_point=_point_response(sketch, sketch.points[arc.start_point_id]),
        end_point=_point_response(sketch, sketch.points[arc.end_point_id]),
        offset_group=group,
    )


@router.post("/sketches/{sketch_id}/ellipses", response_model=EllipseResponse, status_code=201)
def create_ellipse(sketch_id: str, payload: EllipseCreate) -> EllipseResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        ellipse = sketch.add_ellipse(
            payload.center_point_id,
            payload.major_point_id,
            major_radius=payload.major_radius,
            angle=payload.angle,
            minor_radius=payload.minor_radius,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, ellipse.id, payload)
    return _ellipse_response(sketch, ellipse)


@router.get("/sketches/{sketch_id}/ellipses", response_model=list[EllipseResponse])
def list_ellipses(sketch_id: str) -> list[EllipseResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_ellipse_response(sketch, ellipse) for ellipse in sketch.ellipses()]


@router.get("/sketches/{sketch_id}/ellipses/{ellipse_id}", response_model=EllipseResponse)
def get_ellipse(sketch_id: str, ellipse_id: str) -> EllipseResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _ellipse_response(sketch, _get_ellipse_or_404(sketch, ellipse_id))


@router.patch("/sketches/{sketch_id}/ellipses/{ellipse_id}", response_model=EllipseResponse)
def update_ellipse(sketch_id: str, ellipse_id: str, payload: EllipseUpdate) -> EllipseResponse:
    sketch = _get_sketch_or_404(sketch_id)
    ellipse = _get_ellipse_or_404(sketch, ellipse_id)
    if payload.construction is not None:
        ellipse.construction = payload.construction
    return _ellipse_response(sketch, ellipse)


@router.delete("/sketches/{sketch_id}/ellipses/{ellipse_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_ellipse(sketch_id: str, ellipse_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_ellipse_or_404(sketch, ellipse_id)
    pruned_point_ids = sketch.delete_ellipse(ellipse_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/ellipses/{ellipse_id}/trim", response_model=EllipseTrimResponse)
def trim_ellipse(sketch_id: str, ellipse_id: str, payload: EllipseTrimRequest) -> EllipseTrimResponse:
    """`trim_circle`'s Ellipse-shaped sibling: see `Sketch.trim_ellipse`'s
    own doc comment - converts [ellipse_id] into an EllipseArc excluding
    whichever segment was clicked. 404 for a missing Ellipse; 422
    specifically for `NoIntersectionFoundError` (fewer than 2 real
    crossings found - nothing to trim against, a real expected outcome,
    not a client error)."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_ellipse_or_404(sketch, ellipse_id)
    try:
        ellipse_arc, pruned_point_ids = sketch.trim_ellipse(ellipse_id, payload.click_x, payload.click_y)
    except NoIntersectionFoundError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (KeyError, ValueError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    follow_trimmed(sketch, ellipse_id, [ellipse_arc.id], (payload.click_x, payload.click_y))
    return EllipseTrimResponse(
        ellipse_arc=_ellipse_arc_response(sketch, ellipse_arc), pruned_point_ids=pruned_point_ids
    )


@router.post("/sketches/{sketch_id}/ellipse-arcs", response_model=EllipseArcResponse, status_code=201)
def create_ellipse_arc(sketch_id: str, payload: EllipseArcCreate) -> EllipseArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        ellipse_arc = sketch.add_ellipse_arc(
            payload.center_point_id,
            payload.major_point_id,
            payload.minor_radius,
            payload.start_angle,
            payload.end_angle,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, ellipse_arc.id, payload)
    return _ellipse_arc_response(sketch, ellipse_arc)


@router.get("/sketches/{sketch_id}/ellipse-arcs", response_model=list[EllipseArcResponse])
def list_ellipse_arcs(sketch_id: str) -> list[EllipseArcResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_ellipse_arc_response(sketch, ellipse_arc) for ellipse_arc in sketch.ellipse_arcs()]


@router.get("/sketches/{sketch_id}/ellipse-arcs/{ellipse_arc_id}", response_model=EllipseArcResponse)
def get_ellipse_arc(sketch_id: str, ellipse_arc_id: str) -> EllipseArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _ellipse_arc_response(sketch, _get_ellipse_arc_or_404(sketch, ellipse_arc_id))


@router.patch("/sketches/{sketch_id}/ellipse-arcs/{ellipse_arc_id}", response_model=EllipseArcResponse)
def update_ellipse_arc(sketch_id: str, ellipse_arc_id: str, payload: EllipseArcUpdate) -> EllipseArcResponse:
    sketch = _get_sketch_or_404(sketch_id)
    ellipse_arc = _get_ellipse_arc_or_404(sketch, ellipse_arc_id)
    if payload.construction is not None:
        ellipse_arc.construction = payload.construction
    return _ellipse_arc_response(sketch, ellipse_arc)


@router.delete("/sketches/{sketch_id}/ellipse-arcs/{ellipse_arc_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_ellipse_arc(sketch_id: str, ellipse_arc_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_ellipse_arc_or_404(sketch, ellipse_arc_id)
    pruned_point_ids = sketch.delete_ellipse_arc(ellipse_arc_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/polygons", response_model=PolygonResponse, status_code=201)
def create_polygon(sketch_id: str, payload: PolygonCreate) -> PolygonResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        polygon = sketch.add_polygon(
            payload.center_point_id,
            payload.first_vertex_point_id,
            payload.sides,
            construction=payload.construction,
            reference_circles=payload.reference_circles,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, polygon.id, payload)
    return _polygon_response(sketch, polygon)


@router.get("/sketches/{sketch_id}/polygons", response_model=list[PolygonResponse])
def list_polygons(sketch_id: str) -> list[PolygonResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_polygon_response(sketch, polygon) for polygon in sketch.polygons()]


@router.get("/sketches/{sketch_id}/polygons/{polygon_id}", response_model=PolygonResponse)
def get_polygon(sketch_id: str, polygon_id: str) -> PolygonResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _polygon_response(sketch, _get_polygon_or_404(sketch, polygon_id))


@router.patch("/sketches/{sketch_id}/polygons/{polygon_id}", response_model=PolygonResponse)
def update_polygon(sketch_id: str, polygon_id: str, payload: PolygonUpdate) -> PolygonResponse:
    sketch = _get_sketch_or_404(sketch_id)
    polygon = _get_polygon_or_404(sketch, polygon_id)
    if payload.construction is not None:
        polygon.construction = payload.construction
    return _polygon_response(sketch, polygon)


@router.delete("/sketches/{sketch_id}/polygons/{polygon_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_polygon(sketch_id: str, polygon_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_polygon_or_404(sketch, polygon_id)
    _dissolve_offsets_touching(sketch, polygon_id)
    pruned_point_ids = sketch.delete_polygon(polygon_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/polygons/{polygon_id}/collapse", status_code=204)
def collapse_polygon(sketch_id: str, polygon_id: str) -> None:
    """On-device feedback ("if an entity from a rectangle, slot, polygon
    is deleted it should collapse into lines and constraints"): removes
    only the Polygon bookkeeping record, leaving its own Lines/Points/
    Constraints exactly as they are - see Sketch.collapse_polygon's own
    docstring. Called by the client whenever one of a Polygon's own Lines/
    vertex Points is deleted directly, in place of the full cascading
    delete_polygon above."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_polygon_or_404(sketch, polygon_id)
    sketch.collapse_polygon(polygon_id)


@router.post("/sketches/{sketch_id}/slots", response_model=SlotResponse, status_code=201)
def create_slot(sketch_id: str, payload: SlotCreate) -> SlotResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        slot = sketch.add_slot(
            payload.center1_point_id,
            payload.center2_point_id,
            payload.radius,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, slot.id, payload)
    return _slot_response(sketch, slot)


@router.get("/sketches/{sketch_id}/slots", response_model=list[SlotResponse])
def list_slots(sketch_id: str) -> list[SlotResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_slot_response(sketch, slot) for slot in sketch.slots()]


@router.get("/sketches/{sketch_id}/slots/{slot_id}", response_model=SlotResponse)
def get_slot(sketch_id: str, slot_id: str) -> SlotResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _slot_response(sketch, _get_slot_or_404(sketch, slot_id))


@router.patch("/sketches/{sketch_id}/slots/{slot_id}", response_model=SlotResponse)
def update_slot(sketch_id: str, slot_id: str, payload: SlotUpdate) -> SlotResponse:
    sketch = _get_sketch_or_404(sketch_id)
    slot = _get_slot_or_404(sketch, slot_id)
    if payload.construction is not None:
        slot.construction = payload.construction
    return _slot_response(sketch, slot)


@router.delete("/sketches/{sketch_id}/slots/{slot_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_slot(sketch_id: str, slot_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_slot_or_404(sketch, slot_id)
    _dissolve_offsets_touching(sketch, slot_id)
    pruned_point_ids = sketch.delete_slot(slot_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/slots/{slot_id}/collapse", status_code=204)
def collapse_slot(sketch_id: str, slot_id: str) -> None:
    """[collapse_polygon]'s counterpart for Slot - see that endpoint's own
    doc comment."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_slot_or_404(sketch, slot_id)
    sketch.collapse_slot(slot_id)


@router.post("/sketches/{sketch_id}/rectangles", response_model=RectangleResponse, status_code=201)
def create_rectangle(sketch_id: str, payload: RectangleCreate) -> RectangleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        rectangle = sketch.add_rectangle(
            payload.corner_point_ids,
            axis_aligned=payload.axis_aligned,
            construction=payload.construction,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, rectangle.id, payload)
    return _rectangle_response(sketch, rectangle)


@router.get("/sketches/{sketch_id}/rectangles", response_model=list[RectangleResponse])
def list_rectangles(sketch_id: str) -> list[RectangleResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_rectangle_response(sketch, rectangle) for rectangle in sketch.rectangles()]


@router.get("/sketches/{sketch_id}/rectangles/{rectangle_id}", response_model=RectangleResponse)
def get_rectangle(sketch_id: str, rectangle_id: str) -> RectangleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _rectangle_response(sketch, _get_rectangle_or_404(sketch, rectangle_id))


@router.patch("/sketches/{sketch_id}/rectangles/{rectangle_id}", response_model=RectangleResponse)
def update_rectangle(sketch_id: str, rectangle_id: str, payload: RectangleUpdate) -> RectangleResponse:
    sketch = _get_sketch_or_404(sketch_id)
    rectangle = _get_rectangle_or_404(sketch, rectangle_id)
    if payload.construction is not None:
        rectangle.construction = payload.construction
    return _rectangle_response(sketch, rectangle)


@router.delete("/sketches/{sketch_id}/rectangles/{rectangle_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_rectangle(sketch_id: str, rectangle_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_rectangle_or_404(sketch, rectangle_id)
    _dissolve_offsets_touching(sketch, rectangle_id)
    pruned_point_ids = sketch.delete_rectangle(rectangle_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.post("/sketches/{sketch_id}/rectangles/{rectangle_id}/collapse", status_code=204)
def collapse_rectangle(sketch_id: str, rectangle_id: str) -> None:
    """[collapse_polygon]'s counterpart for Rectangle - see that endpoint's
    own doc comment."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_rectangle_or_404(sketch, rectangle_id)
    sketch.collapse_rectangle(rectangle_id)


@router.post("/sketches/{sketch_id}/splines", response_model=SplineResponse, status_code=201)
def create_spline(sketch_id: str, payload: SplineCreate) -> SplineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    try:
        spline = sketch.add_spline(payload.through_point_ids, construction=payload.construction)
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, spline.id, payload)
    return _spline_response(sketch, spline)


@router.get("/sketches/{sketch_id}/splines", response_model=list[SplineResponse])
def list_splines(sketch_id: str) -> list[SplineResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_spline_response(sketch, spline) for spline in sketch.splines()]


@router.get("/sketches/{sketch_id}/splines/{spline_id}", response_model=SplineResponse)
def get_spline(sketch_id: str, spline_id: str) -> SplineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _spline_response(sketch, _get_spline_or_404(sketch, spline_id))


@router.patch("/sketches/{sketch_id}/splines/{spline_id}", response_model=SplineResponse)
def update_spline(sketch_id: str, spline_id: str, payload: SplineUpdate) -> SplineResponse:
    sketch = _get_sketch_or_404(sketch_id)
    spline = _get_spline_or_404(sketch, spline_id)
    if payload.construction is not None:
        spline.construction = payload.construction
    return _spline_response(sketch, spline)


@router.delete("/sketches/{sketch_id}/splines/{spline_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_spline(sketch_id: str, spline_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_spline_or_404(sketch, spline_id)
    pruned_point_ids = sketch.delete_spline(spline_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


@router.get("/text-fonts", response_model=list[TextFontResponse])
def list_text_fonts() -> list[TextFontResponse]:
    """The fonts a Text can have, in the order to show them."""
    return [
        TextFontResponse(name=family.name, group=family.group, bold=family.bold is not None, italic=family.italic is not None)
        for family in FONT_ALLOWLIST.values()
    ]


def _refuse_undrawable_text(style: TextStyle, *, allow_missing: bool = False) -> None:
    """422 for a bold or italic the font does not have, and (unless `allow_missing`) for characters no font has."""
    try:
        missing = lay_out(style).missing
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    if missing and not allow_missing:
        detail = {"type": "text_unsupported_characters", "characters": list(missing), "message": f"This font has no {', '.join(missing)}."}
        raise HTTPException(status_code=422, detail=detail)


def _refuse_text_path(sketch: Sketch, text: TextEntity) -> None:
    """422 for curves that are not joined, or are none, and for what a text on a curve cannot have."""
    if path_of(sketch, text) is None:
        detail = {"type": "text_path_not_joined", "message": "A text can only follow curves that are joined end to end."}
        raise HTTPException(status_code=422, detail=detail)
    if text.mirrored:
        raise HTTPException(status_code=422, detail="A text that follows a curve cannot be mirrored")
    if "\n" in text.content:
        raise HTTPException(status_code=422, detail="A text that follows a curve has only one line")


def _text_from(sketch: Sketch, payload: TextCreate) -> TextEntity:
    """The Text that `payload` describes, not in the sketch yet."""
    if payload.anchor_point_id not in sketch.points:
        raise HTTPException(status_code=404, detail="A point it uses is no longer in the sketch")
    text = TextEntity(id="", **payload.model_dump(exclude={"number"}))
    _refuse_undrawable_text(text.style(), allow_missing=payload.number is not None)
    if text.path_entity_ids and payload.number is None:  # an undo brings back a text whose curve is gone, too
        _refuse_text_path(sketch, text)
    return text


@router.post("/sketches/{sketch_id}/texts", response_model=TextResponse, status_code=201)
def create_text(sketch_id: str, payload: TextCreate) -> TextResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _text_from(sketch, payload)
    text = sketch.add_text(**payload.model_dump(exclude={"number"}))
    _restore_number(sketch, text.id, payload)
    return _text_response(sketch, text)


@router.get("/sketches/{sketch_id}/texts", response_model=list[TextResponse])
def list_texts(sketch_id: str) -> list[TextResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_text_response(sketch, text) for text in sketch.texts()]


@router.get("/sketches/{sketch_id}/texts/{text_id}", response_model=TextResponse)
def get_text(sketch_id: str, text_id: str) -> TextResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _text_response(sketch, _get_text_or_404(sketch, text_id))


@router.patch("/sketches/{sketch_id}/texts/{text_id}", response_model=TextResponse)
def update_text(sketch_id: str, text_id: str, payload: TextUpdate) -> TextResponse:
    sketch = _get_sketch_or_404(sketch_id)
    text = _get_text_or_404(sketch, text_id)
    changes = payload.model_dump(exclude_none=True)
    # Only when these change: a file may hold a text this server cannot draw all of, which can still be turned or resized.
    changed = dataclasses.replace(text, **changes)
    if changes.keys() & {"content", "font", "bold", "italic"}:
        _refuse_undrawable_text(changed.style())
    # A text whose curve has been deleted still names it, and is straight: it may have all that a straight one may.
    if changes.get("path_entity_ids") or (changes.keys() & {"content", "mirrored"} and path_of(sketch, changed)):
        _refuse_text_path(sketch, changed)
    for name, value in changes.items():
        setattr(text, name, value)
    return _text_response(sketch, text)


@router.delete("/sketches/{sketch_id}/texts/{text_id}", response_model=DeleteEntityResponse, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_text(sketch_id: str, text_id: str) -> DeleteEntityResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_text_or_404(sketch, text_id)
    pruned_point_ids = sketch.delete_text(text_id)
    return DeleteEntityResponse(pruned_point_ids=pruned_point_ids)


def _text_preview(sketch: Sketch, text: TextEntity) -> TextPreviewResponse:
    where = placed_text(sketch, text)

    def placed(local: tuple[float, float]) -> tuple[float, float]:
        return place_local_point(where.x, where.y, where.rotation_degrees, local[0], local[1])

    try:
        contours, box = text_to_polygons(where.style), lay_out(where.style).box
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    place = place_on_path(sketch, text)
    return TextPreviewResponse(
        contours=[
            TextContourResponse(
                outer=[placed(p) for p in outer],
                holes=[[placed(p) for p in hole] for hole in holes],
            )
            for outer, holes in contours
        ],
        box=[placed(corner) for corner in box] if box else None,
        path_place=TextPathPlaceResponse(entity_id=place[0], x=place[1], y=place[2]) if place else None,
    )


@router.get("/sketches/{sketch_id}/texts/{text_id}/preview", response_model=TextPreviewResponse)
def get_text_preview(sketch_id: str, text_id: str) -> TextPreviewResponse:
    """Every contour of `text_id`'s own current outline, already positioned
    per its anchor Point/rotation, in sketch-local `(x, y)` - see the Text
    tool's own scoping notes: no font-outline renderer belongs in the
    client, so it fetches/caches/draws this real server-tessellated
    outline instead of approximating one itself. The
    client is expected to call this once per change of the text
    and cache the result locally, not poll it."""
    sketch = _get_sketch_or_404(sketch_id)
    return _text_preview(sketch, _get_text_or_404(sketch, text_id))


@router.post("/sketches/{sketch_id}/texts/preview", response_model=TextPreviewResponse)
def preview_new_text(sketch_id: str, payload: TextCreate) -> TextPreviewResponse:
    """What `get_text_preview` would answer for a Text made with `payload`. Saves nothing."""
    sketch = _get_sketch_or_404(sketch_id)
    return _text_preview(sketch, _text_from(sketch, payload))


def _profile_detection_response(sketch: Sketch) -> ProfileDetectionResponse:
    result = detect_profile(sketch)
    has_closed_profile = result.status in (ProfileStatus.CLOSED_LOOP, ProfileStatus.MULTIPLE_LOOPS)
    open_status = detect_open_chain(sketch).status
    return ProfileDetectionResponse(
        status=result.status,
        detail=result.detail,
        profile=_profile_response(result.profile) if result.profile else None,
        branch_point_ids=result.branch_point_ids,
        loops=[_profile_response(loop) for loop in result.loops],
        open_chain=not has_closed_profile and open_status == OpenChainStatus.SINGLE_CHAIN,
        open_chain_ignored=has_closed_profile
        and open_status in (OpenChainStatus.SINGLE_CHAIN, OpenChainStatus.MULTIPLE_CHAINS),
    )


@router.get("/sketches/{sketch_id}/profile", response_model=ProfileDetectionResponse)
def get_profile(sketch_id: str) -> ProfileDetectionResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _profile_detection_response(sketch)


# Part 4a of docs/bug-report-2026-12-03-sketch-dof-plan.md: the create payloads that are dimensions (a value the user types); every other one is a
# relation. Says which message the clients show for a refused one ("kind" of the 422 `redundant_constraint`).
_DIMENSION_CREATE_TYPES = (
    DistanceConstraintCreate,
    AngleConstraintCreate,
    LineDistanceConstraintCreate,
    PointLineDistanceConstraintCreate,
    ArcLengthConstraintCreate,
    HorizontalAngleConstraintCreate,
    LineCircleDistanceConstraintCreate,
    CircleCircleDistanceConstraintCreate,
    PointCircleDistanceConstraintCreate,
    PointAngleConstraintCreate,
)

_REDUNDANT_MESSAGES = {
    "dimension": "Already defined by other dimensions or relations",
    "relation": "Already implied",
}


@router.post("/sketches/{sketch_id}/constraints", response_model=ConstraintResponse, status_code=201)
def create_constraint(sketch_id: str, payload: ConstraintCreate) -> ConstraintResponse:
    """Adds one constraint or dimension. Part 4a of docs/bug-report-2026-12-03-sketch-dof-plan.md: one the sketch already implies is refused,
    not added: `422 {"type": "redundant_constraint", "kind": "dimension" | "relation", "message"}`. Implied means (`app.sketch.redundancy`): the
    sketch converges with and without it, solving it in moves no Point, and the exact freedom counts at that solution are the same. Never on
    doubt (a lower bound), a conflict, or a constraint the solve moves geometry for. Not checked: a provisional dimension (a shape tool's placeholder, which
    the solver leaves out), and a create that carries `number` (an undo putting back a constraint the user deleted: the sketch had it before)."""
    sketch = _get_sketch_or_404(sketch_id)
    _refuse_constraint_on_origin_geometry(sketch, payload)
    if _checks_redundancy(payload):
        # The add itself is tried on a scratch copy first: it raises the same 404 / 400 the real add would, and the copy is the "after" sketch.
        after = copy.deepcopy(sketch)
        _add_constraint(after, payload)
        if check_redundancy(sketch, after).redundant:
            kind = "dimension" if isinstance(payload, _DIMENSION_CREATE_TYPES) else "relation"
            raise HTTPException(
                status_code=422,
                detail={"type": "redundant_constraint", "kind": kind, "message": _REDUNDANT_MESSAGES[kind]},
            )
    constraint = _add_constraint(sketch, payload)
    _restore_number(sketch, constraint.id, payload)
    return _constraint_response_with_label(sketch, constraint)


def _refuse_constraint_on_origin_geometry(sketch: Sketch, payload: ConstraintCreate) -> None:
    """An axis Line (docs/origin-scope.md 5.3) is usable in constraints as the infinite axis it stands for: Coincident / Point on Line, Collinear,
    Parallel, Perpendicular, Angle, a point-line distance, Symmetric about it. What depends on its stored length or ends is refused
    (`origin_geometry_locked`): Equal Length, a Midpoint on it, and anything naming a tip, which no client shows."""
    tips = sketch.origin_geometry_point_ids - ({sketch.origin_point_id} if sketch.origin_point_id else set())
    axis_lines = sketch.world_axis_line_ids
    if not tips and not axis_lines:
        return
    values = [getattr(payload, name) for name in type(payload).model_fields]
    named = [v for v in values if isinstance(v, str)] + [i for v in values if isinstance(v, list) for i in v if isinstance(i, str)]
    _refuse_origin_geometry(sketch, [v for v in named if v in tips], "constrained there")
    if isinstance(payload, (EqualLengthConstraintCreate, AtMidpointConstraintCreate)):
        _refuse_origin_geometry(sketch, [v for v in named if v in axis_lines], "given a length or a midpoint")


def _checks_redundancy(payload: ConstraintCreate) -> bool:
    """Whether `create_constraint` asks `app.sketch.redundancy` before adding `payload` (see its docstring for the two exceptions)."""
    if getattr(payload, "number", None) is not None:
        return False
    if isinstance(payload, DistanceConstraintCreate) and payload.provisional:
        return False
    return True


def _add_constraint(sketch: Sketch, payload: ConstraintCreate) -> Constraint:
    """`create_constraint`'s add, on `sketch` (the stored sketch, or a scratch copy for the redundancy check). Raises the route's 404 / 400."""
    try:
        if isinstance(payload, DistanceConstraintCreate):
            constraint = sketch.add_distance_constraint(
                payload.point_a_id,
                payload.point_b_id,
                payload.distance,
                payload.orientation,
                provisional=payload.provisional,
            )
            # A brand-new, real (non-provisional) dimension on an edge that
            # was never dimensioned before (as opposed to `update_constraint_
            # value` PATCHing an *existing* one) goes through this path
            # instead - e.g. the very first time a freshly-drawn Rectangle's
            # edge is dimensioned, there is no pre-existing DistanceConstraint
            # to PATCH, `create_distance_constraint` makes a new one outright.
            # Same "first dimension in the sketch" rule applies: see
            # `_scale_sketch_for_first_dimension`'s own doc comment.
            if not payload.provisional:
                has_other_dimension = bool(sketch.live_offset_groups()) or any(
                    cid != constraint.id and _is_length_dimension(other)
                    for cid, other in sketch.constraints.items()
                )
                if not has_other_dimension:
                    _scale_sketch_for_first_dimension(sketch, constraint, payload.distance)
        elif isinstance(payload, VerticalConstraintCreate):
            constraint = sketch.add_vertical_constraint(payload.line_id)
        elif isinstance(payload, HorizontalConstraintCreate):
            constraint = sketch.add_horizontal_constraint(payload.line_id)
        elif isinstance(payload, AngleConstraintCreate):
            constraint = sketch.add_angle_constraint(
                payload.line1_id, payload.line2_id, payload.angle_degrees, payload.quadrant
            )
        elif isinstance(payload, CoincidentConstraintCreate):
            constraint = sketch.add_coincident_constraint(payload.point_a_id, payload.point_b_id)
        elif isinstance(payload, ConcentricConstraintCreate):
            constraint = sketch.add_concentric_constraint(payload.entity1_id, payload.entity2_id)
        elif isinstance(payload, ParallelConstraintCreate):
            constraint = sketch.add_parallel_constraint(payload.line1_id, payload.line2_id)
        elif isinstance(payload, PerpendicularConstraintCreate):
            constraint = sketch.add_perpendicular_constraint(payload.line1_id, payload.line2_id)
        elif isinstance(payload, EqualLengthConstraintCreate):
            constraint = sketch.add_equal_length_constraint(payload.line1_id, payload.line2_id)
        elif isinstance(payload, CollinearConstraintCreate):
            constraint = sketch.add_collinear_constraint(payload.line1_id, payload.line2_id)
        elif isinstance(payload, LineDistanceConstraintCreate):
            constraint = sketch.add_line_distance_constraint(
                payload.line1_id, payload.line2_id, payload.distance
            )
        elif isinstance(payload, PointLineDistanceConstraintCreate):
            constraint = sketch.add_point_line_distance_constraint(
                payload.point_id, payload.line_id, payload.distance
            )
        elif isinstance(payload, AtMidpointConstraintCreate):
            constraint = sketch.add_at_midpoint_constraint(payload.point_id, payload.line_id)
        elif isinstance(payload, TangentConstraintCreate):
            constraint = sketch.add_tangent_constraint(payload.circle_or_arc_id, payload.line_id)
        elif isinstance(payload, CurveTangentConstraintCreate):
            constraint = sketch.add_curve_tangent_constraint(
                payload.entity1_id, payload.entity2_id, payload.shared_point_id
            )
        elif isinstance(payload, EqualRadiusConstraintCreate):
            constraint = sketch.add_equal_radius_constraint(
                payload.entity1_id, payload.entity2_id, radius2_point_id=payload.radius2_point_id
            )
        elif isinstance(payload, EqualRadiusPointsConstraintCreate):
            constraint = sketch.add_equal_radius_constraint_from_points(
                payload.center1_point_id,
                payload.radius1_point_id,
                payload.center2_point_id,
                payload.radius2_point_id,
            )
        elif isinstance(payload, PointOnLineConstraintCreate):
            constraint = sketch.add_point_on_line_constraint(payload.point_id, payload.line_id)
        elif isinstance(payload, PointOnCircleConstraintCreate):
            constraint = sketch.add_point_on_circle_constraint(
                payload.point_id, payload.circle_or_arc_id
            )
        elif isinstance(payload, PointOnEllipseConstraintCreate):
            constraint = sketch.add_point_on_ellipse_constraint(payload.point_id, payload.ellipse_id)
        elif isinstance(payload, FixedConstraintCreate):
            constraint = sketch.add_fixed_constraint(payload.entity_id)
        elif isinstance(payload, ArcLengthConstraintCreate):
            constraint = sketch.add_arc_length_constraint(payload.arc_id, payload.length)
        elif isinstance(payload, HorizontalAngleConstraintCreate):
            constraint = sketch.add_horizontal_angle_constraint(payload.line_id, payload.angle_degrees, payload.quadrant)
        elif isinstance(payload, LineCircleDistanceConstraintCreate):
            constraint = sketch.add_line_circle_distance_constraint(
                payload.line_id, payload.circle_or_arc_id, payload.distance, payload.side
            )
        elif isinstance(payload, CircleCircleDistanceConstraintCreate):
            constraint = sketch.add_circle_circle_distance_constraint(
                payload.entity1_id, payload.entity2_id, payload.distance, payload.side
            )
        elif isinstance(payload, PointCircleDistanceConstraintCreate):
            constraint = sketch.add_point_circle_distance_constraint(
                payload.point_id, payload.circle_or_arc_id, payload.distance, payload.side
            )
        elif isinstance(payload, PointAngleConstraintCreate):
            constraint = sketch.add_point_angle_constraint(
                payload.vertex_point_id, payload.point1_id, payload.point2_id, payload.angle_degrees, payload.quadrant
            )
        else:
            raise NotImplementedError(f"No constraint creation mapping for payload: {payload}")
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it refers to is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return constraint


@router.get("/sketches/{sketch_id}/constraints", response_model=list[ConstraintResponse])
def list_constraints(sketch_id: str) -> list[ConstraintResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_constraint_response_with_label(sketch, constraint) for constraint in sketch.constraints.values()]


@router.delete("/sketches/{sketch_id}/constraints/{constraint_id}", status_code=204, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_constraint(sketch_id: str, constraint_id: str) -> None:
    sketch = _get_sketch_or_404(sketch_id)
    _get_constraint_or_404(sketch, constraint_id)
    del sketch.constraints[constraint_id]
    sketch.label_placements.pop(constraint_id, None)
    sketch.label_shows.pop(constraint_id, None)
    # Phase 2.3: the last dimension / constraint on a reference helper (a pinned corner, edge or hole made only to point the sketch at the part) takes the
    # helper with it, so nothing orphaned is left behind. A sketch with no helpers is untouched.
    sketch.prune_unused_reference_helpers()


@router.put("/sketches/{sketch_id}/constraints/{constraint_id}/label", status_code=204)
def put_constraint_label(sketch_id: str, constraint_id: str, payload: LabelPlacementUpdate) -> None:
    """Saves where the user put a dimension's label. Never re-solves: the solver does not see it."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_constraint_or_404(sketch, constraint_id)
    record = payload.model_dump(exclude_none=True)
    # F4 / decision 10: `show` is part of the label record but kept apart from the placement numbers, and the two are independent: a PUT with placement numbers
    # replaces the placement (as it always did) and leaves `show` alone unless it carries one, so a client that only knows placements never wipes the choice; a
    # PUT with only `show` changes just that.
    show = record.pop("show", None)
    if record:
        sketch.label_placements[constraint_id] = record
    if show is not None:
        sketch.label_shows[constraint_id] = show


@router.delete("/sketches/{sketch_id}/constraints/{constraint_id}/label", status_code=204)
def delete_constraint_label(sketch_id: str, constraint_id: str) -> None:
    """Puts a dimension's label back in its default place. The `show` choice (radius / diameter, semi / full) is kept: it is how the value is read, not where."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_constraint_or_404(sketch, constraint_id)
    sketch.label_placements.pop(constraint_id, None)


def _is_length_dimension(constraint: Constraint) -> bool:
    """True for a Constraint that pins a real-world *size* - as opposed to a
    purely geometric relationship (Parallel, Coincident, ...) or an angle
    (which fixes a shape's proportions but never its absolute scale). Used
    to decide whether a DistanceConstraint about to be confirmed is the
    sketch's *first* size reference (see `_scale_sketch_for_first_
    dimension`) - a provisional DistanceConstraint doesn't count (see that
    class's own doc comment: it's a shape tool's own placement rigidity,
    not a user-confirmed dimension)."""
    if isinstance(constraint, DistanceConstraint):
        return not constraint.provisional
    return isinstance(constraint, (LineDistanceConstraint, PointLineDistanceConstraint, ArcLengthConstraint, PointCircleDistanceConstraint, CircleCircleDistanceConstraint, LineCircleDistanceConstraint))


def _scale_sketch_for_first_dimension(
    sketch: Sketch, constraint: DistanceConstraint, new_distance: float
) -> None:
    """Called instead of `_reseed_distance_constraint_free_point` whenever
    `constraint` is (about to become) the only length-defining dimension in
    the sketch (see `_is_length_dimension`) - every Point in it was drawn at
    an arbitrary freehand size with no real-world scale behind it yet.
    Moving just `point_b` to the new value (the ordinary reseed) would leave
    every other, still-freehand, entity at its old size: one edge snapping
    to its real dimension while the rest of the sketch stays comically tiny
    or huge next to it. Instead this scales every Point in the sketch
    uniformly about `point_a` (which stays fixed) by `new_distance /
    <current measured value along this constraint's own orientation>`, so
    the whole drawing grows or shrinks together and keeps looking
    proportionally the same it did on screen - the sketch-space equivalent
    of "this edge is 4m, so the rest of what I drew must be to the same
    scale" rather than "this one edge is 4m and everything else is still
    whatever size my mouse happened to draw it at".

    Every other constraint's own recorded distance (see the loop below) and
    every Text entity's font `size` are scaled by the same factor, so
    nothing sharing this sketch is left referring to its pre-scale size.

    Falls back to the ordinary single-point reseed when either endpoint is
    a Point this function must not move: one `Sketch.is_point_locked` (an
    external reference pinned to a Body vertex/edge and refreshed from
    OCCT, or covered by a user-authored FixedConstraint - neither is
    freehand-editable) or the sketch origin. There is no "whole freehand
    sketch" scale to establish against a dimension anchored to something
    outside the sketch's own control.

    Calls `sketch.is_point_locked` rather than re-deriving its own locked-
    point set (as this used to) - a prior hand-copied version here (`fixed_
    ids = external_references only, plus origin`) silently missed Points
    pinned by the since-removed `pinned_point_ids`/now `FixedConstraint`,
    so a sketch's first real dimension landing on a converted, pinned
    Circle/Arc centre could wrongly trigger the whole-sketch uniform scale
    instead of this fallback. `is_point_locked` is the single canonical
    predicate specifically to prevent this class of drift happening again.

    A no-op (same as the reseed it replaces) when the current measured
    value is exactly zero - no direction/ratio to scale by in that
    degenerate case.
    """
    point_a = sketch.points.get(constraint.point_a_id)
    point_b = sketch.points.get(constraint.point_b_id)
    if point_a is None or point_b is None:
        return

    def is_fixed(point_id: str) -> bool:
        return point_id in sketch.origin_geometry_point_ids or sketch.is_point_locked(point_id)

    if is_fixed(constraint.point_a_id) or is_fixed(constraint.point_b_id):
        _reseed_distance_constraint_free_point(sketch, constraint, new_distance)
        return

    dx = point_b.x - point_a.x
    dy = point_b.y - point_a.y
    if constraint.orientation == "horizontal":
        current_distance = abs(dx)
    elif constraint.orientation == "vertical":
        current_distance = abs(dy)
    else:
        current_distance = math.hypot(dx, dy)
    if current_distance == 0:
        return

    scale = new_distance / current_distance
    anchor_x, anchor_y = point_a.x, point_a.y
    for point_id, point in sketch.points.items():
        if is_fixed(point_id):
            continue
        point.x = anchor_x + (point.x - anchor_x) * scale
        point.y = anchor_y + (point.y - anchor_y) * scale

    # Every *other* dimension's own recorded value (confirmed or still-
    # provisional - e.g. an Ellipse's un-confirmed major-axis constraint
    # while its minor axis is the one being confirmed here) must scale by
    # the same factor, or it goes stale relative to the geometry that just
    # moved under it: uniform scaling about a shared anchor changes every
    # pairwise distance by exactly `scale`, so this is exact, not an
    # approximation.
    for other in sketch.constraints.values():
        if other is constraint:
            continue
        if isinstance(other, (DistanceConstraint, LineDistanceConstraint, PointLineDistanceConstraint)):
            other.distance *= scale

    for entity in sketch.entities.values():
        if isinstance(entity, TextEntity):
            entity.size = min(max(entity.size * scale, MIN_SIZE), MAX_SIZE)


def _reseed_distance_constraint_free_point(
    sketch: Sketch, constraint: DistanceConstraint, new_distance: float
) -> None:
    """On-device feedback: py-slvs's `addPointsDistance` is a squared-distance
    equation with two mirror-symmetric roots either side of `point_a` -
    `update_constraint_value`'s solve seeds each Point from its *current*
    stored x/y (see `_PySlvsBuilder.point2d`) with neither point anchored, so
    it normally converges back to the same side the two Points already sit
    on - but whenever their current separation (on the constrained axis, for
    "horizontal"/"vertical"; on both, for "linear") is small enough that
    floating-point noise dominates the direction, the solve can converge to
    the *other* mirror root instead, flipping which side of `point_a`
    `point_b` ends up on. Reported on-device as a dimension's value
    "changing polarity" on confirm, "only some of the time" - exactly the
    near-degenerate-seed signature.

    Fixes this by re-seeding `point_b`'s stored position, before the solve
    ever runs, to sit at exactly `new_distance` along the *current* direction
    from `point_a` to `point_b` - the solve then starts already on the
    correct side (a much better initial guess than the old, possibly
    near-zero, separation), so Newton's method converges back there instead
    of the arbitrary opposite one. A no-op when the current separation is
    exactly zero - genuinely no "side" to preserve in that case, not a
    regression, since no seed choice can resolve that either.
    """
    point_a = sketch.points.get(constraint.point_a_id)
    point_b = sketch.points.get(constraint.point_b_id)
    if point_a is None or point_b is None:
        return

    def is_fixed(point_id: str) -> bool:
        return point_id in sketch.origin_geometry_point_ids or sketch.is_point_locked(point_id)

    # Only a free end may be moved: a Point pinned to the part (an external reference, a Fix, the origin) stays exactly where it is, and when the pinned end is
    # `point_b` the free `point_a` is the one re-seeded (towards / away from it). Both pinned: nothing to move, the solve reports whether it holds.
    if is_fixed(constraint.point_b_id):
        if is_fixed(constraint.point_a_id):
            return
        anchor, mover, mover_id = point_b, point_a, constraint.point_a_id
    else:
        anchor, mover, mover_id = point_a, point_b, constraint.point_b_id
    before = (mover.x, mover.y)
    if constraint.orientation == "horizontal":
        dx = mover.x - anchor.x
        if dx == 0:
            return
        mover.x = anchor.x + math.copysign(new_distance, dx)
    elif constraint.orientation == "vertical":
        dy = mover.y - anchor.y
        if dy == 0:
            return
        mover.y = anchor.y + math.copysign(new_distance, dy)
    else:
        dx = mover.x - anchor.x
        dy = mover.y - anchor.y
        current_distance = math.hypot(dx, dy)
        if current_distance == 0:
            return
        scale = new_distance / current_distance
        mover.x = anchor.x + dx * scale
        mover.y = anchor.y + dy * scale
    # A Circle whose centre was just moved takes its rim points with it, so the solve starts from the whole circle in its new place rather than dragging
    # the centre away from a radius point left behind (which let the centre drift sideways).
    shift_x, shift_y = mover.x - before[0], mover.y - before[1]
    for circle in sketch.circles():
        if circle.center_point_id != mover_id:
            continue
        for follower_id in [circle.radius_point_id, *circle.cardinal_point_ids]:
            follower = sketch.points.get(follower_id)
            if follower is not None and not is_fixed(follower_id):
                follower.x += shift_x
                follower.y += shift_y


def _signed_line_distance_value(sketch: Sketch, line1_start_id: str, line1_end_id: str, other_point_id: str) -> float:
    """See `_signed_point_line_distance`'s own doc comment (models.py): a
    PATCH to an existing LineDistanceConstraint/PointLineDistanceConstraint
    carries the same always-positive magnitude `add_line_distance_
    constraint`/`add_point_line_distance_constraint` already have to sign-
    correct at creation - preserve the same current side here too, rather
    than trusting `payload.value` outright."""
    return _signed_point_line_distance(
        sketch.points[other_point_id], sketch.points[line1_start_id], sketch.points[line1_end_id]
    )


def _is_ellipse_axis_constraint(sketch: Sketch, constraint_id: str) -> bool:
    return any(
        constraint_id in (e.major_constraint_id, e.minor_constraint_id)
        for e in (*sketch.ellipses(), *sketch.ellipse_arcs())
    )


def _clamp_ellipse_arc_axis_value(sketch: Sketch, constraint_id: str, value: float) -> float:
    """Unlike a plain Ellipse (see its own doc comment), an EllipseArc can't
    let its major/minor axes swap roles when dragged past each other - its
    `rotation`/`local_angle` fix where the arc's own parametric angle-zero
    sits, which its `start_point_id`/`end_point_id` (and therefore what
    "the arc" even traces) depend on. Cap the new value at the other
    axis's current live radius instead, the same clamp `add_ellipse_arc`
    already applies at creation."""
    for arc in sketch.ellipse_arcs():
        if constraint_id == arc.minor_constraint_id:
            return min(value, arc.major_radius(sketch.points))
        if constraint_id == arc.major_constraint_id:
            return max(value, arc.minor_radius(sketch.points))
    return value


@router.patch("/sketches/{sketch_id}/constraints/{constraint_id}", response_model=SolveResultResponse)
def update_constraint_value(
    sketch_id: str, constraint_id: str, payload: ConstraintValueUpdate
) -> SolveResultResponse:
    sketch = _get_sketch_or_404(sketch_id)
    constraint = _get_constraint_or_404(sketch, constraint_id)
    if isinstance(constraint, DistanceConstraint):
        value = _clamp_ellipse_arc_axis_value(sketch, constraint_id, payload.value)
        # A linked offset's distance (W1) is a typed size too: a sketch with one is no longer freehand.
        has_other_dimension = bool(sketch.live_offset_groups()) or any(
            cid != constraint_id and _is_length_dimension(other) for cid, other in sketch.constraints.items()
        )
        # An Ellipse / EllipseArc axis is one of two independent sizes of the same entity: "the first dimension sizes
        # the whole freehand sketch" would also rescale the other axis (major 20 -> 30 turned minor 10 into 15), so an
        # axis edit only ever moves its own tip.
        if has_other_dimension or _is_ellipse_axis_constraint(sketch, constraint_id):
            _reseed_distance_constraint_free_point(sketch, constraint, value)
        else:
            _scale_sketch_for_first_dimension(sketch, constraint, value)
        constraint.distance = value
        # Any explicit value PATCH is the user confirming a size (this is
        # the same endpoint the ghost-confirm flow already calls) - clears
        # `provisional` without needing a separate confirm flag/endpoint.
        constraint.provisional = False
        # A Polygon's circumscribed reference circle owns its own (provisional)
        # radius constraint between the same two Points as the Polygon's. Keep
        # any such still-provisional duplicate in step so confirming either one
        # never leaves a stale twin with a different value behind.
        for other_id, other in sketch.constraints.items():
            if (
                other_id != constraint_id
                and isinstance(other, DistanceConstraint)
                and other.provisional
                and other.orientation == constraint.orientation
                and {other.point_a_id, other.point_b_id} == {constraint.point_a_id, constraint.point_b_id}
            ):
                other.distance = value
    elif isinstance(constraint, LineDistanceConstraint):
        current = _signed_line_distance_value(
            sketch, constraint.line1_start_id, constraint.line1_end_id, constraint.line2_start_id
        )
        constraint.distance = -abs(payload.value) if current < 0 else abs(payload.value)
    elif isinstance(constraint, PointLineDistanceConstraint):
        current = _signed_line_distance_value(
            sketch, constraint.line_start_id, constraint.line_end_id, constraint.point_id
        )
        constraint.distance = -abs(payload.value) if current < 0 else abs(payload.value)
    elif isinstance(constraint, AngleConstraint):
        constraint.angle_degrees = payload.value
        if payload.quadrant is not None:
            constraint.quadrant = payload.quadrant
    elif isinstance(constraint, ArcLengthConstraint):
        _update_arc_length(sketch, constraint, payload.value)
    elif isinstance(constraint, (PointCircleDistanceConstraint, CircleCircleDistanceConstraint, LineCircleDistanceConstraint)):
        try:
            check_length_value(payload.value)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        constraint.distance = payload.value
    elif isinstance(constraint, (HorizontalAngleConstraint, PointAngleConstraint)):
        try:
            check_angle_value(payload.value)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        constraint.angle_degrees = payload.value
        if payload.quadrant is not None:
            constraint.quadrant = payload.quadrant
    else:
        raise HTTPException(
            status_code=422,
            detail=f"{constraint.type} constraints have no numeric value to update",
        )
    result = solve_sketch(sketch)
    return _solve_result_response(result)


def _update_arc_length(sketch: Sketch, constraint: ArcLengthConstraint, value: float) -> None:
    """A new arc length: checked against the Arc's current radius (400 when it cannot be one), then the Arc's free end is turned about the
    centre to the new sweep before the solve. py-slvs only follows a small change in sweep from the old shape (a quarter arc asked for
    three quarters did not converge when probed), so the solve starts from a shape that already has the length, as a distance edit's
    reseed does. The end is turned unless it is held in place, then the start (backwards); with both held nothing is moved."""
    center, start, end = (sketch.points[constraint.center_point_id], sketch.points[constraint.start_point_id], sketch.points[constraint.end_point_id])
    radius = math.hypot(start.x - center.x, start.y - center.y)
    try:
        check_arc_length_value(value, radius)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    constraint.length = value
    if radius <= 0:
        return
    turn = value / radius - ccw_sweep((center.x, center.y), (start.x, start.y), (end.x, end.y))
    if not sketch.is_point_locked(end.id):
        end.x, end.y = rotate_about((center.x, center.y), (end.x, end.y), turn)
    elif not sketch.is_point_locked(start.id):
        start.x, start.y = rotate_about((center.x, center.y), (start.x, start.y), -turn)


def _apply_point_updates(sketch: Sketch, payload: SolveRequest | None) -> None:
    """Writes `payload.point_updates` (the drag drop's wish) before a solve.
    Validated in full first, so a bad id leaves the sketch untouched."""
    if payload is None or not payload.point_updates:
        return
    for update in payload.point_updates:
        _get_point_or_404(sketch, update.id)
        if update.id == sketch.origin_point_id:
            raise HTTPException(status_code=400, detail="Cannot move the sketch's origin point")
        _refuse_origin_geometry(sketch, [update.id], "moved")
        if sketch.is_point_locked(update.id):
            raise HTTPException(status_code=400, detail="Cannot move a point pinned to the part or fixed in place")
    for update in payload.point_updates:
        point = sketch.points[update.id]
        point.x = update.x
        point.y = update.y


@router.post("/sketches/{sketch_id}/solve", response_model=SolveResultResponse)
def solve(sketch_id: str, payload: SolveRequest | None = None) -> SolveResultResponse:
    """`payload` is optional (defaults to no anchors) so every caller from
    before drag-solve semantics existed - which POSTs no body at all -
    keeps working unchanged; see SolveRequest's own doc comment."""
    sketch = _get_sketch_or_404(sketch_id)
    _apply_point_updates(sketch, payload)
    anchor_point_ids = frozenset(payload.anchor_point_ids) if payload else frozenset()
    result = solve_sketch(sketch, anchor_point_ids=anchor_point_ids, freedom=payload.freedom if payload else True)
    return _solve_result_response(result)


@router.post("/sketches/{sketch_id}/solve-and-refresh", response_model=SketchStateResponse)
def solve_and_refresh(sketch_id: str, payload: SolveRequest | None = None) -> SketchStateResponse:
    """Phase 0 round-trip reduction: bundles [solve]'s own result with what
    every caller of it immediately fetches afterward anyway (`listPoints`,
    `listConstraints`, `getProfile`) into one response, for the common
    "just finished a mutation" case - same solve semantics as [solve]
    (including `anchor_point_ids`), no new solver behaviour."""
    sketch = _get_sketch_or_404(sketch_id)
    _apply_point_updates(sketch, payload)
    anchor_point_ids = frozenset(payload.anchor_point_ids) if payload else frozenset()
    result = solve_sketch(sketch, anchor_point_ids=anchor_point_ids, freedom=payload.freedom if payload else True)
    return SketchStateResponse(
        solve=_solve_result_response(result),
        points=[_point_response(sketch, point) for point in sketch.points.values()],
        constraints=[_constraint_response_with_label(sketch, constraint) for constraint in sketch.constraints.values()],
        profile=_profile_detection_response(sketch),
        reference_dimensions=_reference_dimension_responses(sketch),
        offset_groups=_offset_group_responses(sketch),
    )


# --- Bug report 2026-12-16 W1: linked offset groups ----------------------------------------------------------


def _get_offset_group_or_404(sketch: Sketch, group_id: str):
    sketch.prune_offset_groups()
    group = sketch.offset_groups.get(group_id)
    if group is None:
        raise HTTPException(status_code=404, detail="Offset group not found")
    return group


@router.get("/sketches/{sketch_id}/offset-groups", response_model=list[OffsetGroupResponse])
def list_offset_groups(sketch_id: str) -> list[OffsetGroupResponse]:
    return _offset_group_responses(_get_sketch_or_404(sketch_id))


@router.get("/sketches/{sketch_id}/offset-groups/{group_id}", response_model=OffsetGroupResponse)
def get_offset_group(sketch_id: str, group_id: str) -> OffsetGroupResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _offset_group_response(sketch, _get_offset_group_or_404(sketch, group_id))


@router.patch("/sketches/{sketch_id}/offset-groups/{group_id}", response_model=SolveResultResponse)
def update_offset_group(sketch_id: str, group_id: str, payload: OffsetGroupUpdate) -> SolveResultResponse:
    """The group's dimension edited: a new signed distance (a sign change moves every member to the other side of its source). The members are
    moved to it first (`Sketch.set_offset_group_distance`), then the sketch is solved with the sources' own Points held, so the offset moves and
    the source stays (`solve_sketch` drops the hold and solves again if the sketch cannot be solved with it). 400 for 0 or a distance that would
    collapse an Arc / Circle; the response is the solve's, like a constraint value PATCH."""
    sketch = _get_sketch_or_404(sketch_id)
    group = _get_offset_group_or_404(sketch, group_id)
    # Every Point of the group held (Fixes, the origin, Body vertices): no solve could show a new distance, so it is refused rather than stored
    # with geometry that does not have it.
    held = pinned_point_ids(sketch, frozenset(sketch.external_references))
    if sketch.offset_group_is_whole(group) and set(OffsetGroupSolverForm(sketch, group).point_ids()) <= held:
        raise HTTPException(status_code=400, detail="Every Point of this offset is fixed: free one to change its distance")
    try:
        sketch.set_offset_group_distance(group.id, payload.distance)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    result = solve_sketch(sketch, anchor_point_ids=sketch.offset_group_source_point_ids(group))
    return _solve_result_response(result)


@router.delete("/sketches/{sketch_id}/offset-groups/{group_id}", status_code=204)
def dissolve_offset_group(sketch_id: str, group_id: str) -> None:
    """Deleting the group's dimension, or the explicit Dissolve offset: the group is dropped and its members stay exactly where they are, as
    plain Lines / Arcs / Circles with no constraint added."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_offset_group_or_404(sketch, group_id)
    sketch.dissolve_offset_group(group_id)


# --- DIDSA-VR plan, phase 3: reference (driven) dimensions that persist --------------------------------------


@router.post("/sketches/{sketch_id}/reference-dimensions", response_model=ReferenceDimensionResponse, status_code=201)
def create_reference_dimension(sketch_id: str, payload: ReferenceDimensionCreate) -> ReferenceDimensionResponse:
    """A measurement the sketch shows and keeps that never drives anything (and so never touches the solver): `kind` with the entities it measures. An identical
    one already there is returned instead of a second. 400 with a reason when the entities do not make that kind of dimension."""
    sketch = _get_sketch_or_404(sketch_id)
    try:
        dimension = reference_dimensions.add(sketch, payload.kind, [(r.type, r.id) for r in payload.refs])
    except reference_dimensions.ReferenceDimensionError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    _restore_number(sketch, dimension.id, payload)
    return _reference_dimension_response(sketch, dimension)


@router.get("/sketches/{sketch_id}/reference-dimensions", response_model=list[ReferenceDimensionResponse])
def list_reference_dimensions(sketch_id: str) -> list[ReferenceDimensionResponse]:
    return _reference_dimension_responses(_get_sketch_or_404(sketch_id))


@router.patch("/sketches/{sketch_id}/reference-dimensions/{dimension_id}", response_model=ReferenceDimensionResponse)
def update_reference_dimension(sketch_id: str, dimension_id: str, payload: ReferenceDimensionUpdate) -> ReferenceDimensionResponse:
    sketch = _get_sketch_or_404(sketch_id)
    if dimension_id not in sketch.reference_dimensions:
        raise HTTPException(status_code=404, detail="Reference dimension not found")
    try:
        dimension = reference_dimensions.replace(
            sketch, dimension_id, payload.kind, [(r.type, r.id) for r in payload.refs] if payload.refs is not None else None
        )
    except reference_dimensions.ReferenceDimensionError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return _reference_dimension_response(sketch, dimension)


@router.delete("/sketches/{sketch_id}/reference-dimensions/{dimension_id}", status_code=204, dependencies=[Depends(_prune_reference_helpers_after)])
def delete_reference_dimension(sketch_id: str, dimension_id: str) -> None:
    """Removes the dimension; a reference helper only it depended on goes with it (the same clean-up as deleting the last constraint)."""
    sketch = _get_sketch_or_404(sketch_id)
    if dimension_id not in sketch.reference_dimensions:
        raise HTTPException(status_code=404, detail="Reference dimension not found")
    del sketch.reference_dimensions[dimension_id]
    sketch.prune_unused_reference_helpers()


# --- Sketcher-roadmap Phase 7: 2D Pattern/Mirror ---------------------------


def _get_pattern_instance_or_404(sketch: Sketch, instance_id: str) -> SketchPatternInstance:
    instance = sketch.pattern_instances.get(instance_id)
    if instance is None:
        raise HTTPException(status_code=404, detail="Pattern instance not found")
    return instance


def _get_mirror_instance_or_404(sketch: Sketch, instance_id: str) -> SketchMirrorInstance:
    instance = sketch.mirror_instances.get(instance_id)
    if instance is None:
        raise HTTPException(status_code=404, detail="Mirror instance not found")
    return instance


def _pattern_direction_from_schema(schema: SketchPatternDirectionSchema) -> SketchPatternDirection:
    return SketchPatternDirection(
        line_id=schema.line_id,
        fixed_axis=SketchFixedAxis(schema.fixed_axis) if schema.fixed_axis is not None else None,
    )


def _pattern_direction_schema(direction: SketchPatternDirection) -> SketchPatternDirectionSchema:
    return SketchPatternDirectionSchema(
        line_id=direction.line_id,
        fixed_axis=direction.fixed_axis.value if direction.fixed_axis is not None else None,
    )


def _pattern_instance_response(instance: SketchPatternInstance) -> SketchPatternInstanceResponse:
    return SketchPatternInstanceResponse(
        id=instance.id,
        source_entity_ids=instance.source_entity_ids,
        direction_1=_pattern_direction_schema(instance.direction_1),
        count_1=instance.count_1,
        spacing_1=instance.spacing_1,
        reverse_1=instance.reverse_1,
        direction_2=_pattern_direction_schema(instance.direction_2) if instance.direction_2 is not None else None,
        count_2=instance.count_2,
        spacing_2=instance.spacing_2,
        reverse_2=instance.reverse_2,
    )


def _mirror_instance_response(instance: SketchMirrorInstance) -> SketchMirrorInstanceResponse:
    return SketchMirrorInstanceResponse(
        id=instance.id,
        source_entity_ids=instance.source_entity_ids,
        mirror_line_id=instance.mirror_line_id,
    )


@router.get("/sketches/{sketch_id}/pattern-instances", response_model=list[SketchPatternInstanceResponse])
def list_pattern_instances(sketch_id: str) -> list[SketchPatternInstanceResponse]:
    """Every pattern instance currently in this Sketch - mirrors
    `list_lines`/`list_points`, the only way a client re-entering a Sketch
    it didn't just create learns what pattern instances already exist."""
    sketch = _get_sketch_or_404(sketch_id)
    return [_pattern_instance_response(instance) for instance in sketch.pattern_instances.values()]


@router.get(
    "/sketches/{sketch_id}/pattern-instances/{instance_id}", response_model=SketchPatternInstanceResponse
)
def get_pattern_instance(sketch_id: str, instance_id: str) -> SketchPatternInstanceResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _pattern_instance_response(_get_pattern_instance_or_404(sketch, instance_id))


@router.post(
    "/sketches/{sketch_id}/pattern-instances", response_model=SketchPatternInstanceResponse, status_code=201
)
def create_pattern_instance(sketch_id: str, payload: SketchPatternInstanceCreate) -> SketchPatternInstanceResponse:
    """Sketcher-roadmap Phase 7 (2D Pattern) - mirrors `create_circle`'s own
    validate-then-construct shape (`app.sketch.models.Sketch.
    add_pattern_instance` does the real validation; this only translates
    exceptions to HTTP status codes). `KeyError` (a source entity id or a
    direction Line id that doesn't resolve) -> 404; `ValueError` (an empty/
    invalid source list, a malformed direction, a no-op count, a zero
    spacing) -> 400 - the same split every other create endpoint in this
    router uses."""
    sketch = _get_sketch_or_404(sketch_id)
    _refuse_origin_geometry(sketch, payload.source_entity_ids or [], "patterned or mirrored")  # an axis is infinite: no copy of it means anything
    try:
        instance = sketch.add_pattern_instance(
            payload.source_entity_ids,
            _pattern_direction_from_schema(payload.direction_1),
            payload.count_1,
            payload.spacing_1,
            reverse_1=payload.reverse_1,
            direction_2=(
                _pattern_direction_from_schema(payload.direction_2) if payload.direction_2 is not None else None
            ),
            count_2=payload.count_2,
            spacing_2=payload.spacing_2,
            reverse_2=payload.reverse_2,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return _pattern_instance_response(instance)


@router.patch(
    "/sketches/{sketch_id}/pattern-instances/{instance_id}", response_model=SketchPatternInstanceResponse
)
def update_pattern_instance(
    sketch_id: str, instance_id: str, payload: SketchPatternInstanceUpdate
) -> SketchPatternInstanceResponse:
    """PATCH semantics: every payload field is optional, mirroring
    `Sketch.update_pattern_instance`'s own "omitted leaves unchanged"
    convention."""
    sketch = _get_sketch_or_404(sketch_id)
    _get_pattern_instance_or_404(sketch, instance_id)
    # An axis is infinite: no copy of it means anything. Only the sources sent are checked, so an instance an older file holds with an axis source
    # can still be edited (its axis copy is drawn as before).
    _refuse_origin_geometry(sketch, payload.source_entity_ids or [], "patterned or mirrored")
    try:
        instance = sketch.update_pattern_instance(
            instance_id,
            source_entity_ids=payload.source_entity_ids,
            direction_1=(
                _pattern_direction_from_schema(payload.direction_1) if payload.direction_1 is not None else None
            ),
            count_1=payload.count_1,
            spacing_1=payload.spacing_1,
            reverse_1=payload.reverse_1,
            direction_2=(
                _pattern_direction_from_schema(payload.direction_2) if payload.direction_2 is not None else None
            ),
            clear_direction_2=payload.clear_direction_2,
            count_2=payload.count_2,
            spacing_2=payload.spacing_2,
            reverse_2=payload.reverse_2,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return _pattern_instance_response(instance)


@router.delete(
    "/sketches/{sketch_id}/pattern-instances/{instance_id}",
    response_model=DeletePatternMirrorInstanceResponse,
)
def delete_pattern_instance(sketch_id: str, instance_id: str) -> DeletePatternMirrorInstanceResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_pattern_instance_or_404(sketch, instance_id)
    sketch.delete_pattern_instance(instance_id)
    return DeletePatternMirrorInstanceResponse(id=instance_id)


@router.get("/sketches/{sketch_id}/mirror-instances", response_model=list[SketchMirrorInstanceResponse])
def list_mirror_instances(sketch_id: str) -> list[SketchMirrorInstanceResponse]:
    sketch = _get_sketch_or_404(sketch_id)
    return [_mirror_instance_response(instance) for instance in sketch.mirror_instances.values()]


@router.get("/sketches/{sketch_id}/mirror-instances/{instance_id}", response_model=SketchMirrorInstanceResponse)
def get_mirror_instance(sketch_id: str, instance_id: str) -> SketchMirrorInstanceResponse:
    sketch = _get_sketch_or_404(sketch_id)
    return _mirror_instance_response(_get_mirror_instance_or_404(sketch, instance_id))


@router.post("/sketches/{sketch_id}/mirror-instances", response_model=SketchMirrorInstanceResponse, status_code=201)
def create_mirror_instance(sketch_id: str, payload: SketchMirrorInstanceCreate) -> SketchMirrorInstanceResponse:
    """Sketcher-roadmap Phase 7 (2D Mirror) - see `create_pattern_instance`'s
    own doc comment for the shared exception-translation shape."""
    sketch = _get_sketch_or_404(sketch_id)
    _refuse_origin_geometry(sketch, payload.source_entity_ids or [], "patterned or mirrored")  # an axis is infinite: no copy of it means anything
    try:
        instance = sketch.add_mirror_instance(payload.source_entity_ids, payload.mirror_line_id)
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return _mirror_instance_response(instance)


@router.patch("/sketches/{sketch_id}/mirror-instances/{instance_id}", response_model=SketchMirrorInstanceResponse)
def update_mirror_instance(
    sketch_id: str, instance_id: str, payload: SketchMirrorInstanceUpdate
) -> SketchMirrorInstanceResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_mirror_instance_or_404(sketch, instance_id)
    # An axis is infinite: no copy of it means anything. Only the sources sent are checked, so an instance an older file holds with an axis source
    # can still be edited (its axis copy is drawn as before).
    _refuse_origin_geometry(sketch, payload.source_entity_ids or [], "patterned or mirrored")
    try:
        instance = sketch.update_mirror_instance(
            instance_id,
            source_entity_ids=payload.source_entity_ids,
            mirror_line_id=payload.mirror_line_id,
        )
    except KeyError as exc:
        raise HTTPException(status_code=404, detail="Something it uses is no longer in the sketch") from exc
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return _mirror_instance_response(instance)


@router.delete(
    "/sketches/{sketch_id}/mirror-instances/{instance_id}",
    response_model=DeletePatternMirrorInstanceResponse,
)
def delete_mirror_instance(sketch_id: str, instance_id: str) -> DeletePatternMirrorInstanceResponse:
    sketch = _get_sketch_or_404(sketch_id)
    _get_mirror_instance_or_404(sketch, instance_id)
    sketch.delete_mirror_instance(instance_id)
    return DeletePatternMirrorInstanceResponse(id=instance_id)
