"""Resolving the origin references (`docs/origin-scope.md` section 4.3): an `AxisRef` to a world-space axis (`resolve_axis_ref`) or
direction (`axis_ref_direction`), and a Revolve's axis with the in-plane rule (`revolve_axis`).

One module for every consumer of `AxisRef`: Pattern directions and axis (`pattern.py`), Surface direction (`surface.py`, and `split.py`
through a Surface tool), Move Face direction (`move_face.py`), Move Body rotation axis (`move_body.py`), Revolve and Revolve surface
(`revolve.py`, `revolve_surface.py`) and mates (`assembly_solver._resolve_local_geometry`). Merged from `pattern._axis_from_ref`,
`pattern.direction_vector` and `revolve._resolve_axis`; their error types are kept, since the clients show them:
- `invalid_axis_ref`: a Sketch Line that is not one (or is gone, or has no length) used as a full axis, an empty reference, or a Revolve
  axis off the Sketch's plane (`reason: axis_not_in_sketch_plane`). A Sketch Line's error carries its `sketch_id` / `entity_type` /
  `entity_id`, as the Revolve error always did;
- `invalid_direction_ref`: the same, used as a direction;
- `non_linear_edge`: a direction from an edge that is not straight;
- `unsupported_axis_edge`: an axis from an edge that is neither straight nor circular;
- `non_cylindrical_face`: an axis or direction from a face that is not a cylinder.

A `PointRef.fixed_point` (the part origin) is resolved by `create_plane.resolve_point_ref_position`, with the other point kinds.
"""

from fastapi import HTTPException
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Cylinder, GeomAbs_Line
from OCC.Core.gp import gp_Ax1, gp_Dir, gp_Pnt, gp_Vec
from OCC.Core.TopoDS import TopoDS_Shape, topods

from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import basis_point_to_world, resolve_subshape_from_bodies
from app.document.graph import sketch_feature_id_for_sketch
from app.document.models import AxisRef, FixedAxis, Part, ResolvedPlane, Sketch3DEntityRef, SketchFeature, SubShapeRef
from app.sketch.models import Line, SketchEntityRef, SketchEntityType
from app.sketch.store import get_sketch_or_404, resolve_sketch_entity

FIXED_AXIS_DIRECTIONS: dict[FixedAxis, gp_Dir] = {
    FixedAxis.X: gp_Dir(1.0, 0.0, 0.0),
    FixedAxis.Y: gp_Dir(0.0, 1.0, 0.0),
    FixedAxis.Z: gp_Dir(0.0, 0.0, 1.0),
}

# A Revolve axis must lie in its Sketch's plane (section 4.3): its direction within this of the plane (the sine of the angle between
# them, as the sketch axis lines' 5.1 tolerance) and its point within this many millimetres of it.
AXIS_IN_PLANE_ANGULAR_TOLERANCE = 1e-6
AXIS_IN_PLANE_LINEAR_TOLERANCE = 1e-6


def _invalid_axis_ref(ref: AxisRef | None = None, reason: str | None = None) -> HTTPException:
    detail: dict = {"type": "invalid_axis_ref"}
    line_ref = ref.sketch_line_ref if ref is not None else None
    if line_ref is not None:
        detail.update(sketch_id=line_ref.sketch_id, entity_type=line_ref.entity_type.value, entity_id=line_ref.entity_id)
    if reason is not None:
        detail["reason"] = reason
    return HTTPException(status_code=422, detail=detail)


def _invalid_direction_ref() -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "invalid_direction_ref"})


def _subshape_error(error_type: str, ref: SubShapeRef) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": error_type, "body_id": ref.body_id, "index": ref.index})


def _sketch_line_axis(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    line_ref: SketchEntityRef,
    excluded_feature_ids: frozenset[str],
    error: HTTPException,
) -> gp_Ax1:
    """A Sketch Line's axis: its start, along start -> end, through its own Sketch's resolved basis. The Line's Sketch need not be the
    consumer's (a Revolve's profile, a pattern's source): it is resolved on its own. `error` for every way it is unusable (not a Line,
    gone, no SketchFeature in this Part, no length)."""
    if line_ref.entity_type != SketchEntityType.LINE:
        raise error
    try:
        entity = resolve_sketch_entity(line_ref)
    except HTTPException:
        raise error from None
    if not isinstance(entity, Line):
        raise error
    sketch_feature_id = sketch_feature_id_for_sketch(part, line_ref.sketch_id)
    sketch_feature = part.get_feature(sketch_feature_id) if sketch_feature_id else None
    if not isinstance(sketch_feature, SketchFeature):
        raise error
    sketch = get_sketch_or_404(line_ref.sketch_id)
    basis = resolve_sketch_basis(part, sketch_feature, bodies, excluded_feature_ids)
    start = sketch.points[entity.start_point_id]
    end = sketch.points[entity.end_point_id]
    origin = basis_point_to_world(basis, start.x, start.y)
    direction = gp_Vec(origin, basis_point_to_world(basis, end.x, end.y))
    if direction.Magnitude() < 1e-9:
        raise error
    return gp_Ax1(origin, gp_Dir(direction))


def _sketch_3d_line_axis(part: Part, bodies: dict[str, TopoDS_Shape], ref: Sketch3DEntityRef, excluded_feature_ids: frozenset[str]) -> gp_Ax1:
    """A 3D sketch line's axis: its `a`, towards its `b`."""
    from app.document.sketch_3d import line_ends

    start, end = (gp_Pnt(*place) for place in line_ends(part, ref, bodies, excluded_feature_ids))
    return gp_Ax1(start, gp_Dir(gp_Vec(start, end)))


def _cylinder_axis(bodies: dict[str, TopoDS_Shape], face_ref: SubShapeRef) -> gp_Ax1:
    surface = BRepAdaptor_Surface(topods.Face(resolve_subshape_from_bodies(bodies, face_ref)), True)
    if surface.GetType() != GeomAbs_Cylinder:
        raise _subshape_error("non_cylindrical_face", face_ref)
    return surface.Cylinder().Axis()


def resolve_axis_ref(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    ref: AxisRef,
    excluded_feature_ids: frozenset[str],
) -> gp_Ax1:
    """The world-space axis (a point and a direction) `ref` names, in `part`'s frame:
    - `fixed_axis`: through (0, 0, 0) along +X / +Y / +Z;
    - `edge_ref`: a circular edge's axis through its centre, or a straight edge's line (`unsupported_axis_edge` for any other curve);
    - `face_ref`: a cylinder's axis (`non_cylindrical_face` otherwise);
    - `sketch_line_ref`: the Line from start to end (`invalid_axis_ref` when it cannot be used);
    - `sketch_3d_ref`: a 3D sketch's line, the same way (`missing_reference` when it is gone).
    Exactly one is set (`router._validate_axis_ref`); none is `invalid_axis_ref`."""
    if ref.fixed_axis is not None:
        return gp_Ax1(gp_Pnt(0.0, 0.0, 0.0), FIXED_AXIS_DIRECTIONS[ref.fixed_axis])
    if ref.edge_ref is not None:
        curve = BRepAdaptor_Curve(topods.Edge(resolve_subshape_from_bodies(bodies, ref.edge_ref)))
        curve_type = curve.GetType()
        if curve_type == GeomAbs_Circle:
            circle = curve.Circle()
            return gp_Ax1(circle.Location(), circle.Axis().Direction())
        if curve_type == GeomAbs_Line:
            line = curve.Line()
            return gp_Ax1(line.Location(), line.Direction())
        raise _subshape_error("unsupported_axis_edge", ref.edge_ref)
    if ref.face_ref is not None:
        return _cylinder_axis(bodies, ref.face_ref)
    if ref.sketch_line_ref is not None:
        return _sketch_line_axis(part, bodies, ref.sketch_line_ref, excluded_feature_ids, _invalid_axis_ref(ref))
    if ref.sketch_3d_ref is not None:
        return _sketch_3d_line_axis(part, bodies, ref.sketch_3d_ref, excluded_feature_ids)
    raise _invalid_axis_ref()


def axis_ref_direction(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    ref: AxisRef,
    excluded_feature_ids: frozenset[str],
) -> gp_Dir:
    """The world-space unit direction `ref` names, for the uses that need no point (a Rectangular Pattern's directions, Surface and
    Move Face direction): a fixed axis, a straight edge (`non_linear_edge` for a curved one, a circle included), a cylinder's axis
    direction (`non_cylindrical_face`), a Sketch Line (`invalid_direction_ref`) or a line of a 3D sketch. None set is `invalid_direction_ref`."""
    if ref.fixed_axis is not None:
        return FIXED_AXIS_DIRECTIONS[ref.fixed_axis]
    if ref.edge_ref is not None:
        curve = BRepAdaptor_Curve(topods.Edge(resolve_subshape_from_bodies(bodies, ref.edge_ref)))
        if curve.GetType() != GeomAbs_Line:
            raise _subshape_error("non_linear_edge", ref.edge_ref)
        return curve.Line().Direction()
    if ref.face_ref is not None:
        return _cylinder_axis(bodies, ref.face_ref).Direction()
    if ref.sketch_line_ref is not None:
        return _sketch_line_axis(part, bodies, ref.sketch_line_ref, excluded_feature_ids, _invalid_direction_ref()).Direction()
    if ref.sketch_3d_ref is not None:
        return _sketch_3d_line_axis(part, bodies, ref.sketch_3d_ref, excluded_feature_ids).Direction()
    raise _invalid_direction_ref()


def revolve_axis(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    ref: AxisRef,
    basis: ResolvedPlane,
    excluded_feature_ids: frozenset[str],
) -> gp_Ax1:
    """A Revolve's (or Revolve surface's) axis: `resolve_axis_ref`, then refused with `invalid_axis_ref` and reason
    `axis_not_in_sketch_plane` when it does not lie in the plane of `basis` (the profile Sketch's resolved basis): its direction not
    parallel to the plane, or its point off it (`docs/origin-scope.md` section 4.3). OCCT would revolve about it anyway and make a
    twisted or self-intersecting shape. Every kind is checked: a Sketch Line in the profile's own Sketch lies in the plane by
    construction, but one from another Sketch of the Part (always allowed) may not."""
    axis = resolve_axis_ref(part, bodies, ref, excluded_feature_ids)
    origin, normal = basis.origin, basis.normal
    direction = axis.Direction()
    off_plane_sine = abs(direction.X() * normal[0] + direction.Y() * normal[1] + direction.Z() * normal[2])
    location = axis.Location()
    offset = (location.X() - origin[0], location.Y() - origin[1], location.Z() - origin[2])
    distance = abs(offset[0] * normal[0] + offset[1] * normal[1] + offset[2] * normal[2])
    if off_plane_sine > AXIS_IN_PLANE_ANGULAR_TOLERANCE or distance > AXIS_IN_PLANE_LINEAR_TOLERANCE:
        raise _invalid_axis_ref(ref, "axis_not_in_sketch_plane")
    return axis
