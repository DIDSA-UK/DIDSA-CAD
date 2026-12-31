"""Measure tool: a stateless, read-only geometry query over 1-2 already-
picked sub-shapes - never a `Feature`, never mutates `Part`, no undo/redo
entry. Every other module in this package resolves a `SubShapeRef` in order
to *build* something (Fillet's edge_refs, Move Face's face group, ...); this
is the first to resolve one purely to *report* on it, so there is no
existing "compute-only" module to mirror wholesale - the resolution half
(`resolve_subshape_from_bodies`/`compute_part_bodies`) is reused verbatim
from `app.document.extrude`, and the geometry-property extraction half
repackages OCCT adaptor calls already proven elsewhere in this codebase
(`move_face.py`'s face-axis/outward-normal helpers, `pattern.py`'s circular-
edge-to-axis resolution) rather than inventing new OCCT usage patterns,
except for `BRepExtrema_DistShapeShape` (the two-entity minimum-distance
case) and the axis-to-axis skew/parallel-line distance formula, both new to
this codebase - see this module's own docstrings on `_measure_pair`/
`_axis_to_axis_distance` for why those two are safe additions.
"""

import math
from dataclasses import dataclass

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakeVertex
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Cylinder, GeomAbs_Line, GeomAbs_Plane
from OCC.Core.gp import gp_Ax1, gp_Dir, gp_Lin, gp_Pln, gp_Pnt, gp_Vec
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_REVERSED
from OCC.Core.TopoDS import TopoDS_Face, TopoDS_Shape, topods

from app.document.face_normal import plane_axis_points_inward
from app.document.assembly import apply_transform_to_direction, apply_transform_to_point, resolve_occurrence_target
from app.document.extrude import apply_rigid_transform_to_shape, compute_part_bodies, resolve_subshape_from_bodies
from app.document.models import Document, MeasureEntityRef, Part, SubShapeRef, SubShapeType

# Same tolerances `move_face.py`'s `_axes_coincide` already uses to decide
# whether two independently-fit cylinder/cone axes are "the same infinite
# line" - reused here (not re-derived) for the parallel/non-parallel branch
# of `_axis_to_axis_distance`, which is answering a closely related
# question (are these two axes parallel at all, regardless of offset).
_AXIS_ANGULAR_TOLERANCE = 1e-4


@dataclass
class MeasurementResult:
    """Plain result type the router converts to `MeasurementResultSchema`.
    Every field is optional - which ones are populated depends on what was
    selected (see `single_shape_geometry`/`_measure_pair`); this mirrors the
    schema's own "one flat, mostly-null response" shape, kept as a
    dataclass here rather than the pydantic model itself so this module has
    no wire-format/pydantic dependency of its own (consistent with every
    other domain-computation module in this package, which returns plain
    dataclasses/tuples and leaves schema conversion to `router.py`)."""

    point: tuple[float, float, float] | None = None
    length: float | None = None
    area: float | None = None
    radius: float | None = None
    diameter: float | None = None
    center: tuple[float, float, float] | None = None
    axis_origin: tuple[float, float, float] | None = None
    axis_direction: tuple[float, float, float] | None = None
    normal: tuple[float, float, float] | None = None
    # Phase 6: reused by `app.document.assembly_solver` as "a representative
    # point on the referenced planar face" for point-in-plane/point-plane-
    # distance mate constraints - identical meaning to its original Measure
    # tool use, no new field needed.
    point_on_face: tuple[float, float, float] | None = None
    distance: float | None = None
    point_a: tuple[float, float, float] | None = None
    point_b: tuple[float, float, float] | None = None
    delta: tuple[float, float, float] | None = None
    axis_distance: float | None = None
    axes_parallel: bool | None = None
    normal_distance: float | None = None
    faces_parallel: bool | None = None
    # O3a: degrees (0..90) between two lines, a line and a plane, or two planes, set only when one side is an Origin axis or plane.
    angle_degrees: float | None = None
    # Volume/mass of every *distinct* Body among the 1-2 refs, keyed by Body
    # id - populated regardless of whether a ref's own shape_type is BODY
    # (selecting a face still reports its owning Body's volume/mass), so a
    # 2-ref measurement spanning two different Bodies can carry up to two
    # entries. `body_masses` only ever carries an entry for a Body that has
    # a resolvable material (per-Body override, else the Part's own default -
    # see `app.document.models.Part.default_material`/
    # `body_material_assignments`); a Body with no material assigned is
    # simply absent from `body_masses`, not present with a null/zero value.
    body_volumes: dict[str, float] | None = None
    body_masses: dict[str, float] | None = None


def _measure_failed(refs: list[SubShapeRef]) -> HTTPException:
    """Mirrors `app.document.extrude._missing_reference`'s structured-422
    envelope exactly - the only other failure mode this endpoint can hit
    (`BRepExtrema_DistShapeShape` not converging is a genuinely rare,
    effectively-degenerate-input case; there is no recovery beyond telling
    the client the pair couldn't be measured)."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "measure_failed",
            "refs": [{"body_id": r.body_id, "shape_type": r.shape_type.value, "index": r.index} for r in refs],
        },
    )


def _missing_occurrence(occurrence_id: str) -> HTTPException:
    """Assembly-testing bug fix: mirrors `app.document.extrude.
    _missing_reference`'s `missing_reference` envelope - a
    `MeasureEntityRef.occurrence_id` that doesn't resolve to a real,
    top-level Occurrence of the open Part is exactly as much "the client's
    picked reference no longer exists" as a stale `body_id`/`index` is, so
    it gets the same `type` rather than a new one the client would need a
    separate case for."""
    return HTTPException(status_code=422, detail={"type": "missing_reference", "occurrence_id": occurrence_id})


def _point(p: gp_Pnt) -> tuple[float, float, float]:
    return (p.X(), p.Y(), p.Z())


def _vec_tuple(v: gp_Vec) -> tuple[float, float, float]:
    return (v.X(), v.Y(), v.Z())


def _outward_normal(face: TopoDS_Face) -> gp_Vec:
    """`face`'s own plane normal, corrected for `Orientation()` - a
    `REVERSED` face's raw `BRepAdaptor_Surface` normal points *into* the
    solid, not out of it. Duplicated from `move_face.py`'s identical
    private helper of the same name rather than imported cross-module -
    that function is `_`-prefixed (module-private) and there is no existing
    precedent in this codebase for one module reaching into another's
    private helpers; six lines of duplication is cheaper than promoting it
    to a shared module for a single caller."""
    plane = BRepAdaptor_Surface(face, True).Plane()
    direction = plane.Axis().Direction()
    normal = gp_Vec(direction.X(), direction.Y(), direction.Z())
    if plane_axis_points_inward(face):
        normal = normal.Reversed()
    return normal


def _face_surface_type(ref: SubShapeRef, shape: TopoDS_Shape):
    """The `GeomAbs_*` surface type of `shape`, or `None` if `ref` isn't a
    FACE at all - lets `_measure_pair` branch on "are both of these
    cylindrical faces?"/"are both of these planar faces?" without a
    face-ness check duplicated at every call site."""
    if ref.shape_type != SubShapeType.FACE:
        return None
    return BRepAdaptor_Surface(topods.Face(shape), True).GetType()


def _circle_center_shape(ref: SubShapeRef, shape: TopoDS_Shape) -> TopoDS_Shape | None:
    """Bug fix (assembly testing: "when the user selects a diameter or arc
    and another entity ... it should measure to/from the centre point, e.g.
    when measuring distance between hole centres"): `None` unless `ref` is a
    circular EDGE (a circle or arc - the only case with a well-defined,
    bounded centre point; a cylindrical FACE's own "axis" is infinite, with
    no single centre point of its own, so is deliberately left out of scope
    here - it keeps its existing axis-based `axis_distance` treatment in
    `_measure_pair` instead), in which case returns a synthetic zero-size
    vertex `TopoDS_Shape` at that circle's own centre
    (`BRepAdaptor_Curve.Circle().Location()`, the same point
    `single_shape_geometry`'s own circular-edge case already reports as
    `center`). Building a real vertex Shape (rather than hand-rolling a
    point-to-shape distance) lets `_measure_pair` reuse the exact same
    `BRepExtrema_DistShapeShape` call it already makes for the generic case,
    substituting this centre vertex in place of the circular edge itself -
    correct for every pairing (vertex, straight edge, planar/cylindrical
    face, or another circle) with no separate formula needed."""
    if ref.shape_type != SubShapeType.EDGE:
        return None
    curve = BRepAdaptor_Curve(topods.Edge(shape))
    if curve.GetType() != GeomAbs_Circle:
        return None
    return BRepBuilderAPI_MakeVertex(curve.Circle().Location()).Shape()


def _axis_to_axis_distance(a: gp_Ax1, b: gp_Ax1) -> tuple[float, bool]:
    """The minimum distance between two infinite 3D lines given as
    `gp_Ax1` (origin + direction), plus whether they're parallel - standard
    analytic-geometry formulas, not an OCCT-specific trick:

    Parallel (|d1 x d2| ~= 0, using the same angular tolerance `move_face.
    _axes_coincide` uses to answer the closely related "are these the same
    axis" question): the distance is the magnitude of the component of
    (p2 - p1) perpendicular to the shared direction.

    Skew or intersecting: distance = |(p2 - p1) . (d1 x d2)| / |d1 x d2|
    (the standard skew-line formula) - this also correctly evaluates to
    ~0 for two axes that are non-parallel but actually intersect (e.g. two
    holes whose axes cross), since then (p2-p1) is coplanar with d1/d2 and
    the scalar triple product vanishes.

    New, hand-derived code (unlike the rest of this module, which
    repackages already-proven OCCT calls) - covered by dedicated unit tests
    with hand-computed expected values (parallel-offset, perpendicular-skew,
    and intersecting cases) rather than relied on from first principles
    alone.
    """
    da, db = a.Direction(), b.Direction()
    va = gp_Vec(da.X(), da.Y(), da.Z())
    vb = gp_Vec(db.X(), db.Y(), db.Z())
    cross = va.Crossed(vb)

    la, lb = a.Location(), b.Location()
    w = gp_Vec(lb.X() - la.X(), lb.Y() - la.Y(), lb.Z() - la.Z())

    if cross.Magnitude() <= _AXIS_ANGULAR_TOLERANCE:
        va_unit = va.Normalized()
        perpendicular = w - va_unit.Multiplied(w.Dot(va_unit))
        return perpendicular.Magnitude(), True

    distance = abs(w.Dot(cross)) / cross.Magnitude()
    return distance, False


def single_shape_geometry(ref: SubShapeRef, shape: TopoDS_Shape) -> MeasurementResult:
    """Renamed from `_measure_single` (Phase 6, `docs/assembly-scope.md`
    §3) - promoted to public since `app.document.assembly_solver` needs
    the exact same point/normal/axis extraction a mate's `SubShapeRef`
    resolves to (a vertex's point, a circular edge's or cylindrical face's
    own fitted axis, a planar face's normal + a point on it) that this
    function already provides, mirroring how `app.document.create_plane.
    resolve_plane_ref` was itself promoted public for the same
    cross-module-reuse reason. Behavior is unchanged - only the name and
    its `measure()` call site below moved."""
    if ref.shape_type == SubShapeType.BODY:
        # No single-entity field of its own - the whole-Body volume/mass
        # rides on `body_volumes`/`body_masses` instead (populated by
        # `measure()` for every distinct body among the refs, whether or not
        # any ref's own shape_type is BODY), so a direct Body selection
        # reports identically to selecting one of its faces/edges/vertices.
        return MeasurementResult()

    if ref.shape_type == SubShapeType.VERTEX:
        pnt = BRep_Tool.Pnt(topods.Vertex(shape))
        return MeasurementResult(point=_point(pnt))

    if ref.shape_type == SubShapeType.EDGE:
        edge = topods.Edge(shape)
        curve = BRepAdaptor_Curve(edge)
        props = GProp_GProps()
        brepgprop.LinearProperties(edge, props)
        length = props.Mass()
        if curve.GetType() == GeomAbs_Circle:
            circle = curve.Circle()
            axis = circle.Axis()
            return MeasurementResult(
                length=length,
                radius=circle.Radius(),
                diameter=circle.Radius() * 2,
                center=_point(circle.Location()),
                axis_origin=_point(axis.Location()),
                axis_direction=_vec_tuple(gp_Vec(axis.Direction().X(), axis.Direction().Y(), axis.Direction().Z())),
            )
        if curve.GetType() == GeomAbs_Line:
            # Phase 13 (`docs/assembly-scope.md` §6 `[15]`): a straight
            # edge's own infinite-line direction + a point on it (the same
            # `gp_Lin`-shaped `Location()`/`Direction()` pair a circular
            # edge's `gp_Ax1` axis already reports above) - `app.document.
            # create_plane._resolve_normal_to_edge_through_vertex`/`app.
            # document.pattern`'s identical `curve.Line()` idiom, promoted
            # here so `assembly_solver.py`'s CONCENTRIC/PARALLEL/ANGLE mate
            # dispatch (already direction-agnostic to circle-vs-line - see
            # that module's own docstring) can resolve a straight-edge mate
            # reference the exact same way it already resolves a circular
            # one, through this one shared function.
            line = curve.Line()
            direction = line.Direction()
            return MeasurementResult(
                length=length,
                axis_origin=_point(line.Location()),
                axis_direction=_vec_tuple(gp_Vec(direction.X(), direction.Y(), direction.Z())),
            )
        return MeasurementResult(length=length)

    # ref.shape_type == SubShapeType.FACE (the only remaining case - the
    # SubShapeType enum has exactly these three members).
    face = topods.Face(shape)
    surf = BRepAdaptor_Surface(face, True)
    props = GProp_GProps()
    brepgprop.SurfaceProperties(face, props)
    area = props.Mass()

    if surf.GetType() == GeomAbs_Cylinder:
        cylinder = surf.Cylinder()
        axis = cylinder.Axis()
        return MeasurementResult(
            area=area,
            radius=cylinder.Radius(),
            diameter=cylinder.Radius() * 2,
            axis_origin=_point(axis.Location()),
            axis_direction=_vec_tuple(gp_Vec(axis.Direction().X(), axis.Direction().Y(), axis.Direction().Z())),
        )

    if surf.GetType() == GeomAbs_Plane:
        plane = surf.Plane()
        normal = _outward_normal(face)
        return MeasurementResult(area=area, normal=_vec_tuple(normal), point_on_face=_point(plane.Location()))

    return MeasurementResult(area=area)


def _point_to_plane_distance(face_a: TopoDS_Face, face_b: TopoDS_Face, normal_a: gp_Vec) -> float:
    """The distance between two *parallel* planar faces' own planes -
    projects the vector between each plane's own representative point
    (`Plane().Location()`) onto the shared normal. Deliberately NOT the
    same as the generic `BRepExtrema_DistShapeShape` minimum distance
    whenever the two faces' footprints don't overlap (that would include
    the lateral offset too, via Pythagoras) - this is the "how far apart
    are these two faces" a CAD user actually means by wall thickness/gap,
    independent of how much of each face's own bounded area is directly
    across from the other."""
    origin_a = BRepAdaptor_Surface(face_a, True).Plane().Location()
    origin_b = BRepAdaptor_Surface(face_b, True).Plane().Location()
    between = gp_Vec(origin_b.X() - origin_a.X(), origin_b.Y() - origin_a.Y(), origin_b.Z() - origin_a.Z())
    return abs(between.Dot(normal_a.Normalized()))


def _directions_parallel(a: gp_Vec, b: gp_Vec) -> bool:
    return a.Crossed(b).Magnitude() <= _AXIS_ANGULAR_TOLERANCE


def _measure_pair(
    ref_a: SubShapeRef, shape_a: TopoDS_Shape, ref_b: SubShapeRef, shape_b: TopoDS_Shape
) -> MeasurementResult:
    """Always computes the generic minimum-distance/closest-points/delta
    answer first (works for every combination of vertex/edge/face), then
    layers a named result (axis distance, normal distance) on top only
    when a specific geometric relationship is actually detected - per the
    product requirement, there is no "unsupported combination" error for
    two entities; every pair gets at least the generic fields.

    Bug fix: when either (or both) operand is a circular edge (circle/arc),
    the generic `BRepExtrema_DistShapeShape` result above - the *nearest rim
    point* on that circle, wherever the other entity happens to sit - is
    replaced with a distance/points computed from that circle's own centre
    instead (see `_circle_center_shape`'s own doc comment). Two circular
    edges paired together measure true centre-to-centre (e.g. "distance
    between hole centres"); a circle paired with anything else (a vertex, a
    straight edge, a face) measures from its centre to that other entity's
    own nearest point. A cylindrical face is unaffected - it keeps its
    existing axis-based `axis_distance` treatment below, not this centre
    substitution."""
    extrema = BRepExtrema_DistShapeShape(shape_a, shape_b)
    if not extrema.IsDone() or extrema.NbSolution() < 1:
        raise _measure_failed([ref_a, ref_b])

    distance = extrema.Value()
    p1, p2 = extrema.PointOnShape1(1), extrema.PointOnShape2(1)
    delta = (p2.X() - p1.X(), p2.Y() - p1.Y(), p2.Z() - p1.Z())

    center_shape_a = _circle_center_shape(ref_a, shape_a)
    center_shape_b = _circle_center_shape(ref_b, shape_b)
    if center_shape_a is not None or center_shape_b is not None:
        center_extrema = BRepExtrema_DistShapeShape(
            center_shape_a if center_shape_a is not None else shape_a,
            center_shape_b if center_shape_b is not None else shape_b,
        )
        if center_extrema.IsDone() and center_extrema.NbSolution() >= 1:
            distance = center_extrema.Value()
            p1, p2 = center_extrema.PointOnShape1(1), center_extrema.PointOnShape2(1)
            delta = (p2.X() - p1.X(), p2.Y() - p1.Y(), p2.Z() - p1.Z())

    result = MeasurementResult(
        distance=distance,
        point_a=_point(p1),
        point_b=_point(p2),
        delta=delta,
    )

    surf_a, surf_b = _face_surface_type(ref_a, shape_a), _face_surface_type(ref_b, shape_b)

    if surf_a == GeomAbs_Cylinder and surf_b == GeomAbs_Cylinder:
        axis_a = BRepAdaptor_Surface(topods.Face(shape_a), True).Cylinder().Axis()
        axis_b = BRepAdaptor_Surface(topods.Face(shape_b), True).Cylinder().Axis()
        result.axis_distance, result.axes_parallel = _axis_to_axis_distance(axis_a, axis_b)

    elif surf_a == GeomAbs_Plane and surf_b == GeomAbs_Plane:
        face_a, face_b = topods.Face(shape_a), topods.Face(shape_b)
        normal_a = _outward_normal(face_a)
        normal_b = _outward_normal(face_b)
        if _directions_parallel(normal_a, normal_b):
            result.normal_distance = _point_to_plane_distance(face_a, face_b, normal_a)
            result.faces_parallel = True

    return result


# --- Origin items (O3a, docs/origin-scope.md section 7) -------------------------------------------------------------------
#
# An Origin item is geometry, not a sub-shape: the point (0, 0, 0), an infinite axis through it, an infinite plane through it, each in
# its Part's frame and placed by the occurrence's transform. The point is measured as a vertex is (it goes through `_measure_pair`, so
# a circle's centre rule and every existing pair answer hold). Two Origin items are measured analytically, as infinite lines and planes,
# and so is an Origin axis or plane against a picked point (a vertex, or a circle's centre as `_measure_pair` reads a circle). Against
# any other picked sub-shape the picked side stays finite: `BRepExtrema_DistShapeShape` measures it against a large stand-in of the axis
# or plane (`_FAR`), so the distance and its points are on the edge or face itself. The angle and the axis / plane distance come from
# the sub-shape's simple reading (a straight edge, a circle or a cylinder: its line; a planar face: its plane): `_direction_fields`.

# Origin item ids (`app.document.models.ORIGIN_ITEM_IDS`) -> geometry in the Part's frame. The planes' normals are `plane_geometry`'s.
_ORIGIN_AXES = {"x": (1.0, 0.0, 0.0), "y": (0.0, 1.0, 0.0), "z": (0.0, 0.0, 1.0)}
_ORIGIN_PLANE_NORMALS = {"XY": (0.0, 0.0, 1.0), "XZ": (0.0, 1.0, 0.0), "YZ": (1.0, 0.0, 0.0)}
# Half size (mm) of the stand-in edge / face used only for a sub-shape with no simple geometry: 100 m, far past any part here.
_FAR = 1.0e5


@dataclass
class _Geometry:
    """One resolved side of a measurement. `ref` / `shape` for a picked sub-shape; `origin_item` for an Origin item. `point`, `axis`
    (origin, unit direction) and `plane` (origin, unit normal) are the simple readings, in world space, `None` when not one."""

    ref: SubShapeRef | None = None
    shape: TopoDS_Shape | None = None
    origin_item: str | None = None
    point: tuple[float, float, float] | None = None
    axis: tuple[tuple[float, float, float], tuple[float, float, float]] | None = None
    plane: tuple[tuple[float, float, float], tuple[float, float, float]] | None = None


def _sub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _add(a, b):
    return (a[0] + b[0], a[1] + b[1], a[2] + b[2])


def _scale(a, k):
    return (a[0] * k, a[1] * k, a[2] * k)


def _dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _cross(a, b):
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def _norm(a):
    return math.sqrt(_dot(a, a))


def _unit(a):
    n = _norm(a)
    return _scale(a, 1.0 / n) if n > 0 else a


def _origin_geometry(item: str, transform) -> _Geometry:
    """An Origin item placed by `transform` (`None`: the open Part's own frame)."""
    origin = (0.0, 0.0, 0.0) if transform is None else tuple(apply_transform_to_point(transform, (0.0, 0.0, 0.0)))

    def placed(direction):
        return _unit(direction if transform is None else tuple(apply_transform_to_direction(transform, direction)))

    geometry = _Geometry(origin_item=item)
    if item in _ORIGIN_AXES:
        geometry.axis = (origin, placed(_ORIGIN_AXES[item]))
    elif item in _ORIGIN_PLANE_NORMALS:
        geometry.plane = (origin, placed(_ORIGIN_PLANE_NORMALS[item]))
    else:  # "origin" (the router allows only the seven ids)
        geometry.point = origin
        geometry.ref = SubShapeRef(body_id="", shape_type=SubShapeType.VERTEX, index=0)
        geometry.shape = BRepBuilderAPI_MakeVertex(gp_Pnt(*origin)).Shape()
    return geometry


def _subshape_geometry(ref: SubShapeRef, shape: TopoDS_Shape) -> _Geometry:
    """A picked sub-shape with its simple readings (see the block comment): only what `single_shape_geometry` already reads. `point`
    is set only where the sub-shape measures as a point: a vertex, or a circular edge's centre (as `_measure_pair` measures a circle)."""
    geometry = _Geometry(ref=ref, shape=shape)
    if ref.shape_type == SubShapeType.BODY:
        return geometry
    single = single_shape_geometry(ref, shape)
    if ref.shape_type == SubShapeType.VERTEX and single.point is not None:
        geometry.point = single.point
    elif ref.shape_type == SubShapeType.EDGE and single.center is not None:
        geometry.point = single.center
    if single.axis_origin is not None and single.axis_direction is not None:
        geometry.axis = (single.axis_origin, _unit(single.axis_direction))
    if single.normal is not None and single.point_on_face is not None:
        geometry.plane = (single.point_on_face, _unit(single.normal))
    return geometry


def _stand_in_shape(geometry: _Geometry) -> TopoDS_Shape:
    """The shape `BRepExtrema_DistShapeShape` measures for an Origin axis or plane against a sub-shape with no simple reading."""
    if geometry.axis is not None:
        origin, direction = geometry.axis
        return BRepBuilderAPI_MakeEdge(gp_Lin(gp_Pnt(*origin), gp_Dir(*direction)), -_FAR, _FAR).Edge()
    origin, normal = geometry.plane
    return BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(*origin), gp_Dir(*normal)), -_FAR, _FAR, -_FAR, _FAR).Face()


def _parallel(a, b) -> bool:
    return _norm(_cross(a, b)) <= _AXIS_ANGULAR_TOLERANCE


def _angle_between_lines(a, b) -> float:
    return math.degrees(math.acos(min(1.0, abs(_dot(a, b)))))


def _point_line(point, axis):
    """(closest point on the line, distance)."""
    origin, direction = axis
    foot = _add(origin, _scale(direction, _dot(_sub(point, origin), direction)))
    return foot, _norm(_sub(point, foot))


def _point_plane(point, plane):
    origin, normal = plane
    signed = _dot(_sub(point, origin), normal)
    return _sub(point, _scale(normal, signed)), abs(signed)


def _line_line(a, b) -> tuple[tuple, tuple, float, bool]:
    """(closest point on `a`, on `b`, distance, parallel), infinite lines; the distance is `_axis_to_axis_distance`'s."""
    (pa, da), (pb, db) = a, b
    distance, parallel = _axis_to_axis_distance(gp_Ax1(gp_Pnt(*pa), gp_Dir(*da)), gp_Ax1(gp_Pnt(*pb), gp_Dir(*db)))
    if parallel:
        foot, _ = _point_line(pa, b)
        return pa, foot, distance, True
    w = _sub(pa, pb)
    b_, d_, e_ = _dot(da, db), _dot(da, w), _dot(db, w)
    denominator = 1.0 - b_ * b_
    s = (b_ * e_ - d_) / denominator
    t = (e_ - b_ * d_) / denominator
    return _add(pa, _scale(da, s)), _add(pb, _scale(db, t)), distance, False


def _line_plane(axis, plane) -> tuple[tuple, tuple, float, float]:
    """(point on the line, on the plane, distance, angle in degrees): parallel, the gap; else where the line crosses the plane."""
    (pl, dl), (pp, n) = axis, plane
    sine = abs(_dot(dl, n))
    angle = math.degrees(math.asin(min(1.0, sine)))
    if sine <= _AXIS_ANGULAR_TOLERANCE:
        foot, distance = _point_plane(pl, plane)
        return pl, foot, distance, 0.0
    t = _dot(_sub(pp, pl), n) / _dot(dl, n)
    crossing = _add(pl, _scale(dl, t))
    return crossing, crossing, 0.0, angle


def _plane_plane(a, b) -> tuple[tuple, tuple, float, bool, float]:
    """(point on `a`, on `b`, distance, parallel, angle in degrees): parallel, the gap from `a`'s origin; else a point of the line
    where they cross (the one nearest `a`'s origin)."""
    (pa, na), (pb, nb) = a, b
    if _parallel(na, nb):
        foot, distance = _point_plane(pa, b)
        return pa, foot, distance, True, 0.0
    angle = _angle_between_lines(na, nb)
    u = _cross(na, nb)
    da, db = _dot(na, pa), _dot(nb, pb)
    on_both = _scale(_add(_scale(_cross(nb, u), da), _scale(_cross(u, na), db)), 1.0 / _dot(u, u))
    nearest, _ = _point_line(pa, (on_both, _unit(u)))
    return nearest, nearest, 0.0, False, angle


def _analytic_pair(a: _Geometry, b: _Geometry) -> MeasurementResult:
    """Two sides each infinite or a point: two Origin items, or an Origin axis or plane and a picked sub-shape that measures as a point
    (a vertex or a circle's centre). One side is an Origin axis or plane. `point_a` is always on `a`."""
    def result(pa, pb, distance, **fields):
        return MeasurementResult(distance=distance, point_a=pa, point_b=pb, delta=_sub(pb, pa), **fields)

    if a.origin_item is not None and (a.axis is not None or a.plane is not None):
        first, second, swapped = a, b, False
    else:
        first, second, swapped = b, a, True

    def ordered(pf, ps, distance, **fields):
        return result(ps, pf, distance, **fields) if swapped else result(pf, ps, distance, **fields)

    if second.point is not None:  # a vertex, the Origin point or a circle's centre
        if first.axis is not None:
            foot, distance = _point_line(second.point, first.axis)
        else:
            foot, distance = _point_plane(second.point, first.plane)
        return ordered(foot, second.point, distance)
    if first.axis is not None:
        if second.axis is not None:
            pf, ps, distance, parallel = _line_line(first.axis, second.axis)
            return ordered(pf, ps, distance, axis_distance=distance, axes_parallel=parallel, angle_degrees=_angle_between_lines(first.axis[1], second.axis[1]))
        pf, ps, distance, angle = _line_plane(first.axis, second.plane)
        return ordered(pf, ps, distance, angle_degrees=angle)
    if second.axis is not None:
        ps, pf, distance, angle = _line_plane(second.axis, first.plane)
        return ordered(pf, ps, distance, angle_degrees=angle)
    pf, ps, distance, parallel, angle = _plane_plane(first.plane, second.plane)
    fields = {"normal_distance": distance, "faces_parallel": True} if parallel else {}
    return ordered(pf, ps, distance, angle_degrees=angle, **fields)


def _direction_fields(origin_side: _Geometry, picked: _Geometry) -> dict:
    """What the infinite readings add to a measurement of a picked sub-shape against an Origin axis or plane: the angle, and the
    axis-to-axis or plane-to-plane distance (a straight edge's, a circle's or a cylinder's axis; a planar face's plane). `_measure_pair`
    gives two picked sub-shapes fewer of these (an `axis_distance` only for two cylinders, a `normal_distance` only for two parallel
    planar faces, no angle); against an Origin item, the direction is the point of the pick. `{}` when the sub-shape has no such
    reading (a vertex, a body, a curved edge)."""
    if origin_side.axis is not None:
        if picked.axis is not None:
            _, _, distance, parallel = _line_line(origin_side.axis, picked.axis)
            return {"axis_distance": distance, "axes_parallel": parallel, "angle_degrees": _angle_between_lines(origin_side.axis[1], picked.axis[1])}
        if picked.plane is not None:
            return {"angle_degrees": _line_plane(origin_side.axis, picked.plane)[3]}
        return {}
    if picked.axis is not None:
        return {"angle_degrees": _line_plane(picked.axis, origin_side.plane)[3]}
    if picked.plane is not None:
        _, _, distance, parallel, angle = _plane_plane(origin_side.plane, picked.plane)
        return {"angle_degrees": angle, **({"normal_distance": distance, "faces_parallel": True} if parallel else {})}
    return {}


def _measure_geometry_pair(a: _Geometry, b: _Geometry) -> MeasurementResult:
    """Two sides, at least one of them an Origin item. Points (the Origin point too) go through `_measure_pair`, as vertices. An Origin
    axis or plane is infinite, a picked sub-shape is not: the distance and its two points are to the picked edge or face itself (a point
    past its end would be wrong), and the angle and axis / plane distances come from their infinite readings (`_direction_fields`)."""
    origin_line_or_plane = [g for g in (a, b) if g.origin_item is not None and (g.axis is not None or g.plane is not None)]
    if not origin_line_or_plane:
        return _measure_pair(a.ref, a.shape, b.ref, b.shape)
    origin_side = origin_line_or_plane[0]
    other = b if origin_side is a else a
    if other.origin_item is not None or other.point is not None:
        result = _analytic_pair(a, b)
        if other.origin_item is None:  # a picked point: a circle's centre keeps its axis's readings (concentric, parallel)
            for name, value in _direction_fields(origin_side, other).items():
                setattr(result, name, value)
        return result
    # A picked edge, face or body against an Origin axis or plane: the finite sub-shape against a large stand-in line or plane.
    shape_a = a.shape if a is other else _stand_in_shape(a)
    shape_b = b.shape if b is other else _stand_in_shape(b)
    extrema = BRepExtrema_DistShapeShape(shape_a, shape_b)
    if not extrema.IsDone() or extrema.NbSolution() < 1:
        raise _measure_failed([other.ref])
    p1, p2 = _point(extrema.PointOnShape1(1)), _point(extrema.PointOnShape2(1))
    return MeasurementResult(distance=extrema.Value(), point_a=p1, point_b=p2, delta=_sub(p2, p1), **_direction_fields(origin_side, other))


def _single_origin_geometry(geometry: _Geometry) -> MeasurementResult:
    if geometry.axis is not None:
        return MeasurementResult(axis_origin=geometry.axis[0], axis_direction=geometry.axis[1])
    if geometry.plane is not None:
        return MeasurementResult(normal=geometry.plane[1], point_on_face=geometry.plane[0])
    return MeasurementResult(point=geometry.point)


def _mass_grams(volume_mm3: float, density_g_cm3: float) -> float:
    """`volume_mm3 * density_g_cm3 * 0.001` - 1 cm^3 == 1000 mm^3, so
    density in g/cm^3 is 0.001 g/mm^3. The one mass formula used everywhere
    this app computes mass (Measure, the mass-properties endpoint, STEP
    export's validation properties) - see `docs/dxf-io/00-conventions.md`'s
    "implicitly all-mm" note for why volume always arrives in mm^3."""
    return volume_mm3 * density_g_cm3 * 0.001


def _body_volumes_and_masses(
    part: Part, bodies: dict[str, TopoDS_Shape], body_ids: set[str]
) -> tuple[dict[str, float], dict[str, float]]:
    """Volume (mm^3) for every id in `body_ids` that still resolves in
    `bodies`, plus mass (g) for whichever of those also have a resolvable
    material (`Part.resolve_material`) - a Body with no material assigned
    is simply absent from the mass dict, not present with a null/zero
    value."""
    volumes: dict[str, float] = {}
    masses: dict[str, float] = {}
    for body_id in body_ids:
        body = bodies.get(body_id)
        if body is None:
            continue
        props = GProp_GProps()
        brepgprop.VolumeProperties(body, props)
        volume = abs(props.Mass())
        volumes[body_id] = volume

        material = part.resolve_material(body_id, bodies)
        if material is not None:
            masses[body_id] = _mass_grams(volume, material.density_g_cm3)
    return volumes, masses


def mass_properties(part: Part) -> tuple[dict[str, float], dict[str, float]]:
    """`(body_volumes, body_masses)` for *every* current Body in `part` -
    the `GET /parts/{part_id}/mass-properties` endpoint's own entry point,
    powering the Part Properties screen's Mass field. Deliberately its own
    explicit, on-demand call (not folded into the cheap `GET /parts/
    {part_id}`) since it requires a full `compute_part_bodies` geometry
    recompute, same reasoning `measure()` itself already has for why this
    isn't free."""
    bodies = compute_part_bodies(part)
    return _body_volumes_and_masses(part, bodies, set(bodies.keys()))


def measure(
    document: Document,
    part: Part,
    refs: list[MeasureEntityRef],
    excluded_feature_ids: frozenset[str] = frozenset(),
) -> MeasurementResult:
    """Entry point for `router.measure_entities` - `refs` must already be
    validated as length 1 or 2 (the router's job, mirroring every other
    endpoint's "payload shape in the router, resolution in here" split).

    Assembly-testing bug fix: each ref now carries its own `occurrence_id`
    (mirroring `app.document.assembly_solver`'s identical need), resolved
    via the shared `app.document.assembly.resolve_occurrence_target` -
    `""` means `part`'s own root content (the pre-existing, single-Part
    behavior, unchanged), non-empty means a placed Occurrence's target Part,
    whose local geometry is then placed into world space
    (`app.document.extrude.apply_rigid_transform_to_shape`) before measuring, so two refs picked on two
    *different* Occurrences still measure a real, physically-meaningful
    relationship (e.g. the true distance between them) rather than mixing
    two unrelated local frames. `excluded_feature_ids` only ever applies to
    `part`'s own root content (a live feature-editing preview's own
    in-progress Part) - it would not be meaningful against an unrelated
    Occurrence's target Part. Raises `missing_reference` (422) if any ref's
    `occurrence_id` doesn't resolve (`_missing_occurrence`) or its
    `body_id`/`index` doesn't (the existing `resolve_subshape_from_bodies`
    behavior, unchanged).

    Bodies are still resolved through one shared `compute_part_bodies`
    snapshot per distinct target Part (not once per ref) - two refs into
    the same Occurrence's target Part (or both into `part`'s own root
    content) still see a mutually consistent state, exactly like the
    pre-existing single-Part behavior."""
    bodies_by_part_id: dict[str, tuple[Part, dict[str, TopoDS_Shape]]] = {}
    resolved: list[_Geometry] = []
    ref_target_part_ids: list[str] = []
    for ref in refs:
        try:
            target_part, transform = resolve_occurrence_target(document, part, ref.occurrence_id)
        except KeyError:
            raise _missing_occurrence(ref.occurrence_id) from None
        ref_target_part_ids.append(target_part.id)
        if ref.origin_item is not None:
            resolved.append(_origin_geometry(ref.origin_item, transform))  # geometry only: no bodies to build
            continue
        cached = bodies_by_part_id.get(target_part.id)
        if cached is None:
            part_excluded_feature_ids = excluded_feature_ids if target_part is part else frozenset()
            target_bodies = compute_part_bodies(target_part, part_excluded_feature_ids)
            bodies_by_part_id[target_part.id] = (target_part, target_bodies)
        else:
            _, target_bodies = cached
        local_shape = resolve_subshape_from_bodies(target_bodies, ref.subshape_ref)
        shape = local_shape if transform is None else apply_rigid_transform_to_shape(local_shape, transform)
        resolved.append(_Geometry(ref=ref.subshape_ref, shape=shape))

    if len(resolved) == 1:
        only = resolved[0]
        result = _single_origin_geometry(only) if only.origin_item is not None else single_shape_geometry(only.ref, only.shape)
    elif all(g.origin_item is None for g in resolved):
        result = _measure_pair(resolved[0].ref, resolved[0].shape, resolved[1].ref, resolved[1].shape)
    else:
        a, b = (g if g.origin_item is not None else _subshape_geometry(g.ref, g.shape) for g in resolved)
        result = _measure_geometry_pair(a, b)

    # Also always computes `body_volumes`/`body_masses` for every *distinct*
    # Body among `refs` (regardless of whether any ref's own shape_type is
    # BODY - selecting a face still reports its owning Body's volume/mass),
    # grouped by whichever target Part each ref actually resolved against -
    # unchanged from the pre-existing single-Part behavior when every ref
    # shares one target Part (the overwhelmingly common case).
    body_volumes: dict[str, float] = {}
    body_masses: dict[str, float] = {}
    body_ids_by_part_id: dict[str, set[str]] = {}
    for ref, target_part_id in zip(refs, ref_target_part_ids):
        if ref.subshape_ref is not None:  # an Origin item belongs to no Body
            body_ids_by_part_id.setdefault(target_part_id, set()).add(ref.subshape_ref.body_id)
    for target_part_id, body_ids in body_ids_by_part_id.items():
        target_part, target_bodies = bodies_by_part_id[target_part_id]
        volumes, masses = _body_volumes_and_masses(target_part, target_bodies, body_ids)
        body_volumes.update(volumes)
        body_masses.update(masses)
    result.body_volumes, result.body_masses = body_volumes, body_masses
    return result
