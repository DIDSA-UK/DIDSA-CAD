"""Thin walls built in 2D: the profile's wire is offset in its own plane and the region between the offsets is the wall's
cross-section. Used by a thin Revolve (Flutter-testing feedback 2026-11-11, item 5), and by a thin Sweep and the thin Extrudes that
have an open line or a direction (docs/extrude-scope.md): `wall_section_open` and `wall_section_closed` at the end of this module. A
closed thin Extrude with no direction still thickens a prism (`extrude._prism_for_profile`).

Why not Extrude's cap-removal approach: a 360 degree revolve has no caps to remove, and thickening a closed solid that has no
closing faces makes a hidden inner void, not a wall. Offsetting the wire first and revolving the ring has no such problem, and for
an angle below 360 gives the same solid (the revolved side faces' normals lie in the profile plane).

`ThicknessDirection`, closed profile (read against the sketched wire's material): `OUTWARD` grows the wall away from the
material (between the wire and its +t offset), `INWARD` into it (between the -t offset and the wire), `SYMMETRIC` by t/2 on both
sides. Open chain (no inside or outside): for a Revolve the enum is read against the **axis**, `OUTWARD` = the wall grows on the side
away from the axis, `INWARD` = toward the axis, `SYMMETRIC` = both sides by t/2; for Extrude and Sweep `OUTWARD` = Side 1, the left of
the line as drawn, and `INWARD` = Side 2 (`WallSide`).

Everything fails with `ThinProfileError(reason)`; the router turns that into the 422 `thin_revolve_failed` with the reason.
Holes (the profile's inner loops) are not thinned in v1: only the outer wire is.
"""

from typing import NamedTuple

import numpy as np
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Check, BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import (
    BRepBuilderAPI_MakeEdge,
    BRepBuilderAPI_MakeFace,
    BRepBuilderAPI_MakePolygon,
    BRepBuilderAPI_MakeWire,
)
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepClass import BRepClass_FaceClassifier
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCC.Core.BRepTools import BRepTools_WireExplorer, breptools
from OCC.Core.BOPAlgo import BOPAlgo_SelfIntersect
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Line, GeomAbs_Plane
from OCC.Core.GProp import GProp_GProps
from OCC.Core.gp import gp_Ax1, gp_Pln, gp_Pnt, gp_Vec
from OCC.Core.ShapeUpgrade import ShapeUpgrade_UnifySameDomain
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_IN, TopAbs_ON, TopAbs_REVERSED, TopAbs_WIRE
from OCC.Core.TopExp import TopExp_Explorer, topexp
from OCC.Core.TopoDS import TopoDS_Edge, TopoDS_Face, TopoDS_Shape, TopoDS_Vertex, TopoDS_Wire, topods
from OCC.Core.TopTools import TopTools_ListOfShape

from app.document.models import ThicknessDirection
from app.document.offset_process import OffsetCrashed, offset_wires
from app.document.shell_ops import thicken_shell_to_solid

# A chain end this close to the axis is "on" it (the end cap then lies along the axis and the revolve closes it); one that is
# farther than this but closer than NEAR_AXIS_BAND is refused as `near_axis` (almost, but not quite, on the axis).
ON_AXIS_TOLERANCE = 1e-6
NEAR_AXIS_BAND = 1e-2
CROSS_TOLERANCE = 1e-6
_MIN_AREA = 1e-9


class ThinProfileError(Exception):
    """A thin profile could not be built. `reason` is one of `inward_collapsed`, `offset_failed`, `crosses_axis`,
    `near_axis`, `invalid_ring`, `revolve_failed` (Revolve), or `too_thick`, `overlaps`, `offset_failed` (the wall sections)."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


def _area(face: TopoDS_Face) -> float:
    props = GProp_GProps()
    brepgprop.SurfaceProperties(face, props)
    return props.Mass()


def _face_of_wire(wire: TopoDS_Wire) -> TopoDS_Face:
    maker = BRepBuilderAPI_MakeFace(wire, True)
    if not maker.IsDone():
        raise ThinProfileError("offset_failed")
    return maker.Face()


def _straight_offset(wire: TopoDS_Wire, distance: float, plane: gp_Pln) -> list[TopoDS_Wire]:
    """`BRepOffsetAPI_MakeOffset` cannot give a straight (single-direction) chain a plane of its own, so it refuses it: offset it
    directly instead, along the in-plane normal (positive = to the left of the chain's own direction in `plane`). Empty when the
    chain is not straight."""
    first, last = _end_vertices(wire)
    p0, p1 = _point(first), _point(last)
    direction = gp_Vec(p0, p1)
    length = direction.Magnitude()
    if length < 1e-12:
        return []
    direction.Normalize()
    for point in _wire_points(wire, samples_per_edge=4):
        if gp_Vec(p0, point).Crossed(direction).Magnitude() > 1e-9:
            return []  # bends: not a straight chain
    side = gp_Vec(plane.Axis().Direction()).Crossed(direction)
    side.Normalize()
    shift = side.Multiplied(distance)
    polygon = BRepBuilderAPI_MakePolygon()
    polygon.Add(p0.Translated(shift))
    polygon.Add(p1.Translated(shift))
    return [polygon.Wire()]


def _offset_wires(
    wire: TopoDS_Wire, distance: float, open_result: bool, plane: gp_Pln | None = None
) -> list[TopoDS_Wire]:
    """The wire(s) `BRepOffsetAPI_MakeOffset` gives for `distance` (sharp `GeomAbs_Intersection` corners, as Extrude's thin walls
    have). Empty when the offset collapsed away (an inward offset past the profile's half width). A straight open chain (which
    the kernel refuses) is offset directly when `plane` is given. The kernel runs in a helper process: see `offset_process`."""
    try:
        wires = offset_wires(wire, distance, open_result)
    except OffsetCrashed:
        raise ThinProfileError("offset_failed") from None
    if not wires and open_result and plane is not None:
        return _straight_offset(wire, distance, plane)
    return wires


def _ring(big: TopoDS_Face, small: TopoDS_Face) -> TopoDS_Face:
    """The region of `big` that is not in `small` (both planar, in one plane): one face with one hole."""
    cut = BRepAlgoAPI_Cut(big, small)
    if not cut.IsDone():
        raise ThinProfileError("offset_failed")
    explorer = TopExp_Explorer(cut.Shape(), TopAbs_FACE)
    faces = []
    while explorer.More():
        faces.append(topods.Face(explorer.Current()))
        explorer.Next()
    if len(faces) != 1:
        raise ThinProfileError("offset_failed")
    expected = _area(big) - _area(small)
    if abs(_area(faces[0]) - expected) > 1e-6 * max(1.0, abs(expected)):
        raise ThinProfileError("invalid_ring")
    return faces[0]


def ring_for_closed_wire(outer_wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection) -> TopoDS_Face:
    """The wall's cross-section for a closed profile's outer wire: see the module docstring for which side each direction is."""
    base = _face_of_wire(outer_wire)
    base_area = _area(base)

    # Which sign of offset grows the profile depends on the wire's winding: find it by area, never by assumption.
    probe = _offset_wires(outer_wire, thickness, open_result=False)
    if len(probe) != 1:
        raise ThinProfileError("offset_failed")
    grow = 1.0 if _area(_face_of_wire(probe[0])) > base_area else -1.0

    def offset_face(amount: float, *, inward: bool) -> TopoDS_Face:
        wires = _offset_wires(outer_wire, grow * amount, open_result=False)
        if len(wires) != 1:
            raise ThinProfileError("inward_collapsed" if inward else "offset_failed")
        face = _face_of_wire(wires[0])
        area = _area(face)
        if inward and not _MIN_AREA < area < base_area:
            raise ThinProfileError("inward_collapsed")
        return face

    if direction == ThicknessDirection.OUTWARD:
        return _ring(offset_face(thickness, inward=False), base)
    if direction == ThicknessDirection.INWARD:
        return _ring(base, offset_face(-thickness, inward=True))
    return _ring(offset_face(thickness / 2.0, inward=False), offset_face(-thickness / 2.0, inward=True))


def _end_vertices(wire: TopoDS_Wire) -> tuple[TopoDS_Vertex, TopoDS_Vertex]:
    first, last = TopoDS_Vertex(), TopoDS_Vertex()
    topexp.Vertices(wire, first, last)
    if first.IsNull() or last.IsNull():  # an offset in pieces that do not join up
        raise ThinProfileError("offset_failed")
    return first, last


def _point(vertex: TopoDS_Vertex) -> gp_Pnt:
    return BRep_Tool.Pnt(vertex)


def distance_to_axis(point: gp_Pnt, axis: gp_Ax1) -> float:
    """Distance from `point` to the (infinite) axis line."""
    direction = gp_Vec(axis.Direction())
    offset = gp_Vec(axis.Location(), point)
    return offset.Crossed(direction).Magnitude()


def _wire_points(wire: TopoDS_Wire, samples_per_edge: int = 12) -> list[gp_Pnt]:
    points: list[gp_Pnt] = []
    explorer = TopExp_Explorer(wire, TopAbs_EDGE)
    while explorer.More():
        curve = BRepAdaptor_Curve(topods.Edge(explorer.Current()))
        first, last = curve.FirstParameter(), curve.LastParameter()
        for i in range(samples_per_edge + 1):
            points.append(curve.Value(first + (last - first) * i / samples_per_edge))
        explorer.Next()
    return points


def _mean_axis_distance(wire: TopoDS_Wire, axis: gp_Ax1) -> float:
    points = _wire_points(wire)
    return sum(distance_to_axis(p, axis) for p in points) / len(points)


def _check_axis_ends(open_wire: TopoDS_Wire, axis: gp_Ax1) -> None:
    for vertex in _end_vertices(open_wire):
        distance = distance_to_axis(_point(vertex), axis)
        if ON_AXIS_TOLERANCE < distance < NEAR_AXIS_BAND:
            raise ThinProfileError("near_axis")


def _closing_wire(a: TopoDS_Wire, b: TopoDS_Wire) -> TopoDS_Wire:
    """One closed wire out of two open wires with the same kind of ends: `a`, a straight end cap, `b` the other way, a cap.
    The end of `a` is joined to the nearer end of `b`."""
    a0, a1 = (_point(v) for v in _end_vertices(a))
    b0, b1 = (_point(v) for v in _end_vertices(b))
    straight = a0.Distance(b0) + a1.Distance(b1)
    crossed = a0.Distance(b1) + a1.Distance(b0)
    (c0, c1) = ((b0, b1) if straight <= crossed else (b1, b0))
    # One list of all the edges (the offsets' edges come in no particular order); the wire maker connects them by their ends.
    edges = TopTools_ListOfShape()
    for source in (a, b):
        explorer = TopExp_Explorer(source, TopAbs_EDGE)
        while explorer.More():
            edges.Append(explorer.Current())
            explorer.Next()
    for p, q in ((a0, c0), (a1, c1)):
        if p.Distance(q) > 1e-9:
            edges.Append(BRepBuilderAPI_MakeEdge(p, q).Edge())
    maker = BRepBuilderAPI_MakeWire()
    maker.Add(edges)
    if not maker.IsDone():
        raise ThinProfileError("offset_failed")
    return maker.Wire()


def ring_for_open_wire(
    open_wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection, axis: gp_Ax1, plane: gp_Pln
) -> TopoDS_Face:
    """The wall's cross-section for one open chain: the chain and an offset of it (or two offsets) joined by straight end caps into one
    face. The side is chosen against `axis` (module docstring). A chain end on the axis is allowed (the end cap lies along the axis
    and the revolve closes it); one almost on it is `near_axis`."""
    _check_axis_ends(open_wire, axis)
    plus = _offset_wires(open_wire, thickness, open_result=True, plane=plane)
    minus = _offset_wires(open_wire, -thickness, open_result=True, plane=plane)
    if len(plus) != 1 or len(minus) != 1:
        raise ThinProfileError("offset_failed")
    # "Away from the axis" is the side whose offset sits farther from it on average.
    if _mean_axis_distance(plus[0], axis) >= _mean_axis_distance(minus[0], axis):
        sign_away = 1.0
    else:
        sign_away = -1.0

    def offset(amount: float) -> TopoDS_Wire:
        wires = _offset_wires(open_wire, amount, open_result=True, plane=plane)
        if len(wires) != 1:
            raise ThinProfileError("offset_failed")
        return wires[0]

    if direction == ThicknessDirection.OUTWARD:
        closed = _closing_wire(open_wire, offset(sign_away * thickness))
    elif direction == ThicknessDirection.INWARD:
        closed = _closing_wire(open_wire, offset(-sign_away * thickness))
    else:
        closed = _closing_wire(offset(sign_away * thickness / 2.0), offset(-sign_away * thickness / 2.0))
    face = _face_of_wire(closed)
    if not BRepCheck_Analyzer(face).IsValid() or _area(face) < _MIN_AREA:
        raise ThinProfileError("invalid_ring")
    return face


def ring_crosses_axis(face: TopoDS_Face, axis: gp_Ax1) -> bool:
    """True when the ring has material on both sides of `axis` (a revolve of it would intersect itself). Touching the axis from one
    side is fine. Only judged when the axis lies in the ring's plane (the normal case: a Sketch Line in the same Sketch); an axis out
    of the plane is left to `BRepPrimAPI_MakeRevol`'s own failure."""
    surface = BRepAdaptor_Surface(face)
    if surface.GetType() != GeomAbs_Plane:
        return False
    plane = surface.Plane()
    normal = gp_Vec(plane.Axis().Direction())
    direction = gp_Vec(axis.Direction())
    if abs(normal.Dot(direction)) > 1e-6:
        return False
    if abs(gp_Vec(plane.Location(), axis.Location()).Dot(normal)) > 1e-6:
        return False
    side = normal.Crossed(direction)
    low = high = 0.0
    explorer = TopExp_Explorer(face, TopAbs_WIRE)
    while explorer.More():
        for point in _wire_points(topods.Wire(explorer.Current())):
            s = gp_Vec(axis.Location(), point).Dot(side)
            low, high = min(low, s), max(high, s)
        explorer.Next()
    return high > CROSS_TOLERANCE and low < -CROSS_TOLERANCE


def checked_ring(ring: TopoDS_Face, axis: gp_Ax1) -> TopoDS_Face:
    if ring_crosses_axis(ring, axis):
        raise ThinProfileError("crosses_axis")
    return ring


# --- Wall sections: one rule for Extrude, Sweep, and the Revolves the rings above refuse (docs/extrude-scope.md 3.1) ----------------


class WallSide(NamedTuple):
    """Which side of an open chain is Side 1: a `point` on the chain (not at a corner) and the unit vector from it to that side."""

    point: gp_Pnt
    toward: gp_Vec


class _EdgeSamples(NamedTuple):
    points: np.ndarray  # (n, 2), in the plane's own x and y, along the wire
    tangents: np.ndarray  # (n, 2), unit
    max_left_bend: float  # the largest curvature toward the left / right of travel, in 1/mm; 0 for a straight edge
    max_right_bend: float
    free_curve: bool  # neither a line nor a circle


# What pythonocc raises when the kernel cannot: an OCCT exception, or a null shape passed on.
_KERNEL_ERRORS = (RuntimeError, ValueError)
_MAX_SAMPLES_PER_CURVE = 200
_MAX_SAMPLES = 3000
_MIN_AREA_SHARE = 0.5  # of length x thickness: `_area_limits`


def _wire_samples(wire: TopoDS_Wire, plane: gp_Pln, face: TopoDS_Face | None = None) -> list[_EdgeSamples]:
    """`wire`, edge by edge in walking order, sampled in `plane`'s own coordinates."""
    edges = []
    explorer = BRepTools_WireExplorer(wire) if face is None else BRepTools_WireExplorer(wire, face)
    while explorer.More():
        edge = explorer.Current()
        edges.append((BRepAdaptor_Curve(edge), edge.Orientation() == TopAbs_REVERSED))
        explorer.Next()
    curved = sum(curve.GetType() != GeomAbs_Line for curve, _ in edges)
    count = max(24, min(_MAX_SAMPLES_PER_CURVE, _MAX_SAMPLES // max(curved, 1)))
    origin, x_dir, y_dir = plane.Location(), gp_Vec(plane.XAxis().Direction()), gp_Vec(plane.YAxis().Direction())
    out = []
    for curve, is_reversed in edges:
        kind = curve.GetType()
        first, last = curve.FirstParameter(), curve.LastParameter()
        rows = []
        for u in np.linspace(first, last, 2 if kind == GeomAbs_Line else count + 1):
            point, d1, d2 = gp_Pnt(), gp_Vec(), gp_Vec()
            curve.D2(float(u), point, d1, d2)
            from_origin = gp_Vec(origin, point)
            rows.append([v.Dot(axis) for v in (from_origin, d1, d2) for axis in (x_dir, y_dir)])
        data = np.array(rows)
        points, d1, d2 = data[:, 0:2], data[:, 2:4], data[:, 4:6]
        if is_reversed:
            points, d1, d2 = points[::-1], -d1[::-1], d2[::-1]
        speed = np.hypot(d1[:, 0], d1[:, 1])
        moving = speed > 1e-9 * max(1.0, float(speed.max()))  # a spline whose control point sits on its end stops there
        if not moving.any():
            continue
        bend = (d1[:, 0] * d2[:, 1] - d1[:, 1] * d2[:, 0])[moving] / speed[moving] ** 3
        out.append(
            _EdgeSamples(
                points=points,
                tangents=d1[moving] / speed[moving, None],
                max_left_bend=max(0.0, float(bend.max())),
                max_right_bend=max(0.0, float(-bend.min())),
                free_curve=kind not in (GeomAbs_Line, GeomAbs_Circle),
            )
        )
    return out


def _straight_curves_as_lines(wire: TopoDS_Wire) -> TopoDS_Wire:
    """`wire` with every curve that is really a straight line drawn as one (a sketch spline is that until it is first solved): the kernel
    offsets lines well and such curves badly."""
    edges, changed = [], False
    explorer = BRepTools_WireExplorer(wire)
    while explorer.More():
        edge = explorer.Current()
        curve = BRepAdaptor_Curve(edge)
        if curve.GetType() not in (GeomAbs_Line, GeomAbs_Circle):
            first, last = curve.FirstParameter(), curve.LastParameter()
            points = [curve.Value(first + (last - first) * i / 24) for i in range(25)]
            chord = gp_Vec(points[0], points[-1])
            along = [gp_Vec(points[0], p).Dot(chord) for p in points]
            if (
                chord.Magnitude() > 1e-7
                and all(gp_Vec(points[0], p).Crossed(chord).Magnitude() <= 1e-9 * chord.Magnitude() for p in points)
                and all(a <= b for a, b in zip(along, along[1:]))
            ):
                edge, changed = BRepBuilderAPI_MakeEdge(points[0], points[-1]).Edge(), True
        edges.append(edge)
        explorer.Next()
    if not changed:
        return wire
    maker = BRepBuilderAPI_MakeWire()
    for edge in edges:
        maker.Add(edge)
    return maker.Wire() if maker.IsDone() else wire


def _cross(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    return a[..., 0] * b[..., 1] - a[..., 1] * b[..., 0]


def _corner_turns(samples: list[_EdgeSamples], closed: bool) -> list[float]:
    """The signed angle turned at each corner between edges, left positive."""
    pairs = list(zip(samples, samples[1:])) + ([(samples[-1], samples[0])] if closed else [])
    return [float(np.arctan2(_cross(a.tangents[-1], b.tangents[0]), a.tangents[-1] @ b.tangents[0])) for a, b in pairs]


def _length(samples: list[_EdgeSamples]) -> float:
    return float(sum(np.hypot(*np.diff(s.points, axis=0).T).sum() for s in samples))


def _area_limits(samples: list[_EdgeSamples], left: float, right: float, closed: bool) -> tuple[float, float]:
    """What the area between the offsets `left` and `right` of the chain (both >= 0) can be. Length x thickness, plus a wedge on the
    outside of every bend, less one on its inside: with all of them, the exact area of offsets that do not fold over themselves (corners
    between a line and an arc are a little off it). A wall may fall to half its length x thickness where tight bends are trimmed away,
    and lower only when its exact area does; it never has more than the outside wedges allow."""
    wedges = []
    for s in samples:
        turns = np.arctan2(_cross(s.tangents[:-1], s.tangents[1:]), (s.tangents[:-1] * s.tangents[1:]).sum(axis=1))
        wedges += [float(turns[turns > 0].sum()), float(turns[turns < 0].sum())]
    wedges += [2.0 * np.tan(turn / 2.0) for turn in _corner_turns(samples, closed) if abs(turn) < np.pi - 1e-3]
    plain = _length(samples) * (left + right)
    outside = sum(right**2 * w if w > 0 else -(left**2) * w for w in wedges) / 2.0
    inside = sum(left**2 * w if w > 0 else -(right**2) * w for w in wedges) / 2.0
    return min(_MIN_AREA_SHARE * plain, 0.99 * (plain + outside - inside)), 1.05 * (plain + outside)


def _boundary_crosses_itself(face: TopoDS_Face, plane: gp_Pln) -> bool:
    """True when the face's sampled boundary crosses itself: the one check that sees a tight curve's offset fold over itself.
    `BRepCheck_Analyzer` calls such a face valid, and `BRepAlgoAPI_Check` on a prism of it misses the smaller folds, takes seconds, and
    on some good smooth closed curves gives up (`BOPAlgo_OperationAborted`, which is not a finding)."""
    starts, ends, wire_ids, orders, sizes = [], [], [], [], []
    explorer = TopExp_Explorer(face, TopAbs_WIRE)
    wire_index = 0
    while explorer.More():
        samples = _wire_samples(topods.Wire(explorer.Current()), plane, face)
        if samples:
            points = np.concatenate([s.points[:-1] for s in samples])
            starts.append(points)
            ends.append(np.roll(points, -1, axis=0))
            wire_ids.append(np.full(len(points), wire_index))
            orders.append(np.arange(len(points)))
            sizes.append(np.full(len(points), len(points)))
        wire_index += 1
        explorer.Next()
    if not starts:
        return True
    p, q = np.concatenate(starts), np.concatenate(ends)
    wire_id, order, size = np.concatenate(wire_ids), np.concatenate(orders), np.concatenate(sizes)
    d = q - p
    low, high = np.minimum(p, q), np.maximum(p, q)
    tolerance = 1e-9
    for start in range(0, len(p), 256):
        row = slice(start, start + 256)
        near = ((low[row, None] <= high[None]) & (low[None] <= high[row, None])).all(axis=2)
        i, j = np.nonzero(near)
        i = i + start
        gap = np.abs(order[i] - order[j])
        neighbours = (wire_id[i] == wire_id[j]) & ((gap <= 1) | (gap == size[i] - 1))
        i, j = i[~neighbours], j[~neighbours]
        a, b = _cross(d[i], p[j] - p[i]), _cross(d[i], q[j] - p[i])
        c, e = _cross(d[j], p[i] - p[j]), _cross(d[j], q[i] - p[j])
        scale = tolerance * np.maximum(1e-12, np.hypot(*d[i].T) * np.hypot(*d[j].T))
        if ((a * b < 0) & (c * e < 0) & (np.minimum(abs(a), abs(b)) > scale) & (np.minimum(abs(c), abs(e)) > scale)).any():
            return True
    return False


def _meets_itself(samples: list[_EdgeSamples]) -> bool:
    """True when an open chain crosses or touches itself, or runs straight back over its last line (its two ends may meet): a wall along it
    would lie over itself."""
    line = np.concatenate([samples[0].points[:1], *(s.points[1:] for s in samples)])
    line = line[np.concatenate([[True], np.hypot(*np.diff(line, axis=0).T) > 1e-9])]
    p, q = line[:-1], line[1:]
    d, near_enough = q - p, 1e-6
    length = np.hypot(*d.T)
    straight_back = (abs(_cross(d[:-1], d[1:])) <= near_enough * length[:-1] * length[1:]) & ((d[:-1] * d[1:]).sum(axis=1) < 0)
    if straight_back.any():
        return True
    ends_meet = np.hypot(*(line[0] - line[-1])) < 1e-6
    low, high = np.minimum(p, q) - near_enough, np.maximum(p, q)

    def splits(i: np.ndarray, j: np.ndarray) -> np.ndarray:
        """Whether the straight line through step i has the ends of step j on both sides of it, or touches one."""
        a, b = _cross(d[i], p[j] - p[i]) / length[i], _cross(d[i], q[j] - p[i]) / length[i]
        return (a * b < 0) | (np.minimum(abs(a), abs(b)) <= near_enough)

    for start in range(0, len(p), 256):
        row = slice(start, start + 256)
        i, j = np.nonzero(((low[row, None] <= high[None]) & (low[None] <= high[row, None])).all(axis=2))
        i = i + start
        apart = j - i >= 2
        if ends_meet:
            apart &= ~((i == 0) & (j == len(p) - 1))
        i, j = i[apart], j[apart]
        if (splits(i, j) & splits(j, i)).any():
            return True
    return False


def _follows_the_whole_chain(face: TopoDS_Face, plane: gp_Pln, samples: list[_EdgeSamples], left: float, right: float) -> bool:
    """Whether the wall is there all along the chain: the 2D offset can leave out a stretch beside a short line or a small fillet, and the
    area may still be sensible. Everything nearer to the chain than the thickness, on the wall's side, belongs to the wall, so points
    that far from their own place on the chain must be in it, unless another part of the chain is nearer (the inside of a bend)."""
    line = np.concatenate([s.points for s in samples])
    origin, x_dir, y_dir = plane.Location(), gp_Vec(plane.XAxis().Direction()), gp_Vec(plane.YAxis().Direction())
    for s in samples:
        n = len(s.points)
        if n == 2:
            d = s.points[1] - s.points[0]
            places = [(s.points[0] + d * f, d) for f in (0.02, 0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9, 0.98)]
            sagitta = 0.0
        else:
            picks = sorted({max(1, min(n - 2, round(f * (n - 1)))) for f in (0.02, 0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9, 0.98)})
            places = [(s.points[k], s.points[k + 1] - s.points[k - 1]) for k in picks]
            steps = np.hypot(*np.diff(s.points, axis=0).T)
            sagitta = max(s.max_left_bend, s.max_right_bend) * float(steps.max()) ** 2 / 8.0
        for side, amount in ((1.0, left), (-1.0, right)):
            if amount <= 0.0:
                continue
            for share in (0.5, 0.9):
                away = share * amount
                points = np.array([p + side * away * np.array([-d[1], d[0]]) / max(float(np.hypot(*d)), 1e-30) for p, d in places])
                nearest = _distance_to(points, line) >= away * (1.0 - 1e-3) - sagitta
                for u, v in points[nearest]:
                    at = origin.Translated(x_dir.Multiplied(float(u)).Added(y_dir.Multiplied(float(v))))
                    if BRepClass_FaceClassifier(face, at, 1e-7).State() not in (TopAbs_IN, TopAbs_ON):
                        return False
    return True


def _checked_section(
    face: TopoDS_Face, plane: gp_Pln, samples: list[_EdgeSamples], left: float, right: float, closed: bool
) -> TopoDS_Face:
    """`face` when it is a good section of the wall between the offsets `left` and `right` of the chain: valid, of a sensible area, not
    over itself, and with no stretch missing. Otherwise `ThinProfileError`."""
    if not BRepCheck_Analyzer(face).IsValid():
        raise ThinProfileError("offset_failed")
    if _boundary_crosses_itself(face, plane):
        raise ThinProfileError("overlaps")
    # Two edges lying on each other (a wall that just touches itself) do not cross, but OCCT's own check sees them. On the flat face it
    # takes milliseconds.
    if any(found.GetCheckStatus() == BOPAlgo_SelfIntersect for found in BRepAlgoAPI_Check(face, False, True).Result()):
        raise ThinProfileError("overlaps")
    area = abs(_area(face))
    low, high = _area_limits(samples, left, right, closed)
    if area < _MIN_AREA or not low <= area <= high or not _follows_the_whole_chain(face, plane, samples, left, right):
        raise ThinProfileError("offset_failed")
    return face


def _one_face(shape: TopoDS_Shape) -> TopoDS_Face:
    explorer = TopExp_Explorer(shape, TopAbs_FACE)
    faces = []
    while explorer.More():
        faces.append(topods.Face(explorer.Current()))
        explorer.Next()
    if len(faces) != 1:
        raise ThinProfileError("offset_failed")
    return faces[0]


def _joined_faces(faces: list[TopoDS_Face]) -> TopoDS_Face:
    """Flat faces that share edges, as one face."""
    if not faces:
        raise ThinProfileError("offset_failed")
    joined: TopoDS_Shape = faces[0]
    for face in faces[1:]:
        fuse = BRepAlgoAPI_Fuse(joined, face)
        if not fuse.IsDone():
            raise ThinProfileError("offset_failed")
        joined = fuse.Shape()
    if len(faces) > 1:
        unify = ShapeUpgrade_UnifySameDomain(joined, True, True, False)
        unify.Build()
        joined = unify.Shape()
    return _one_face(joined)


def _wires_of(shape: TopoDS_Shape) -> list[TopoDS_Wire]:
    wires = []
    explorer = TopExp_Explorer(shape, TopAbs_WIRE)
    while explorer.More():
        wires.append(topods.Wire(explorer.Current()))
        explorer.Next()
    return wires


def _base_face(solid: TopoDS_Shape, plane: gp_Pln) -> TopoDS_Face:
    """The flat base of a short wall standing on `plane`."""
    base = []
    explorer = TopExp_Explorer(solid, TopAbs_FACE)
    while explorer.More():
        face = topods.Face(explorer.Current())
        wires = _wires_of(face)
        # By its boundary, not its surface type: a thickened spline wall's flat base may lie on a ruled surface. Rebuilt on a real plane.
        if all(plane.Distance(point) < 1e-6 for wire in wires for point in _wire_points(wire)):
            base.append(face if BRepAdaptor_Surface(face).GetType() == GeomAbs_Plane or len(wires) > 1 else _face_of_wire(wires[0]))
        explorer.Next()
    return _joined_faces(base)


def _contains(face: TopoDS_Face, point: gp_Pnt) -> bool:
    return BRepClass_FaceClassifier(face, point, 1e-7).State() == TopAbs_IN


def _is_on_side(face: TopoDS_Face, side: WallSide, thickness: float) -> bool:
    """Whether the wall `face` lies on Side 1 of its chain and not on the other side, looked at beside `side.point`."""
    step = min(thickness, 1.0) * 1e-2
    return _contains(face, side.point.Translated(side.toward.Multiplied(step))) and not _contains(
        face, side.point.Translated(side.toward.Multiplied(-step))
    )


def _distance_to(points: np.ndarray, line: np.ndarray) -> np.ndarray:
    """How far each of `points` is from the polyline `line`."""
    a, d = line[:-1], np.diff(line, axis=0)
    out = []
    for block in range(0, len(points), 256):
        from_start = points[block : block + 256, None] - a[None]
        along = np.clip((from_start * d).sum(axis=2) / np.maximum((d * d).sum(axis=1), 1e-30), 0.0, 1.0)
        gap = from_start - along[..., None] * d
        out.append(np.hypot(gap[..., 0], gap[..., 1]).min(axis=1))
    return np.concatenate(out)


def _refuse_flipped_arcs(offset: TopoDS_Wire, amount: float, plane: gp_Pln, samples: list[_EdgeSamples]) -> None:
    """An arc offset inward by more than its radius can come back as an arc on the far side of its centre. A real offset is never nearer
    to the arc than `amount`; that one is."""
    tight = [s for s in samples if max(s.max_left_bend, s.max_right_bend) * amount >= 1.0]
    if not tight:
        return
    points = np.concatenate([s.points for s in _wire_samples(offset, plane)] or [np.empty((0, 2))])
    if not len(points) or any(float(_distance_to(points, s.points).min()) < 0.99 * amount for s in tight):
        raise ThinProfileError("offset_failed")


def _offset_section(wire: TopoDS_Wire, thickness: float, both: bool, plane: gp_Pln, samples: list[_EdgeSamples]) -> TopoDS_Face:
    """A wall section by the 2D offset: `thickness` is signed, and which side a sign is depends on the chain."""

    def offset(amount: float) -> TopoDS_Wire:
        wires = _offset_wires(wire, amount, open_result=True, plane=plane)
        if len(wires) != 1:
            raise ThinProfileError("offset_failed")
        _refuse_flipped_arcs(wires[0], abs(amount), plane, samples)
        return wires[0]

    if both:
        return _face_of_wire(_closing_wire(offset(thickness / 2.0), offset(-thickness / 2.0)))
    return _face_of_wire(_closing_wire(wire, offset(thickness)))


def _short_wall_section(wire: TopoDS_Wire, thickness: float, both: bool, plane: gp_Pln, samples: list[_EdgeSamples]) -> TopoDS_Face:
    """A wall section as the flat base of a short wall, thickened to one side (or to each, joined). Handles splines; not very sharp
    corners."""
    up = gp_Vec(plane.Axis().Direction()).Multiplied(max(1.0, abs(thickness)))
    shell = BRepPrimAPI_MakePrism(wire, up).Shape()
    amounts = (thickness / 2.0, -thickness / 2.0) if both else (thickness,)
    try:
        return _joined_faces([_base_face(thicken_shell_to_solid(shell, amount), plane) for amount in amounts])
    except _KERNEL_ERRORS:
        raise ThinProfileError("offset_failed") from None


def _open_section_by(
    method, wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection, plane: gp_Pln, side: WallSide, samples: list[_EdgeSamples]
) -> TopoDS_Face:
    if direction == ThicknessDirection.SYMMETRIC:
        return _checked_section(method(wire, thickness, True, plane, samples), plane, samples, thickness / 2.0, thickness / 2.0, closed=False)
    side1_is_left = _is_left(samples, plane, side)
    if direction == ThicknessDirection.INWARD:
        side = WallSide(side.point, side.toward.Reversed())
    on_left = side1_is_left == (direction == ThicknessDirection.OUTWARD)
    left, right = (thickness, 0.0) if on_left else (0.0, thickness)
    reasons = []
    # The sign that means "left" is not the same for every chain and method: build and look which side the wall is on.
    for amount in (thickness, -thickness) if on_left else (-thickness, thickness):
        try:
            face = method(wire, amount, False, plane, samples)
            if _is_on_side(face, side, thickness):
                return _checked_section(face, plane, samples, left, right, closed=False)
        except ThinProfileError as error:
            reasons.append(error.reason)
        except _KERNEL_ERRORS:
            reasons.append("offset_failed")
    raise ThinProfileError("overlaps" if "overlaps" in reasons else "offset_failed")


def _is_left(samples: list[_EdgeSamples], plane: gp_Pln, side: WallSide) -> bool:
    """Whether Side 1 is on the left of the wire's own walk (which need not be the way the line was drawn)."""
    axes = [gp_Vec(plane.XAxis().Direction()), gp_Vec(plane.YAxis().Direction())]
    point = np.array([gp_Vec(plane.Location(), side.point).Dot(axis) for axis in axes])
    toward = np.array([side.toward.Dot(axis) for axis in axes])
    best, is_left = np.inf, True
    for edge in samples:
        a, b = edge.points[:-1], edge.points[1:]
        d = b - a
        along = np.clip(((point - a) * d).sum(axis=1) / np.maximum((d * d).sum(axis=1), 1e-30), 0.0, 1.0)
        distance = np.hypot(*(a + along[:, None] * d - point).T)
        k = int(distance.argmin())
        if distance[k] < best:
            best, is_left = float(distance[k]), bool(_cross(d[k], toward) > 0)
    return is_left


def wall_section_open(
    wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection, plane: gp_Pln, side: WallSide
) -> TopoDS_Face:
    """The cross-section of a wall along one open chain: `OUTWARD` on Side 1 (`side`), `INWARD` on the other, `SYMMETRIC` half on each.
    `thickness` > 0. The 2D offset for lines and arcs, the base of a short thickened wall when the chain has a spline or an ellipse arc,
    and the other method when the first one's result is not good. Raises `ThinProfileError`: `too_thick` (a thinner wall would do),
    `overlaps` (the wall runs into itself) or `offset_failed`."""
    wire = _straight_curves_as_lines(wire)
    samples = _wire_samples(wire, plane)
    if not samples:
        raise ThinProfileError("offset_failed")
    if _meets_itself(samples):
        raise ThinProfileError("overlaps")
    if direction == ThicknessDirection.SYMMETRIC:
        left = right = thickness / 2.0
    else:
        on_left = _is_left(samples, plane, side) == (direction == ThicknessDirection.OUTWARD)
        left, right = (thickness, 0.0) if on_left else (0.0, thickness)
    # Where a bend is tighter than the wall on its inside, the 2D offset of lines and arcs is trimmed, which is right. The short wall is
    # not: it folds over itself or comes out inside out.
    tight = any(s.max_left_bend * left >= 1.0 or s.max_right_bend * right >= 1.0 for s in samples)
    if any(s.free_curve for s in samples):
        if tight:
            raise ThinProfileError("too_thick")
        methods = (_short_wall_section, _offset_section)
    else:
        methods = (_offset_section,) if tight else (_offset_section, _short_wall_section)
    reasons = []
    for method in methods:
        try:
            return _open_section_by(method, wire, thickness, direction, plane, side, samples)
        except ThinProfileError as error:
            reasons.append(error.reason)
        except _KERNEL_ERRORS:
            reasons.append("offset_failed")
    if "overlaps" in reasons:
        raise ThinProfileError("overlaps")
    try:
        _open_section_by(methods[0], wire, thickness / 100.0, direction, plane, side, samples)
    except (ThinProfileError, *_KERNEL_ERRORS):
        raise ThinProfileError("offset_failed") from None
    raise ThinProfileError("too_thick")


def _half_edges(edge: TopoDS_Edge) -> tuple[TopoDS_Edge, TopoDS_Edge]:
    """`edge` cut in the middle, the half that is walked first given first."""
    curve = BRepAdaptor_Curve(edge)
    first, last = curve.FirstParameter(), curve.LastParameter()
    source = BRep_Tool.Curve(edge)[0]
    middle = (first + last) / 2.0
    halves = [BRepBuilderAPI_MakeEdge(source, u, v).Edge() for u, v in ((first, middle), (middle, last))]
    return (halves[1], halves[0]) if edge.Orientation() == TopAbs_REVERSED else (halves[0], halves[1])


def _two_part_section(
    outer_wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection, plane: gp_Pln, runs_left: bool
) -> TopoDS_Face:
    """A closed wall's section as two open ones that meet end to end: the wire is cut across the middle of two of its edges, where it has no
    corner, so that the two walls end on the same two straight cuts. For the profiles `ring_for_closed_wire` cannot offset (lines mixed
    with splines). Hollowing a prism was tried first (docs/extrude-scope.md 3.1): on such a profile it comes back as the solid block."""
    edges = []
    explorer = BRepTools_WireExplorer(outer_wire)
    while explorer.More():
        edges.append(explorer.Current())
        explorer.Next()
    if len(edges) < 2:
        raise ThinProfileError("offset_failed")
    k = len(edges) // 2
    (first_a, first_b), (mid_a, mid_b) = _half_edges(edges[0]), _half_edges(edges[k])
    faces = []
    for part in ([first_b, *edges[1:k], mid_a], [mid_b, *edges[k + 1 :], first_a]):
        maker = BRepBuilderAPI_MakeWire()
        for edge in part:
            maker.Add(edge)
        if not maker.IsDone():
            raise ThinProfileError("offset_failed")
        wire = maker.Wire()
        # Side 1 is the outside. The side is looked at beside the first half edge, found on the original wire, whose walk is known.
        curve = BRepAdaptor_Curve(part[0])
        at, along = gp_Pnt(), gp_Vec()
        curve.D1((curve.FirstParameter() + curve.LastParameter()) / 2.0, at, along)
        walked_backwards = edges[0 if part[0] is first_b else k].Orientation() == TopAbs_REVERSED
        left = gp_Vec(plane.XAxis().Direction()).Crossed(gp_Vec(plane.YAxis().Direction())).Crossed(along)
        faces.append(
            wall_section_open(
                wire, thickness, direction, plane, WallSide(at, left.Multiplied(-1.0 if runs_left != walked_backwards else 1.0).Normalized())
            )
        )
    return _joined_faces(faces)


def wall_section_closed(
    outer_wire: TopoDS_Wire, thickness: float, direction: ThicknessDirection, plane: gp_Pln
) -> TopoDS_Face:
    """The cross-section of a wall along one closed wire: `ring_for_closed_wire`, and when that fails, or gives a ring that is not good, two
    open walls that meet end to end. `thickness` > 0; reasons as `wall_section_open`."""
    outer_wire = _straight_curves_as_lines(outer_wire)
    samples = _wire_samples(outer_wire, plane)
    if not samples:
        raise ThinProfileError("offset_failed")
    base = _face_of_wire(outer_wire)
    base_area = abs(_area(base))
    boundary = np.concatenate([s.points for s in samples])
    runs_left = float(_cross(boundary, np.roll(boundary, -1, axis=0)).sum()) > 0  # counter-clockwise: the material is on the left
    inner, outer = {
        ThicknessDirection.OUTWARD: (0.0, thickness),
        ThicknessDirection.INWARD: (thickness, 0.0),
        ThicknessDirection.SYMMETRIC: (thickness / 2.0, thickness / 2.0),
    }[direction]
    left, right = (inner, outer) if runs_left else (outer, inner)
    if any(s.free_curve and (s.max_left_bend * left >= 1.0 or s.max_right_bend * right >= 1.0) for s in samples):
        raise ThinProfileError("too_thick")

    def checked(ring: TopoDS_Face, t: float) -> TopoDS_Face:
        # An outward wall's outer boundary holds more than the profile, an inward one's exactly it.
        within = abs(_area(_face_of_wire(breptools.OuterWire(ring))))
        if (within > base_area * (1.0 + 1e-6)) != (outer > 0.0):
            raise ThinProfileError("offset_failed")
        wires = _wires_of(ring)
        if len(wires) != 2:
            raise ThinProfileError("offset_failed")
        # A wall thicker than the profile's half width can come back inside out (a circle of radius 10 offset inward by 12 is a circle of
        # radius 2): its two boundaries are then not one thickness apart.
        apart = BRepExtrema_DistShapeShape(wires[0], wires[1])
        if not apart.IsDone() or abs(apart.Value() - t) > 1e-3 * t:
            raise ThinProfileError("offset_failed")
        share = t / thickness
        return _checked_section(ring, plane, samples, left * share, right * share, closed=True)

    reasons = []
    for method in (ring_for_closed_wire, lambda *args: _two_part_section(*args, plane, runs_left)):
        try:
            return checked(method(outer_wire, thickness, direction), thickness)
        except ThinProfileError as error:
            reasons.append(error.reason)
        except _KERNEL_ERRORS:
            reasons.append("offset_failed")
    if "overlaps" in reasons:
        raise ThinProfileError("overlaps")
    for method in (ring_for_closed_wire, lambda *args: _two_part_section(*args, plane, runs_left)):
        try:
            checked(method(outer_wire, thickness / 100.0, direction), thickness / 100.0)
        except (ThinProfileError, *_KERNEL_ERRORS):
            continue
        raise ThinProfileError("too_thick")
    raise ThinProfileError("offset_failed")


def side_away_from_axis(wire: TopoDS_Wire, plane: gp_Pln, axis: gp_Ax1) -> WallSide:
    """The `WallSide` whose Side 1 is the side of the chain away from a Revolve's `axis`, on average along it."""
    samples = _wire_samples(wire, plane)
    if not samples:
        raise ThinProfileError("offset_failed")
    x_dir, y_dir = gp_Vec(plane.XAxis().Direction()), gp_Vec(plane.YAxis().Direction())

    def world(uv) -> gp_Pnt:
        return plane.Location().Translated(x_dir.Multiplied(float(uv[0])).Added(y_dir.Multiplied(float(uv[1]))))

    along = gp_Vec(axis.Direction())
    outward = 0.0
    for edge in samples:
        for a, b in zip(edge.points[:-1], edge.points[1:]):
            from_axis = gp_Vec(axis.Location(), world((a + b) / 2.0))
            radial = from_axis.Subtracted(along.Multiplied(from_axis.Dot(along)))
            if radial.Magnitude() < 1e-9:
                continue
            step = b - a  # its left normal, as long as the step: a weight by length
            outward += x_dir.Multiplied(float(-step[1])).Added(y_dir.Multiplied(float(step[0]))).Dot(radial.Normalized())
    middle = samples[0]
    k = (len(middle.points) - 1) // 2
    a, b = middle.points[k], middle.points[k + 1]
    step = (b - a) * (1.0 if outward >= 0 else -1.0)
    toward = x_dir.Multiplied(float(-step[1])).Added(y_dir.Multiplied(float(step[0])))
    # On a curve the chord's middle is a little off it: use the sample itself there.
    point = world((a + b) / 2.0) if len(middle.points) == 2 else world(a)
    return WallSide(point, toward.Normalized())


def refuse_touching_sections(sections: list[TopoDS_Shape]) -> None:
    """`overlaps` when two walls of one feature touch: the shape they make together would lie over itself, and a cut or a fuse with that
    can lose the whole body."""
    boxes = []
    for section in sections:
        box = Bnd_Box()
        brepbndlib.Add(section, box)
        box.Enlarge(1e-6)
        boxes.append(box)
    for i, section in enumerate(sections):
        for j in range(i):
            if boxes[i].IsOut(boxes[j]):
                continue  # most pairs of a long text: the exact distance is slow
            apart = BRepExtrema_DistShapeShape(section, sections[j])
            if not apart.IsDone():
                raise ThinProfileError("offset_failed")
            if apart.Value() < 1e-6:
                raise ThinProfileError("overlaps")


__all__ = [
    "ThinProfileError",
    "WallSide",
    "checked_ring",
    "refuse_touching_sections",
    "distance_to_axis",
    "ring_crosses_axis",
    "ring_for_closed_wire",
    "ring_for_open_wire",
    "side_away_from_axis",
    "wall_section_closed",
    "wall_section_open",
]
