"""The geometry of a WrapFeature: a sketch laid on a cylinder, cone, sphere or ring with its sizes kept, and raised, cut in, or made a body
or a surface of its own (docs/wrap-worker-briefs.md). Where it lands is `app.document.wrap_layout`'s; its three sets of coordinates are used
here too.

Everything that can be done flat is done flat: the sketch's shapes are joined, trimmed by the unrolled face and checked for running into
themselves as plane faces. Because the stretch from flat to the face's own `(u, v)` is the same everywhere, moving a B-spline's control
points is exact, so each piece becomes a solid between two surfaces of the same kind. Pieces that touch are made one solid before they meet
the body: otherwise walls with no thickness are left inside, which neither the volume nor `BRepCheck_Analyzer` shows."""

import dataclasses
import itertools
import logging
import math
from collections.abc import Callable, Iterable
from dataclasses import dataclass

import numpy
from fastapi import HTTPException
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BOPTools import BOPTools_AlgoTools3D
from OCC.Core.BRep import BRep_Builder, BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_BuilderAlgo, BRepAlgoAPI_Common, BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import (
    BRepBuilderAPI_MakeEdge,
    BRepBuilderAPI_MakeFace,
    BRepBuilderAPI_MakeVertex,
    BRepBuilderAPI_MakeWire,
    BRepBuilderAPI_Sewing,
    BRepBuilderAPI_Transform,
)
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepClass import BRepClass_FaceClassifier
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepFill import brepfill
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepLib import breplib
from OCC.Core.BRepTools import BRepTools_WireExplorer, breptools
from OCC.Core.ElSLib import elslib
from OCC.Core.GCPnts import GCPnts_QuasiUniformDeflection
from OCC.Core.Geom import Geom_ConicalSurface, Geom_CylindricalSurface, Geom_SphericalSurface, Geom_Surface, Geom_ToroidalSurface
from OCC.Core.Geom2d import Geom2d_BSplineCurve, Geom2d_Line, Geom2d_TrimmedCurve
from OCC.Core.Geom2dAdaptor import Geom2dAdaptor_Curve
from OCC.Core.Geom2dConvert import geom2dconvert
from OCC.Core.GeomAbs import GeomAbs_C1, GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Line, GeomAbs_Sphere, GeomAbs_Torus
from OCC.Core.GeomAPI import GeomAPI_Interpolate, geomapi
from OCC.Core.gp import gp_Ax3, gp_Dir, gp_Dir2d, gp_Lin, gp_Pln, gp_Pnt, gp_Pnt2d, gp_Trsf, gp_Vec, gp_Vec2d
from OCC.Core.GProp import GProp_GProps
from OCC.Core.IntCurvesFace import IntCurvesFace_ShapeIntersector
from OCC.Core.IntTools import IntTools_Context
from OCC.Core.ShapeFix import ShapeFix_Solid
from OCC.Core.ShapeUpgrade import ShapeUpgrade_UnifySameDomain
from OCC.Core.TColgp import TColgp_HArray1OfPnt
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_FORWARD, TopAbs_IN, TopAbs_REVERSED, TopAbs_SHELL, TopAbs_VERTEX, TopAbs_WIRE
from OCC.Core.TopExp import TopExp_Explorer, topexp
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Edge, TopoDS_Face, TopoDS_Shape, TopoDS_Vertex, TopoDS_Wire, topods
from OCC.Core.TopTools import TopTools_ListOfShape

from app.document import reference_history
from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import (
    EXTRUDABLE_STATUSES,
    OwnReferenceUnresolved,
    _explode_solids,
    _run_fuse,
    compute_part_bodies,
    face_for_profile,
    resolve_subshape_from_bodies,
    select_profiles,
)
from app.document.graph import build_feature_graph, topological_order
from app.document.models import Part, ResolvedPlane, SketchFeature, SubShapeRef, SubShapeType, WrapFeature, WrapOutput
from app.document.wrap_layout import RoundFace, RoundKind, WrapLayout, WrapLayoutError, lay_out
from app.sketch.profile import ProfileStatus, detect_profile, with_islands
from app.sketch.store import get_sketch_or_404

logger = logging.getLogger(__name__)

_OVERLAP = 0.2  # mm a tool goes past the face it starts at: faces that coincide exactly are where booleans fail
_NEAR_EDGE = 10 * _OVERLAP  # nearer than this to the edge of the face a tool starts at the face itself
_TINY_AREA = 1e-6  # mm2
_TOUCH = 1e-6  # mm
_CURVE_TOLERANCE = 1e-6
_FLAT_BASIS = ResolvedPlane(origin=(0.0, 0.0, 0.0), normal=(0.0, 0.0, 1.0), x_axis=(1.0, 0.0, 0.0), y_axis=(0.0, 1.0, 0.0))
_FLAT_PLANE = gp_Pln(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1))

WRAP_MESSAGES = {
    "wrap_face_not_supported": "Pick a face that is part of a cylinder, a cone, a sphere or a ring.",
    "wrap_sketch_not_along_axis": "The sketch faces along the axis of the face. Draw it on a plane that lies along the shaft or the hole.",
    "wrap_overlaps_itself": "It goes all the way round and runs into itself.",
    "wrap_too_deep": "The height is too large: it reaches the middle of the face.",
    "wrap_past_the_end": "It reaches the tip of the cone or a pole of the sphere.",
    "wrap_misses_face": "The sketch does not land on this face.",
    "wrap_failed": "The shape could not be made.",
    "wrap_solid_in_use": "Another feature cuts, joins or splits this body, so it cannot become a surface.",
}


def wrap_error(code: str, message: str | None = None) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": code, "message": message or WRAP_MESSAGES[code]})


# --- small helpers ---------------------------------------------------------------------------------------------------------------------


def _explore(shape: TopoDS_Shape, kind, cast) -> list:
    found, explorer = [], TopExp_Explorer(shape, kind)
    while explorer.More():
        found.append(cast(explorer.Current()))
        explorer.Next()
    return found


def _volume(shape: TopoDS_Shape) -> float:
    """To a millionth. `extrude._volume` is the quick one, which is 1% out for a wrapped disc: too coarse for the checks here."""
    props = GProp_GProps()
    brepgprop.VolumeProperties(shape, props, 1e-6)
    return props.Mass()


def _area(shape: TopoDS_Shape) -> float:
    props = GProp_GProps()
    brepgprop.SurfaceProperties(shape, props)
    return abs(props.Mass())


def _faces(shape: TopoDS_Shape) -> list[TopoDS_Face]:
    """The faces of a flat result, without the crumbs a boolean may leave."""
    return [face for face in _explore(shape, TopAbs_FACE, topods.Face) if _area(face) > _TINY_AREA]


@dataclass(frozen=True)
class _Box:
    p0: float
    p1: float
    q0: float
    q1: float

    def moved(self, dp: float, dq: float) -> "_Box":
        return _Box(self.p0 + dp, self.p1 + dp, self.q0 + dq, self.q1 + dq)

    def meets(self, other: "_Box") -> bool:
        return (
            self.p0 <= other.p1 + _TOUCH and other.p0 <= self.p1 + _TOUCH and self.q0 <= other.q1 + _TOUCH and other.q0 <= self.q1 + _TOUCH
        )

    def inside(self, other: "_Box") -> bool:
        return (
            self.p0 >= other.p0 - _TOUCH and self.p1 <= other.p1 + _TOUCH and self.q0 >= other.q0 - _TOUCH and self.q1 <= other.q1 + _TOUCH
        )


def _box(shapes: TopoDS_Shape | Iterable[TopoDS_Shape]) -> _Box:
    bounds = Bnd_Box()
    for shape in [shapes] if isinstance(shapes, TopoDS_Shape) else shapes:
        brepbndlib.AddOptimal(shape, bounds, False, False)
    p0, q0, _, p1, q1, _ = bounds.Get()
    gap = bounds.GetGap()
    return _Box(p0 + gap, p1 - gap, q0 + gap, q1 - gap)


def _shape_list(shapes: Iterable[TopoDS_Shape]) -> TopTools_ListOfShape:
    result = TopTools_ListOfShape()
    for shape in shapes:
        result.Append(shape)
    return result


def _boolean(operation, arguments: list[TopoDS_Shape], tools: list[TopoDS_Shape], fuzzy: float = 0.0):
    """A finished boolean that leaves its arguments alone (see `extrude._run_fuse`). `fuzzy`: how far apart (mm) things may be and still meet."""
    operation.SetNonDestructive(True)
    if fuzzy:
        operation.SetFuzzyValue(fuzzy)
    operation.SetArguments(_shape_list(arguments))
    if tools:
        operation.SetTools(_shape_list(tools))
    operation.Build()
    if not operation.IsDone():
        raise wrap_error("wrap_failed")
    return operation


def _compound(shapes: list[TopoDS_Shape]) -> TopoDS_Shape:
    if len(shapes) == 1:
        return shapes[0]
    builder, compound = BRep_Builder(), TopoDS_Compound()
    builder.MakeCompound(compound)
    for shape in shapes:
        builder.Add(compound, shape)
    return compound


def _groups(count: int, together: Callable[[int, int], bool]) -> list[list[int]]:
    """`range(count)` in groups of what is `together`, directly or through others."""
    group_of = list(range(count))
    for i, j in itertools.combinations(range(count), 2):
        if group_of[i] != group_of[j] and together(i, j):
            old, new = group_of[j], group_of[i]
            group_of = [new if g == old else g for g in group_of]
    return [[i for i in range(count) if group_of[i] == g] for g in dict.fromkeys(group_of)]


def _slid(shape: TopoDS_Shape, dp: float, dq: float) -> TopoDS_Shape:
    move = gp_Trsf()
    move.SetTranslation(gp_Vec(dp, dq, 0))
    return shape.Moved(TopLoc_Location(move))


def _rectangle(box: _Box) -> TopoDS_Face:
    return BRepBuilderAPI_MakeFace(_FLAT_PLANE, box.p0, box.p1, box.q0, box.q1).Face()


def _joined(faces: list[TopoDS_Face]) -> list[TopoDS_Face]:
    """Flat faces with those that touch or overlap made one."""
    boxes = [_box(face) for face in faces]
    result: list[TopoDS_Face] = []
    for group in _groups(len(faces), lambda i, j: boxes[i].meets(boxes[j])):
        if len(group) == 1:
            result.append(faces[group[0]])
            continue
        fused = _boolean(BRepAlgoAPI_Fuse(), [faces[group[0]]], [faces[i] for i in group[1:]]).Shape()
        unify = ShapeUpgrade_UnifySameDomain(fused, True, True, False)
        unify.Build()
        result.extend(_faces(unify.Shape()))
    return result


# --- the face, unrolled ----------------------------------------------------------------------------------------------------------------


def _xyz(point) -> tuple[float, float, float]:
    return (point.X(), point.Y(), point.Z())


_KINDS = {
    GeomAbs_Cylinder: (RoundKind.CYLINDER, "Cylinder"),
    GeomAbs_Cone: (RoundKind.CONE, "Cone"),
    GeomAbs_Sphere: (RoundKind.SPHERE, "Sphere"),
    GeomAbs_Torus: (RoundKind.TORUS, "Torus"),
}


class _Unrolled:
    """`face` laid flat for a sketch: `outline` is one copy of it, `split` lays as many side by side as are needed. With `kernel_out` +1 the
    kernel's own normal of the surface points up, away from the axis."""

    def __init__(self, face: TopoDS_Face, basis: ResolvedPlane, **placing) -> None:
        self.face = topods.Face(face.Oriented(TopAbs_FORWARD))
        self.adaptor = BRepAdaptor_Surface(self.face)
        if self.adaptor.GetType() not in _KINDS:
            raise wrap_error("wrap_face_not_supported")
        self.u0, self.u1, self.v0, self.v1 = breptools.UVBounds(self.face)
        # The face is described from the place in its middle, whatever way round the kernel measures it.
        middle, along_u, along_v = gp_Pnt(), gp_Vec(), gp_Vec()
        self.adaptor.D1((self.u0 + self.u1) / 2, (self.v0 + self.v1) / 2, middle, along_u, along_v)
        try:
            round_face = self._round_face(middle, along_v)
            whole_ball = round_face.kind == RoundKind.SPHERE and not self._ball_edges()
            level_with = round_face.point if whole_ball else _xyz(middle)
            self.layout = lay_out(round_face, basis, covers_height=self._covers_height, level_with=level_with, **placing)
        except WrapLayoutError as exc:
            raise wrap_error(exc.code) from None
        if round_face.kind == RoundKind.SPHERE and abs(gp_Vec(*round_face.axis).Dot(gp_Vec(*self.layout.axis))) < 1 - 1e-14:
            # A ball has no axis of its own: the kernel measures this face round another one than the sketch's.
            self.kernel_out = math.copysign(1.0, along_u.Crossed(along_v).Dot(gp_Vec(gp_Pnt(*round_face.point), middle)))
            self.tube_closed = False
            self.outline, self.is_plain = self._flat_ball()
            self.closed = self.is_plain or self._goes_all_round()
            return
        self._set_map(middle, along_u, along_v)
        self.closed = self.u1 - self.u0 > 2 * math.pi - 1e-6
        self.tube_closed = self.layout.kind == RoundKind.TORUS and self.v1 - self.v0 > 2 * math.pi - 1e-6
        outline, self.is_plain = self._flat_wires()
        self.outline = [outline]

    def _ball_edges(self) -> list[TopoDS_Edge]:
        """The true edges of a sphere's face, without the kernel's seam and poles."""
        edges = _explore(self.face, TopAbs_EDGE, topods.Edge)
        return [edge for edge in edges if not BRep_Tool.Degenerated(edge) and not BRep_Tool.IsClosed(edge, self.face)]

    def _flat_ball(self) -> tuple[list[TopoDS_Face], bool]:
        """`_flat_wires` for a sphere's face whose own axis is not the sketch's: the edges are followed in space, and what lies between them,
        flat, is kept where the ball is there. Within 5 degrees of the poles, where nothing may be wrapped, the edges are left out."""
        layout = self.layout
        half = layout.period / 2
        low, high = ((side * math.pi / 2 - layout.v0) / layout.kv for side in (-1, 1))
        edges = self._ball_edges()
        if not edges:
            return [_rectangle(_Box(-half, half, low, high))], True
        short = math.radians(5) / layout.kv
        window = _Box(-half, half, low + short, high - short)
        flat = [line for edge in edges for line in _edge_on_ball(BRepAdaptor_Curve(edge), layout, window)]
        copies = [_slid(line, k * layout.period, 0) for line in flat for k in _turns_between(_box(line), window, layout.period)]
        parts = [_rectangle(window)]
        if copies:
            # Edges in space end only as near each other as their common vertex allows, and a gap would leave the outline open.
            corners = [vertex for edge in edges for vertex in _explore(edge, TopAbs_VERTEX, topods.Vertex)]
            gap = 4 * max((BRep_Tool.Tolerance(vertex) for vertex in corners), default=0.0)
            parts = _faces(_boolean(BRepAlgoAPI_BuilderAlgo(), [*parts, *copies], [], fuzzy=min(gap, 1e-3)).Shape())
        kept = [part for part in parts if self._has_ball_at(part)]
        if not kept:  # only a pole is left of the ball
            raise wrap_error("wrap_past_the_end")
        return _joined(kept), False

    def _has_ball_at(self, flat: TopoDS_Face) -> bool:
        inside = gp_Pnt()
        BOPTools_AlgoTools3D.PointInFace(flat, inside, gp_Pnt2d(), IntTools_Context())
        at, _ = self.layout.point(inside.X(), inside.Y())
        u, v = elslib.Parameters(self.adaptor.Sphere(), gp_Pnt(*at))
        u = self.u0 + (u - self.u0) % (2 * math.pi)
        return BRepClass_FaceClassifier(self.face, gp_Pnt2d(u, v), 1e-9).State() == TopAbs_IN

    def _goes_all_round(self) -> bool:
        pair = [_slid(face, dp, 0) for face in self.outline for dp in (0.0, self.layout.period)]
        return any(_box(face).p1 - _box(face).p0 > self.layout.period + 1e-6 for face in _joined([topods.Face(f) for f in pair]))

    def _round_face(self, middle: gp_Pnt, along_v: gp_Vec) -> RoundFace:
        kind, name = _KINDS[self.adaptor.GetType()]
        surface = getattr(self.adaptor, name)()
        centre = surface.Location()
        axis = surface.Position().Direction()
        if kind == RoundKind.CYLINDER:
            return RoundFace(kind, _xyz(centre), _xyz(axis), surface.Radius())
        if kind == RoundKind.SPHERE:
            return RoundFace(kind, _xyz(centre), _xyz(axis), surface.Radius())
        if kind == RoundKind.TORUS:
            return RoundFace(kind, _xyz(centre), _xyz(axis), surface.MinorRadius(), ring_radius=surface.MajorRadius())
        height = gp_Vec(centre, middle).Dot(gp_Vec(axis))
        foot = centre.Translated(gp_Vec(axis).Multiplied(height))
        outwards = gp_Vec(foot, middle)
        widening = along_v.Dot(outwards.Normalized()) * math.copysign(1, along_v.Dot(gp_Vec(axis)))
        return RoundFace(kind, _xyz(foot), _xyz(axis), outwards.Magnitude(), half_angle=math.asin(max(-1.0, min(1.0, widening))))

    def _covers_height(self, axis, v: float) -> bool:
        """Whether a ring's face reaches the tube angle `v`, measured with `axis` up."""
        if self.adaptor.Torus().Position().Direction().Dot(gp_Dir(*axis)) < 0:
            v = -v
        return (v - self.v0 + 1e-9) % (2 * math.pi) <= self.v1 - self.v0 + 2e-9

    def _set_map(self, middle: gp_Pnt, along_u: gp_Vec, along_v: gp_Vec) -> None:
        """`p = pu * U + p0` and `q = qv * V + q0`, from the kernel's `(U, V)` of the face to flat."""
        layout = self.layout
        axis, zero = gp_Vec(*layout.axis), gp_Vec(*layout.middle)
        from_origin = gp_Vec(gp_Pnt(*layout.origin), middle)
        height = from_origin.Dot(axis)
        outwards = from_origin.Subtracted(axis.Multiplied(height))
        u = math.atan2(outwards.Dot(axis.Crossed(zero)), outwards.Dot(zero))
        if layout.kind in (RoundKind.CYLINDER, RoundKind.CONE):
            v, up_the_face = height / math.cos(layout.half_angle), axis
        else:
            v = math.atan2(height, outwards.Magnitude() - layout.ring_radius)
            v = layout.v0 + math.remainder(v - layout.v0, 2 * math.pi)  # `v0` goes past half a turn on the inside of a ring
            up_the_face = axis.Multiplied(math.cos(v)).Subtracted(outwards.Normalized().Multiplied(math.sin(v)))
        u_sign = math.copysign(1, along_u.Dot(axis.Crossed(outwards)))
        v_sign = math.copysign(1, along_v.Dot(up_the_face))
        self.pu, self.qv = u_sign / layout.ku, v_sign / layout.kv
        self.p0 = u / layout.ku - self.pu * (self.u0 + self.u1) / 2
        self.q0 = (v - layout.v0) / layout.kv - self.qv * (self.v0 + self.v1) / 2
        _, normal = layout.point(self.pu * (self.u0 + self.u1) / 2 + self.p0, self.qv * (self.v0 + self.v1) / 2 + self.q0)
        # The kernel's own normal points away from the material unless the face is reversed; `__init__` turned the face forward.
        self.kernel_out = 1.0 if along_u.Crossed(along_v).Dot(gp_Vec(*normal)) > 0 else -1.0

    def _flat_wires(self) -> tuple[TopoDS_Face, bool]:
        """One copy of the face, flat, and whether it is a plain rectangle all the way round (then no copies need joining)."""
        outer = breptools.OuterWire(self.face)
        wires = [w for w in _explore(self.face, TopAbs_WIRE, topods.Wire)]
        wires.sort(key=lambda w: not w.IsSame(outer))
        rings = [self._flat_wire(w) for w in wires]
        maker = BRepBuilderAPI_MakeFace(_FLAT_PLANE, rings[0], True)
        area = _box(maker.Face())
        for ring in rings[1:]:
            ring = _slid_wire_near(ring, area, self.layout)
            counterclockwise = _signed_area(_runs(ring, BRepBuilderAPI_MakeFace(_FLAT_PLANE, ring, True).Face())) > 0
            maker.Add(topods.Wire(ring.Reversed()) if counterclockwise else ring)
        face = maker.Face()
        rectangle = abs(_area(face) - (area.p1 - area.p0) * (area.q1 - area.q0)) < 1e-9 * max(1.0, _area(face))
        return face, rectangle and self.closed and not self.tube_closed

    def _flat_wire(self, wire: TopoDS_Wire) -> TopoDS_Wire:
        curves: list[tuple[Geom2d_BSplineCurve | None, gp_Pnt2d, gp_Pnt2d]] = []
        explorer = BRepTools_WireExplorer(wire, self.face)
        while explorer.More():
            edge = explorer.Current()
            explorer.Next()
            curve, first, last = BRep_Tool.CurveOnSurface(edge, self.face)
            spline = None
            if Geom2dAdaptor_Curve(curve, first, last).GetType() == GeomAbs_Line:
                ends = [self._flat_point(curve.Value(t)) for t in (first, last)]
            else:
                spline = geom2dconvert.CurveToBSplineCurve(Geom2d_TrimmedCurve(curve, first, last))
                for i in range(1, spline.NbPoles() + 1):
                    spline.SetPole(i, self._flat_point(spline.Pole(i)))
                ends = [spline.StartPoint(), spline.EndPoint()]
            if edge.Orientation() == TopAbs_REVERSED:
                ends.reverse()
                if spline is not None:
                    spline.Reverse()
            if spline is not None or ends[0].Distance(ends[1]) > 1e-7:
                curves.append((spline, ends[0], ends[1]))
        corners = [
            BRepBuilderAPI_MakeVertex(gp_Pnt((a.X() + b.X()) / 2, (a.Y() + b.Y()) / 2, 0)).Vertex()
            for (_, _, a), (_, b, _) in zip([curves[-1], *curves[:-1]], curves, strict=True)
        ]
        maker = BRepBuilderAPI_MakeWire()
        for i, (spline, _, _) in enumerate(curves):
            start, end = corners[i], corners[(i + 1) % len(corners)]
            if spline is None:
                maker.Add(BRepBuilderAPI_MakeEdge(start, end).Edge())
                continue
            for index, corner in ((1, start), (spline.NbPoles(), end)):
                at = BRep_Tool.Pnt(corner)
                spline.SetPole(index, gp_Pnt2d(at.X(), at.Y()))
            maker.Add(BRepBuilderAPI_MakeEdge(geomapi.To3d(spline, _FLAT_PLANE), start, end, spline.FirstParameter(), spline.LastParameter()).Edge())
        return maker.Wire()

    def _flat_point(self, uv: gp_Pnt2d) -> gp_Pnt2d:
        return gp_Pnt2d(self.pu * uv.X() + self.p0, self.qv * uv.Y() + self.q0)

    def _copies(self, box: _Box) -> list[TopoDS_Face]:
        """The copies of the face, whole turns apart, that `box` meets; joined where the face closes on itself."""
        own = _box(self.outline)
        rounds = _turns(own.p0, own.p1, box.p0, box.p1, self.layout.period)
        copies = [topods.Face(_slid(face, dp, dq)) for face in self.outline for dp in rounds for dq in self._tube_turns(box)]
        return _joined(copies) if self.closed or self.tube_closed or len(self.outline) > 1 else copies

    def _tube_turns(self, box: _Box) -> list[float]:
        own, tube = _box(self.outline), self.layout.tube_period
        return _turns(own.q0, own.q1, box.q0, box.q1, tube) if tube else [0.0]

    def is_near_edge(self, faces: list[TopoDS_Face]) -> bool:
        """Whether any of flat `faces` crosses an edge of the face, or comes near one."""
        around = _grown(_box(faces), 2 * _NEAR_EDGE)
        edges = [(edge, _box(edge)) for copy in self._laid_over(around) for edge in _explore(copy, TopAbs_EDGE, topods.Edge)]
        for face in faces:
            reach = _grown(_box(face), _NEAR_EDGE)
            if any(reach.meets(box) and BRepExtrema_DistShapeShape(face, edge).Value() < _NEAR_EDGE for edge, box in edges):
                return True
        return False

    def _laid_over(self, box: _Box) -> list[TopoDS_Face]:
        """The face as often as it takes to lie under all of `box`."""
        if not self.is_plain:
            return self._copies(box)
        own = _box(self.outline)
        return [_rectangle(_Box(box.p0 - 1, box.p1 + 1, own.q0 + dq, own.q1 + dq)) for dq in self._tube_turns(box)]

    def split(self, faces: list[TopoDS_Face]) -> list[tuple[TopoDS_Face, list[TopoDS_Face], list[TopoDS_Face]]]:
        """For each of flat `faces`: itself, what of it lies on the face (just itself, untouched, when it lies there whole), and the rest."""
        copies = self._laid_over(_box(faces))
        result = []
        for face in faces:
            if self.is_plain and any(_box(face).inside(_box(copy)) for copy in copies):
                result.append((face, [face], []))
                continue
            on = _faces(_boolean(BRepAlgoAPI_Common(), [face], copies).Shape()) if copies else []
            whole = _area(face)
            if on and sum(map(_area, on)) > whole - max(_TINY_AREA, 1e-9 * whole):
                result.append((face, [face], []))
            else:
                result.append((face, on, _faces(_boolean(BRepAlgoAPI_Cut(), [face], copies).Shape()) if on else [face]))
        return result

    def outline_in_sketch(self) -> list[list[tuple[float, float]]]:
        """The face's wires in the sketch's coordinates, as closed runs of points. A face that closes on itself is shown once, cut open
        opposite the middle of the sketch's side."""
        own, half = _box(self.outline), self.layout.period / 2
        tube = self.layout.tube_period
        middle_q = 0.0 if tube and self.tube_closed else (own.q0 + own.q1) / 2
        half_q = tube / 2 if tube and self.tube_closed else (own.q1 - own.q0) / 2 + 1
        if self.closed:
            window = _Box(-half, half, middle_q - half_q, middle_q + half_q)
            faces = [topods.Face(_rectangle(_Box(-half, half, own.q0, own.q1)))] if self.is_plain else self.split([_rectangle(window)])[0][1]
        else:
            turns = round(-((own.p0 + own.p1) / 2) / self.layout.period)
            faces = [topods.Face(_slid(face, turns * self.layout.period, 0)) for face in self.outline]
        lines = []
        for face in faces:
            for wire in _explore(face, TopAbs_WIRE, topods.Wire):
                points = [(p.X(), p.Y()) for run in _runs(wire, face) for p in run.sampled()[:-1]]
                lines.append([self.layout.to_sketch(*p) for p in [*points, points[0]]])
        return lines


def _turns(own0: float, own1: float, low: float, high: float, period: float) -> list[float]:
    """The whole turns that bring `own0..own1` onto some of `low..high`."""
    first, last = math.ceil((low - own1) / period - 1e-9), math.floor((high - own0) / period + 1e-9)
    return [k * period for k in range(first, last + 1)]


def _turns_between(box: _Box, window: _Box, period: float) -> list[int]:
    return [round(move / period) for move in _turns(box.p0, box.p1, window.p0, window.p1, period)]


def _grown(box: _Box, by: float) -> _Box:
    return _Box(box.p0 - by, box.p1 + by, box.q0 - by, box.q1 + by)


def _edge_on_ball(edge: BRepAdaptor_Curve, layout: WrapLayout, window: _Box) -> list[TopoDS_Edge]:
    """An edge that lies on a sphere, flat: a line or a close curve for each run of it between the lowest and highest `q` of `window`."""
    first, last = edge.FirstParameter(), edge.LastParameter()

    def flat(t: float, near: float) -> tuple[float, float]:
        p, q = layout.flat_of(_xyz(edge.Value(t)))
        return near + math.remainder(p - near, layout.period), q

    def is_in(t: float) -> bool:
        return window.q0 <= layout.flat_of(_xyz(edge.Value(t)))[1] <= window.q1

    def crossing(inside: float, outside: float) -> float:
        while abs(outside - inside) > 1e-12 * (last - first):
            middle = (inside + outside) / 2
            inside, outside = (middle, outside) if is_in(middle) else (inside, middle)
        return inside

    steps = [first + (last - first) * i / 240 for i in range(241)]
    steps[-1] = last
    runs: list[tuple[float, float]] = []
    start = first if is_in(first) else None
    for before, after in itertools.pairwise(steps):
        if start is None and is_in(after):
            start = crossing(after, before)
        elif start is not None and not is_in(after):
            runs.append((start, crossing(before, after)))
            start = None
    if start is not None:
        runs.append((start, last))
    result = []
    for low, high in runs:
        near = flat(low, 0.0)[0]
        for a, b in ((low, (low + high) / 2), ((low + high) / 2, high)):  # in halves: a run may close on itself
            line, near = _curve_through(lambda t, at: flat(t, at), a, b, near)
            result.extend(line)
    return result


def _curve_through(place: Callable[[float, float], tuple[float, float]], first: float, last: float, near: float) -> tuple[list[TopoDS_Edge], float]:
    """The flat curve through `place(t, p of the place before)`, within 1e-7 mm where that can be had; and the `p` it ends at."""
    count = 32
    while True:
        places = []
        for i in range(2 * count + 1):
            places.append(place(first + (last - first) * i / (2 * count), places[-1][0] if places else near))
        ends, end = (places[0], places[-1]), places[-1][0]
        if math.dist(*ends) < 1e-7 and max(math.dist(at, ends[0]) for at in places) < 1e-7:
            return [], end
        for k in (0, 1):
            if max(abs(at[k] - ends[0][k]) for at in places) < 1e-8:  # along or square to the axis: an exact line
                return [BRepBuilderAPI_MakeEdge(gp_Pnt(*ends[0], 0), gp_Pnt(*ends[1], 0)).Edge()], end
        points = TColgp_HArray1OfPnt(1, count + 1)
        for i in range(count + 1):
            points.SetValue(i + 1, gp_Pnt(*places[2 * i], 0))
        maker = GeomAPI_Interpolate(points, False, 1e-9)
        maker.Perform()
        curve = maker.Curve()
        # Half way between its points the curve is furthest from the true one.
        edge = BRepBuilderAPI_MakeEdge(curve).Edge()
        between = [BRepBuilderAPI_MakeVertex(gp_Pnt(*places[i], 0)).Vertex() for i in range(1, 2 * count, count // 4)]
        between.append(BRepBuilderAPI_MakeVertex(gp_Pnt(*places[-2], 0)).Vertex())
        if count >= 1024 or max(BRepExtrema_DistShapeShape(at, edge).Value() for at in between) < 1e-7:
            return [edge], end
        count *= 2


def _slid_wire_near(wire: TopoDS_Wire, area: _Box, layout: WrapLayout) -> TopoDS_Wire:
    """A hole's wire moved by whole turns to where the face's outer wire is."""
    box = _box(wire)
    dp = round(((area.p0 + area.p1) - (box.p0 + box.p1)) / 2 / layout.period) * layout.period
    tube = layout.tube_period
    dq = round(((area.q0 + area.q1) - (box.q0 + box.q1)) / 2 / tube) * tube if tube else 0.0
    if box.moved(dp, dq).inside(area) or not box.inside(area):
        return topods.Wire(_slid(wire, dp, dq))
    return wire


# --- a flat face's edges, in order -----------------------------------------------------------------------------------------------------


@dataclass
class _Run:
    """One edge of a flat face, in the direction its wire goes. `spline` is None for a straight one."""

    spline: Geom2d_BSplineCurve | None
    start: gp_Pnt2d
    end: gp_Pnt2d
    start_vertex: TopoDS_Vertex
    end_vertex: TopoDS_Vertex

    @property
    def goes_along(self) -> bool:
        return self.spline is None and abs(self.end.X() - self.start.X()) < 1e-7

    @property
    def goes_round(self) -> bool:
        return self.spline is None and not self.goes_along and abs(self.end.Y() - self.start.Y()) < 1e-7

    def turned(self) -> "_Run":
        spline = None
        if self.spline is not None:
            spline = Geom2d_BSplineCurve.DownCast(self.spline.Reversed())
        return _Run(spline, self.end, self.start, self.end_vertex, self.start_vertex)

    def sampled(self, deflection: float = 0.02) -> list[gp_Pnt2d]:
        if self.spline is None:
            return [self.start, self.end]
        points = GCPnts_QuasiUniformDeflection(Geom2dAdaptor_Curve(self.spline), deflection)
        return [self.start, *(gp_Pnt2d(points.Value(i).X(), points.Value(i).Y()) for i in range(2, points.NbPoints())), self.end]

    def integral(self, weight: Callable[[float], float]) -> float:
        """The integral of `p * weight(q)` along the run, over `q`: added up round a face it is the integral of `weight` over the face."""
        total = 0.0
        if self.spline is None:
            dp, dq = self.end.X() - self.start.X(), self.end.Y() - self.start.Y()
            return sum(w * (self.start.X() + t * dp) * weight(self.start.Y() + t * dq) * dq for t, w in _GAUSS)
        point, slope = gp_Pnt2d(), gp_Vec2d()
        for i in range(1, self.spline.NbKnots()):
            low, high = self.spline.Knot(i), self.spline.Knot(i + 1)
            for t, w in _GAUSS:
                self.spline.D1(low + t * (high - low), point, slope)
                total += w * (high - low) * point.X() * weight(point.Y()) * slope.Y()
        return total


_GAUSS = [((x + 1) / 2, w / 2) for x, w in zip(*(a.tolist() for a in numpy.polynomial.legendre.leggauss(16)), strict=True)]


def _runs(wire: TopoDS_Wire, face: TopoDS_Face) -> list[_Run]:
    runs = []
    explorer = BRepTools_WireExplorer(wire, face)
    while explorer.More():
        edge = topods.Edge(explorer.Current())
        explorer.Next()
        curve, first, last = BRep_Tool.Curve(edge)
        flat = Geom2d_TrimmedCurve(geomapi.To2d(curve, _FLAT_PLANE), first, last)
        ends = topexp.FirstVertex(edge), topexp.LastVertex(edge)
        corners = [gp_Pnt2d(p.X(), p.Y()) for p in map(BRep_Tool.Pnt, ends)]
        spline = None
        if Geom2dAdaptor_Curve(flat).GetType() != GeomAbs_Line:
            spline = geom2dconvert.CurveToBSplineCurve(flat)
            if spline.IsPeriodic():
                spline.SetNotPeriodic()
            spline.SetPole(1, corners[0])
            spline.SetPole(spline.NbPoles(), corners[1])
        run = _Run(spline, *corners, *ends)
        runs.append(run.turned() if edge.Orientation() == TopAbs_REVERSED else run)
    return runs


def _signed_area(runs: list[_Run]) -> float:
    return sum(run.integral(lambda q: 1.0) for run in runs)


def _loops(face: TopoDS_Face) -> list[list[_Run]]:
    """The outer edge of a flat face counterclockwise, then each hole clockwise."""
    outer = breptools.OuterWire(face)
    wires = sorted(_explore(face, TopAbs_WIRE, topods.Wire), key=lambda w: not w.IsSame(outer))
    loops = []
    for i, wire in enumerate(wires):
        runs = _runs(wire, face)
        if (_signed_area(runs) > 0) != (i == 0):
            runs = [run.turned() for run in reversed(runs)]
        loops.append(runs)
    return loops


def _over(face: TopoDS_Face, weight: Callable[[float], float]) -> float:
    """The integral of `weight(q)` over a flat face."""
    return sum(run.integral(weight) for loop in _loops(face) for run in loop)


# --- from flat to round -----------------------------------------------------------------------------------------------------------------


def _surface(layout: WrapLayout, middle_u: float, up: float, zero_v: float) -> Geom_Surface:
    """The face's whole surface moved `up` mm away from its axis, with its seam opposite the angle `middle_u`. A cone's `v` counts from
    `zero_v`: at the height of the sketch's origin a cone moved inwards may already have come to its tip."""
    axis = gp_Vec(*layout.axis)
    origin = gp_Pnt(*layout.origin)
    seam = gp_Dir(*layout.direction(middle_u + math.pi))
    if layout.kind == RoundKind.CONE:
        origin.Translate(axis.Multiplied(zero_v * math.cos(layout.half_angle) - up * math.sin(layout.half_angle)))
        radius = layout.cone_radius(zero_v) + up * math.cos(layout.half_angle)
        return Geom_ConicalSurface(gp_Ax3(origin, gp_Dir(axis), seam), layout.half_angle, radius)
    frame = gp_Ax3(origin, gp_Dir(axis), seam)
    if layout.kind == RoundKind.CYLINDER:
        return Geom_CylindricalSurface(frame, layout.radius + up)
    if layout.kind == RoundKind.SPHERE:
        return Geom_SphericalSurface(frame, layout.radius + up)
    return Geom_ToroidalSurface(frame, layout.ring_radius, layout.radius + up)


class _Cap:
    """A flat face laid on the surface `up` mm from the round face: its edges, in the order of `loops`, and the face itself."""

    def __init__(self, layout: WrapLayout, middle_u: float, up: float, loops: list[list[_Run]]) -> None:
        self.layout, self.shift = layout, math.pi - middle_u
        self.zero_v = loops[0][0].start.Y() if layout.kind == RoundKind.CONE else 0.0
        self.surface = _surface(layout, middle_u, up, self.zero_v)
        self.vertices: dict[TopoDS_Vertex, TopoDS_Vertex] = {}
        self.edges = [[self._edge(run) for run in loop] for loop in loops]

    def _uv(self, at: gp_Pnt2d) -> gp_Pnt2d:
        u, v = self.layout.angles(at.X(), at.Y())
        return gp_Pnt2d(u + self.shift, v - self.zero_v)

    def vertex(self, flat: TopoDS_Vertex) -> TopoDS_Vertex:
        key = topods.Vertex(flat.Oriented(TopAbs_FORWARD))
        if key not in self.vertices:
            at = BRep_Tool.Pnt(flat)
            uv = self._uv(gp_Pnt2d(at.X(), at.Y()))
            vertex = TopoDS_Vertex()
            BRep_Builder().MakeVertex(vertex, self.surface.Value(uv.X(), uv.Y()), _CURVE_TOLERANCE)
            self.vertices[key] = vertex
        return self.vertices[key]

    def _edge(self, run: _Run) -> TopoDS_Edge:
        start, end = self.vertex(run.start_vertex), self.vertex(run.end_vertex)
        if run.goes_along or run.goes_round:
            return self._straight_edge(self._uv(run.start), self._uv(run.end), start, end, run.goes_along)
        if run.spline is None:
            curve = geom2dconvert.CurveToBSplineCurve(_segment(run.start, run.end))
        else:
            curve = Geom2d_BSplineCurve.DownCast(run.spline.Copy())
        for i in range(1, curve.NbPoles() + 1):
            curve.SetPole(i, self._uv(curve.Pole(i)))
        maker = BRepBuilderAPI_MakeEdge(curve, self.surface, start, end, curve.FirstParameter(), curve.LastParameter())
        if not maker.IsDone():
            raise wrap_error("wrap_failed")
        edge = maker.Edge()
        breplib.BuildCurves3d(edge, _CURVE_TOLERANCE, GeomAbs_C1, 14, 200)
        return edge

    def _straight_edge(self, a: gp_Pnt2d, b: gp_Pnt2d, start: TopoDS_Vertex, end: TopoDS_Vertex, along: bool) -> TopoDS_Edge:
        """Along the face or square to that: a true line or circle, so that the side it stands on can be a true plane."""
        low, high = (a.Y(), b.Y()) if along else (a.X(), b.X())
        curve = self.surface.UIso((a.X() + b.X()) / 2) if along else self.surface.VIso((a.Y() + b.Y()) / 2)
        flat = Geom2d_Line(gp_Pnt2d((a.X() + b.X()) / 2, 0), gp_Dir2d(0, 1)) if along else Geom2d_Line(gp_Pnt2d(0, (a.Y() + b.Y()) / 2), gp_Dir2d(1, 0))
        backwards = low > high
        if backwards:
            low, high, start, end = high, low, end, start
        builder, edge = BRep_Builder(), TopoDS_Edge()
        builder.MakeEdge(edge, curve, _CURVE_TOLERANCE)
        builder.UpdateEdge(edge, flat, self.surface, TopLoc_Location(), _CURVE_TOLERANCE)
        builder.Add(edge, start.Oriented(TopAbs_FORWARD))
        builder.Add(edge, end.Oriented(TopAbs_REVERSED))
        builder.Range(edge, low, high)
        return topods.Edge(edge.Reversed()) if backwards else edge

    def face(self) -> TopoDS_Face:
        builder, face = BRep_Builder(), TopoDS_Face()
        builder.MakeFace(face, self.surface, _CURVE_TOLERANCE)
        for edges in self.edges:
            wire = TopoDS_Wire()
            builder.MakeWire(wire)
            for edge in edges:
                builder.Add(wire, edge)
            wire.Closed(True)
            builder.Add(face, wire.Reversed() if self.layout.kv < 0 else wire)
        return face


def _segment(a: gp_Pnt2d, b: gp_Pnt2d) -> Geom2d_TrimmedCurve:
    return Geom2d_TrimmedCurve(Geom2d_Line(a, gp_Dir2d(b.X() - a.X(), b.Y() - a.Y())), 0.0, a.Distance(b))


def _solid(layout: WrapLayout, flat: TopoDS_Face, low: float, high: float) -> TopoDS_Shape:
    """The flat face `flat` (at most half a turn wide) as a solid from `low` to `high` mm away from the axis, measured from the round face."""
    box, loops = _box(flat), _loops(flat)
    middle_u = layout.angles((box.p0 + box.p1) / 2, 0)[0]
    lower, upper = (_Cap(layout, middle_u, up, loops) for up in (low, high))
    uprights: dict[TopoDS_Vertex, TopoDS_Edge] = {}

    def upright(flat_vertex: TopoDS_Vertex) -> TopoDS_Edge:
        key = topods.Vertex(flat_vertex.Oriented(TopAbs_FORWARD))
        if key not in uprights:
            uprights[key] = BRepBuilderAPI_MakeEdge(lower.vertex(key), upper.vertex(key)).Edge()
        return uprights[key]

    sewing = BRepBuilderAPI_Sewing(1e-5)
    sewing.Add(lower.face())
    sewing.Add(upper.face())
    for loop, low_edges, high_edges in zip(loops, lower.edges, upper.edges, strict=True):
        for run, low_edge, high_edge in zip(loop, low_edges, high_edges, strict=True):
            normal = None
            if run.goes_along:
                around = layout.direction(layout.angles(run.start.X(), 0)[0])
                normal = gp_Vec(*layout.axis).Crossed(gp_Vec(*around))
            elif run.goes_round and layout.kind == RoundKind.CYLINDER:
                normal = gp_Vec(*layout.axis)
            if normal is None:
                sewing.Add(brepfill.Face(low_edge, high_edge))
                continue
            wire = BRepBuilderAPI_MakeWire(low_edge, upright(run.end_vertex), high_edge, upright(run.start_vertex)).Wire()
            sewing.Add(BRepBuilderAPI_MakeFace(gp_Pln(BRep_Tool.Pnt(lower.vertex(run.start_vertex)), gp_Dir(normal)), wire, True).Face())
    sewing.Perform()
    shells = _explore(sewing.SewedShape(), TopAbs_SHELL, topods.Shell)
    if len(shells) != 1:
        raise wrap_error("wrap_failed")
    solid = ShapeFix_Solid().SolidFromShell(shells[0])
    breplib.OrientClosedSolid(solid)
    breplib.SameParameter(solid, 1e-6, True)
    expected = _over(flat, lambda q: layout.thickness_weight(q, low, high))
    if not BRepCheck_Analyzer(solid).IsValid() or abs(_volume(solid) - expected) > 1e-4 * expected + 1e-6:
        raise wrap_error("wrap_failed")
    return solid


# --- the feature ------------------------------------------------------------------------------------------------------------------------


def _flat_sketch(feature: WrapFeature, sketch_feature: SketchFeature) -> list[TopoDS_Face] | None:
    """The sketch's shapes in its own x and y, joined where they touch; None when it has no closed shape."""
    sketch = get_sketch_or_404(sketch_feature.sketch_id)
    found = detect_profile(sketch)
    sketch = sketch.expand_pattern_and_mirror_instances()
    if found.status not in EXTRUDABLE_STATUSES:
        logger.warning("Skipping WrapFeature %s: sketch %s has no closed profile (status=%s)", feature.id, sketch.id, found.status.value)
        return None
    candidates = [found.profile] if found.status == ProfileStatus.CLOSED_LOOP else found.loops
    return [topods.Face(face_for_profile(sketch, piece, _FLAT_BASIS)) for piece in with_islands(select_profiles(candidates, feature.profile_refs))]


class _Wrap:
    """A wrap worked out flat: `pieces` are plane faces in flat mm, each at most half a turn wide."""

    def __init__(self, feature: WrapFeature, shapes: list[TopoDS_Face], basis: ResolvedPlane, bodies: dict[str, TopoDS_Shape]) -> None:
        self.feature = feature
        self.body, face = _wrapped_face(bodies, feature.face_ref)
        self.on_body = feature.output in (WrapOutput.RAISE, WrapOutput.ENGRAVE)
        if self.on_body and not _explode_solids(self.body):
            raise wrap_error("wrap_face_not_supported", "This face belongs to a surface. Raise and Engrave need a solid body.")
        self.unrolled = _Unrolled(face, basis, other_side=feature.other_side, turn_degrees=feature.turn_degrees, mirrored=feature.mirrored)
        self.layout = self.unrolled.layout
        self.out = self.unrolled.kernel_out * (-1.0 if face.Orientation() == TopAbs_REVERSED else 1.0)
        faces = self._trimmed(_joined([self._laid_flat(shape) for shape in shapes]))
        if not faces:
            raise wrap_error("wrap_misses_face")
        self.box = _box(faces)
        self._refuse_past_the_end(self.box)
        self._refuse_overlaps(faces)
        self._refuse_too_deep()
        self.pieces = self._half_turns(faces)
        self.is_near_edge = self.on_body and self.unrolled.is_near_edge(faces)

    def _laid_flat(self, shape: TopoDS_Face) -> TopoDS_Face:
        a, b, c, d, e, f = self.layout.matrix
        move = gp_Trsf()
        move.SetValues(a, b, 0, e, c, d, 0, f, 0, 0, a * d - b * c, 0)  # a mirror in the plane is half a turn about a line in it
        return topods.Face(BRepBuilderAPI_Transform(shape, move, True).Shape())

    def _trimmed(self, faces: list[TopoDS_Face]) -> list[TopoDS_Face]:
        """Everything but an engraving ends at the edge of the face. An engraving runs on, so that a letter across the edge of a hole leaves
        no slivers, except where there is material above: it does not cut into a shoulder."""
        kept = []
        for whole, on, off in self.unrolled.split(faces):
            if self.feature.output != WrapOutput.ENGRAVE or not on or not off:
                kept.extend(on)
                continue
            for offcut in off:
                self._refuse_past_the_end(_box(offcut))
            blocked = [offcut for offcut in off if self._is_under_material(offcut)]
            kept.extend(_faces(_boolean(BRepAlgoAPI_Cut(), [whole], blocked).Shape()) if blocked else [whole])
        return kept

    def _is_under_material(self, offcut: TopoDS_Face) -> bool:
        layers = [self._between(piece, 0.0, _OVERLAP) for piece in self._half_turns([offcut])]
        return self._in_body(layers) > 1e-5

    def _half_turns(self, faces: list[TopoDS_Face]) -> list[TopoDS_Face]:
        """`faces` cut so that none goes more than half way round (or, on a ring, half way round the tube)."""
        wide, tall = self.layout.period / 2, (self.layout.tube_period or math.inf) / 2
        pieces = []
        for face in faces:
            box = _box(face)
            across, along = (max(1, math.ceil(size / limit - 1e-6)) for size, limit in ((box.p1 - box.p0, wide), (box.q1 - box.q0, tall)))
            if across == along == 1:
                pieces.append(face)
                continue
            dp, dq = (box.p1 - box.p0) / across, (box.q1 - box.q0) / along
            for i, j in itertools.product(range(across), range(along)):
                cell = _Box(
                    box.p0 + i * dp if i else box.p0 - 1,
                    box.p0 + (i + 1) * dp if i < across - 1 else box.p1 + 1,
                    box.q0 + j * dq if j else box.q0 - 1,
                    box.q0 + (j + 1) * dq if j < along - 1 else box.q1 + 1,
                )
                pieces.extend(_faces(_boolean(BRepAlgoAPI_Common(), [face], [_rectangle(cell)]).Shape()))
        return pieces

    def _whole_turns(self, box: _Box) -> list[tuple[float, float]]:
        """The moves by whole turns that could bring something as large as `box` onto itself; of two opposite ones only one."""
        period, tube = self.layout.period, self.layout.tube_period
        rounds = math.floor((box.p1 - box.p0) / period + 1e-6)
        tubes = math.floor((box.q1 - box.q0) / tube + 1e-6) if tube else 0
        return [(k * period, m * (tube or 0.0)) for k in range(rounds + 1) for m in range(-tubes, tubes + 1) if k > 0 or m > 0]

    def _refuse_overlaps(self, faces: list[TopoDS_Face]) -> None:
        boxes = [_box(face) for face in faces]
        for (dp, dq), i, j in itertools.product(self._whole_turns(self.box), range(len(faces)), range(len(faces))):
            if boxes[j].moved(dp, dq).meets(boxes[i]):
                common = _boolean(BRepAlgoAPI_Common(), [faces[i]], [_slid(faces[j], dp, dq)]).Shape()
                if sum(map(_area, _faces(common))) > 1e-4:
                    raise wrap_error("wrap_overlaps_itself")

    def _refuse_past_the_end(self, box: _Box) -> None:
        if self.layout.is_past_the_end(box.q0, box.q1):
            raise wrap_error("wrap_past_the_end")

    def _refuse_too_deep(self) -> None:
        """`raise` and `body` go up, `engrave` down; in a hole up is towards the axis."""
        if self.feature.output == WrapOutput.SURFACE:
            return
        inwards = (self.feature.output == WrapOutput.ENGRAVE) == (self.out > 0)
        room = (self.layout.room_inwards if inwards else self.layout.room_outwards)(self.box.q0, self.box.q1)
        if self.feature.height >= room - 1e-6:
            raise wrap_error("wrap_too_deep")

    def _between(self, piece: TopoDS_Face, low: float, high: float) -> TopoDS_Shape:
        """A piece as a solid from `low` to `high` mm up, up being away from the material."""
        return _solid(self.layout, piece, *sorted((self.out * low, self.out * high)))

    def volume(self, low: float, high: float) -> float:
        """What `solids(low, high)` must hold, worked out from the flat pieces."""
        low, high = sorted((self.out * low, self.out * high))
        return sum(_over(piece, lambda q: self.layout.thickness_weight(q, low, high)) for piece in self.pieces)

    def _touching(self) -> list[list[int]]:
        boxes = [_box(piece) for piece in self.pieces]
        moves = [(0.0, 0.0), *self._whole_turns(self.box)]

        def touch(i: int, j: int) -> bool:
            for a, b in ((i, j), (j, i)):
                for dp, dq in moves:
                    if boxes[b].moved(dp, dq).meets(boxes[a]):
                        if BRepExtrema_DistShapeShape(self.pieces[a], _slid(self.pieces[b], dp, dq)).Value() < _TOUCH:
                            return True
            return False

        return _groups(len(self.pieces), touch)

    def solids(self, low: float, high: float) -> list[TopoDS_Shape]:
        """The pieces between two heights, those that touch made one."""
        made = [self._between(piece, low, high) for piece in self.pieces]
        result = []
        for group in self._touching():
            result.extend(_explode_solids(_fused([made[i] for i in group])))
        if abs(sum(map(_volume, result)) - self.volume(low, high)) > 1e-4 * self.volume(low, high) + 1e-6:
            raise wrap_error("wrap_failed")
        return result

    def overlap(self, upwards: bool) -> float:
        """How far a tool may go past the face it starts at: `_OVERLAP`, at most a quarter of what is there (a thin wall; the other side of
        a narrow hole) and of the way to the axis."""
        inwards = upwards == (self.out < 0)
        limit = (self.layout.room_inwards if inwards else self.layout.room_outwards)(self.box.q0, self.box.q1)
        rays = IntCurvesFace_ShapeIntersector()
        rays.Load(self.body, 1e-7)
        starts = []
        for piece in self.pieces:
            box = _box(piece)
            for run in _loops(piece)[0]:  # just inside the edge
                starts.append((run.start.X() + 0.01 * ((box.p0 + box.p1) / 2 - run.start.X()), run.start.Y() + 0.01 * ((box.q0 + box.q1) / 2 - run.start.Y())))
        for p, q in starts[:: max(1, len(starts) // 60)]:
            at, away = self.layout.point(p, q)
            away = gp_Dir(*away)
            if inwards:
                away.Reverse()
            rays.Perform(gp_Lin(gp_Pnt(*at), away), 0.05, 1e6)  # from 0.05: at a slanted edge of the face the wall runs out to nothing
            limit = min([limit, *(rays.WParameter(i) for i in range(1, rays.NbPnt() + 1))])
        return min(_OVERLAP, limit / 4)

    def surface(self) -> TopoDS_Shape:
        """The shape on the face itself, facing away from the material: one face, a shell where pieces touch, or a compound."""
        faces = []
        for piece in self.pieces:
            box = _box(piece)
            face = _Cap(self.layout, self.layout.angles((box.p0 + box.p1) / 2, 0)[0], 0.0, _loops(piece)).face()
            if (self.out < 0) != (self.layout.kv < 0):
                face = topods.Face(face.Reversed())
            faces.append(face)
        result = []
        for group in self._touching():
            if len(group) == 1:
                result.append(faces[group[0]])
                continue
            sewing = BRepBuilderAPI_Sewing(1e-5)
            for i in group:
                sewing.Add(faces[i])
            sewing.Perform()
            unify = ShapeUpgrade_UnifySameDomain(sewing.SewedShape(), True, True, False)
            unify.Build()
            result.append(unify.Shape())
        shape = _compound(result)
        breplib.SameParameter(shape, 1e-6, True)
        if not BRepCheck_Analyzer(shape).IsValid():
            raise wrap_error("wrap_failed")
        return shape

    def tool(self) -> list[TopoDS_Shape]:
        """The solids that are fused onto the body, cut from it, or are the new body."""
        return self._made()[1] if self.on_body else self.solids(0.0, self.feature.height)

    def _made(self) -> tuple[BRepAlgoAPI_Fuse | BRepAlgoAPI_Cut, list[TopoDS_Shape]]:
        """The boolean that makes the result, and the tool it was made with."""
        return self._raised() if self.feature.output == WrapOutput.RAISE else self._engraved()

    def _overlaps(self) -> tuple[float, float]:
        """How far the tool goes past the face, the one to try first and the other. Near the edge of the face that does harm: below a
        slanted end or beside a cross hole a raised shape would come out of the material (a burr), and an engraving would cut a nick in a
        shoulder that leans over. There the tool starts at the face itself."""
        usual = self.overlap(upwards=self.feature.output == WrapOutput.ENGRAVE)
        return (0.0, usual) if self.is_near_edge else (usual, 0.0)

    def _raised(self) -> tuple[BRepAlgoAPI_Fuse, list[TopoDS_Shape]]:
        before, added = _volume(self.body), self.volume(0.0, self.feature.height)

        def is_right(fuse: BRepAlgoAPI_Fuse) -> bool:
            return abs(_volume(fuse.Shape()) - before - added) <= 1e-3 * added + 1e-7 * before and self._is_sound(fuse.Shape())

        made = []
        for overlap in self._overlaps():
            tool = self.solids(-overlap, self.feature.height)
            fuse = _run_fuse(self.body, _compound(tool))
            if fuse.IsDone():
                if is_right(fuse):
                    return fuse, tool
                made.append((fuse, tool))
        # Something may lean over the face (a boss, an undercut shoulder). Then less is added: what of the shape is not in the body yet.
        added -= self._in_body(self.solids(0.0, self.feature.height))
        for fuse, tool in made:
            if is_right(fuse):
                return fuse, tool
        raise wrap_error("wrap_failed")

    def _engraved(self) -> tuple[BRepAlgoAPI_Cut, list[TopoDS_Shape]]:
        height = self.feature.height
        before, whole = _volume(self.body), self.volume(-height, 0.0)
        shared = None
        for overlap in self._overlaps():
            tool = self.solids(-height, overlap)
            cut = BRepAlgoAPI_Cut()
            cut.SetNonDestructive(True)
            cut.SetArguments(_shape_list([self.body]))
            cut.SetTools(_shape_list(tool))
            cut.Build()
            if not cut.IsDone():
                continue
            taken = before - _volume(cut.Shape())
            allowed = 1e-3 * whole + 1e-7 * before
            if abs(taken - whole) > allowed:
                # It ran off the face or came out of the other side of a wall, so less is taken: as much as the two have in common.
                shared = self._in_body(self.solids(-height, 0.0)) if shared is None else shared
                if abs(taken - shared) > 1e-3 * shared + 1e-7 * before:
                    continue
            if self._is_sound(cut.Shape()):
                return cut, tool
        raise wrap_error("wrap_failed")

    def _in_body(self, solids: list[TopoDS_Shape]) -> float:
        return _volume(_boolean(BRepAlgoAPI_Common(), [self.body], solids).Shape())

    def _is_sound(self, result: TopoDS_Shape) -> bool:
        return BRepCheck_Analyzer(result).IsValid() or not BRepCheck_Analyzer(self.body).IsValid()

    def result(self) -> TopoDS_Shape:
        if not self.on_body:
            return self.surface() if self.feature.output == WrapOutput.SURFACE else _compound(self.tool())
        operation, _ = self._made()
        reference_history.note_operation(operation)
        return operation.Shape()


def _fused(solids: list[TopoDS_Shape]) -> TopoDS_Shape:
    return solids[0] if len(solids) == 1 else _boolean(BRepAlgoAPI_Fuse(), solids[:1], solids[1:]).Shape()


def _wrapped_face(bodies: dict[str, TopoDS_Shape], face_ref: SubShapeRef) -> tuple[TopoDS_Shape, TopoDS_Face]:
    if face_ref.shape_type != SubShapeType.FACE:
        raise wrap_error("wrap_face_not_supported")
    try:
        face = resolve_subshape_from_bodies(bodies, face_ref)
    except OwnReferenceUnresolved:
        raise
    except HTTPException as exc:
        raise OwnReferenceUnresolved(status_code=exc.status_code, detail=exc.detail) from None
    return bodies[face_ref.body_id], topods.Face(face)


def _wrap(
    feature: WrapFeature, sketch_feature: SketchFeature, part: Part, bodies: dict[str, TopoDS_Shape], excluded_feature_ids: frozenset[str]
) -> _Wrap | None:
    shapes = _flat_sketch(feature, sketch_feature)
    if shapes is None:
        return None
    return _Wrap(feature, shapes, resolve_sketch_basis(part, sketch_feature, bodies, excluded_feature_ids), bodies)


def resolve_wrap_from_bodies(
    feature: WrapFeature, sketch_feature: SketchFeature, part: Part, bodies: dict[str, TopoDS_Shape], excluded_feature_ids: frozenset[str]
) -> TopoDS_Shape | None:
    """What the wrap makes: the face's body as it is afterwards (`raise`, `engrave`), the new solids, or the surface. None when the sketch
    has no closed shape."""
    try:
        wrap = _wrap(feature, sketch_feature, part, bodies, excluded_feature_ids)
        return None if wrap is None else wrap.result()
    except RuntimeError:  # the kernel's own
        logger.exception("WrapFeature %s failed in the kernel", feature.id)
        raise wrap_error("wrap_failed") from None


def resolve_wrap_tool_from_bodies(
    feature: WrapFeature, sketch_feature: SketchFeature, part: Part, bodies: dict[str, TopoDS_Shape], excluded_feature_ids: frozenset[str]
) -> TopoDS_Shape | None:
    """The solid alone, before it meets the body, for a Pattern or Mirror of the feature."""
    try:
        wrap = _wrap(feature, sketch_feature, part, bodies, excluded_feature_ids)
        return None if wrap is None or feature.output == WrapOutput.SURFACE else _compound(wrap.tool())
    except RuntimeError:
        logger.exception("WrapFeature %s failed in the kernel", feature.id)
        raise wrap_error("wrap_failed") from None


def _sketch_feature_or_400(part: Part, sketch_feature_id: str) -> SketchFeature:
    sketch_feature = part.get_feature(sketch_feature_id)
    if not isinstance(sketch_feature, SketchFeature):
        raise HTTPException(status_code=400, detail="sketch_feature_id does not refer to a SketchFeature in this Part")
    return sketch_feature


def resolve_wrap(part: Part, feature: WrapFeature) -> TopoDS_Shape | None:
    """For the routes' check before a wrap is kept. An update is built on the bodies a rebuild would have at its turn, without itself and
    what comes after it, as an Extrude is (see `app.document.extrude.resolve_extrude`)."""
    sketch_feature = _sketch_feature_or_400(part, feature.sketch_feature_id)
    if part.get_feature(feature.id) is None:
        return resolve_wrap_from_bodies(feature, sketch_feature, part, compute_part_bodies(part), frozenset({feature.id}))
    edited = dataclasses.replace(part, features=[feature if f.id == feature.id else f for f in part.features])
    order = topological_order(build_feature_graph(edited))
    not_yet_run = frozenset(order[order.index(feature.id) :])
    return resolve_wrap_from_bodies(feature, sketch_feature, part, compute_part_bodies(part, not_yet_run), not_yet_run)


def unrolled_face(
    part: Part, face_ref: SubShapeRef, sketch_feature_id: str, excluded_feature_ids: frozenset[str] = frozenset()
) -> tuple[list[list[tuple[float, float]]], float | None]:
    """The face's edges in a sketch's coordinates, and once round (None for a face that does not go all the way)."""
    sketch_feature = _sketch_feature_or_400(part, sketch_feature_id)
    bodies = compute_part_bodies(part, excluded_feature_ids)
    try:
        _, face = _wrapped_face(bodies, face_ref)
        unrolled = _Unrolled(face, resolve_sketch_basis(part, sketch_feature, bodies, excluded_feature_ids))
        return unrolled.outline_in_sketch(), unrolled.layout.period if unrolled.closed else None
    except RuntimeError:
        logger.exception("Unrolling a face of Part %s failed in the kernel", part.id)
        raise wrap_error("wrap_failed") from None
