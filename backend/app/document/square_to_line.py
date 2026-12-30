"""`PlaneType.SQUARE_TO_LINE` (docs/fabrications-worker-briefs.md, brief P): a plane square to a line, through a point or at a place along
it. The line (`along`) is a line, arc or spline of a 2D sketch, a line of a 3D sketch, a Body edge or a curve feature. The plane's origin is
always on the line, so a round profile drawn on the origin is round the line. Its normal runs the way the line runs, from its start to its
end; `from_end` only says which end a place is counted from.

`resolve_square_to_line` is what a rebuild uses: it never refuses a distance that is longer than the line has become, it stops at the end and
says so (`LINE_TOO_SHORT`). A create or an update refuses one (`refuse_outside_line`). Whatever else makes the plane impossible is raised as
`OwnReferenceUnresolved`, so a rebuild leaves out what was built on the plane and keeps the rest of the Part."""

import math
from dataclasses import dataclass, field

from fastapi import HTTPException
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepTools import BRepTools_WireExplorer
from OCC.Core.Extrema import Extrema_ExtPC
from OCC.Core.GCPnts import GCPnts_AbscissaPoint
from OCC.Core.GeomAbs import GeomAbs_Line
from OCC.Core.gp import gp_Pnt, gp_Vec
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_REVERSED
from OCC.Core.TopoDS import TopoDS_Edge, TopoDS_Shape, topods

from app.document.extrude import OwnReferenceUnresolved, resolve_subshape_from_bodies
from app.document.models import CreatePlaneFeature, CurveFeature, Part, ResolvedPlane, SketchOrEdgeRef
from app.document.plane_geometry import plane_square_to
from app.sketch.models import Arc, Line, SketchEntityType, Spline
from app.sketch.store import resolve_sketch_entity
from app.sketch3d.models import SAME_PLACE

# The entities of a 2D sketch that a plane can be square to.
SKETCH_LINE_TYPES = (SketchEntityType.LINE, SketchEntityType.ARC, SketchEntityType.SPLINE)
# The warning of a stored distance that is past the end of a line that got shorter.
LINE_TOO_SHORT = "line_too_short"
# How far a point may be off the square at the nearest place of a curve and still count as on it (mm).
_SQUARE_ENOUGH = 1e-3
# How far past the end a typed distance may be: a length the app shows is rounded.
_LENGTH_SLACK = 1e-3
_ARC_LENGTH_TOLERANCE = 1e-7


@dataclass(frozen=True)
class _Piece:
    """One edge of the line, run `forward` along its own parameter or back."""

    edge: TopoDS_Edge
    forward: bool
    length: float

    def at(self, s: float) -> tuple[gp_Pnt, gp_Vec]:
        """The point and the unit direction of travel `s` mm along this piece."""
        adaptor = BRepAdaptor_Curve(self.edge)
        s = max(0.0, min(self.length, s))
        abscissa = GCPnts_AbscissaPoint(_ARC_LENGTH_TOLERANCE, adaptor, s if self.forward else self.length - s, adaptor.FirstParameter())
        if not abscissa.IsDone():
            raise _unusable("no place at that length along the line")
        point, tangent = gp_Pnt(), gp_Vec()
        adaptor.D1(abscissa.Parameter(), point, tangent)
        if tangent.Magnitude() < 1e-12:
            raise _unusable("the line has no direction there")
        tangent.Normalize()
        return point, tangent if self.forward else tangent.Reversed()

    def nearest(self, point: gp_Pnt) -> list[float]:
        """How far along this piece the places nearest to `point` may be: each foot of a perpendicular from it, and both ends."""
        adaptor = BRepAdaptor_Curve(self.edge)
        first, last = adaptor.FirstParameter(), adaptor.LastParameter()
        found = [0.0, self.length]
        extrema = Extrema_ExtPC(point, adaptor, first, last)
        if extrema.IsDone():
            for index in range(1, extrema.NbExt() + 1):
                u = extrema.Point(index).Parameter()
                along = GCPnts_AbscissaPoint.Length(adaptor, first, u, _ARC_LENGTH_TOLERANCE)
                found.append(along if self.forward else self.length - along)
        return [max(0.0, min(self.length, s)) for s in found]


@dataclass(frozen=True)
class _Run:
    """The line as pieces in order from its start."""

    pieces: list[_Piece]

    @property
    def length(self) -> float:
        return sum(piece.length for piece in self.pieces)

    @property
    def is_straight(self) -> bool:
        return len(self.pieces) == 1 and BRepAdaptor_Curve(self.pieces[0].edge).GetType() == GeomAbs_Line

    def at(self, s: float) -> tuple[gp_Pnt, gp_Vec]:
        before = 0.0
        for piece in self.pieces[:-1]:
            if s <= before + piece.length:
                return piece.at(s - before)
            before += piece.length
        return self.pieces[-1].at(s - before)


@dataclass
class SquarePlane:
    """The plane, and where on its line it is: `fraction` and `distance` counted from the end `from_end` names. Through a point beside the
    ends of a straight line they are below 0 or past the length."""

    plane: ResolvedPlane
    length: float
    fraction: float
    distance: float
    warnings: list[str] = field(default_factory=list)


def _unusable_detail(reason: str) -> dict[str, str]:
    return {"type": "unusable_line", "detail": f"A plane cannot be made square to this line: {reason}", "reason": reason}


def _unusable(reason: str) -> HTTPException:
    return HTTPException(status_code=422, detail=_unusable_detail(reason))


def _length(edge: TopoDS_Edge) -> float:
    props = GProp_GProps()
    brepgprop.LinearProperties(edge, props)
    return props.Mass()


def _run_of(edges: list[tuple[TopoDS_Edge, bool]]) -> _Run:
    pieces = [_Piece(edge, forward, _length(edge)) for edge, forward in edges if not BRep_Tool.Degenerated(edge)]
    pieces = [piece for piece in pieces if piece.length > SAME_PLACE]
    if not pieces:
        raise _unusable("the line has no length")
    return _Run(pieces)


def _ends(edge: TopoDS_Edge) -> tuple[gp_Pnt, gp_Pnt]:
    adaptor = BRepAdaptor_Curve(edge)
    return adaptor.Value(adaptor.FirstParameter()), adaptor.Value(adaptor.LastParameter())


def _sketch_run(part: Part, ref: SketchOrEdgeRef, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> _Run:
    """A line, arc or spline of a 2D sketch, from the entity's own start: the edges a Sweep along it would use (`sweep._resolve_path_segment`,
    which on a mirrored sketch plane builds an arc from its end to its start, so each edge is turned to carry on from the one before)."""
    from app.document.sweep import _resolve_path_segment  # it imports create_plane, which imports this module

    entity_ref = ref.sketch_entity_ref
    entity = resolve_sketch_entity(entity_ref)  # `missing_reference` for one that is gone
    if entity_ref.entity_type not in SKETCH_LINE_TYPES or not isinstance(entity, (Line, Arc, Spline)):
        raise _unusable("not a line, an arc or a spline")
    segment = _resolve_path_segment(part, entity_ref, bodies, excluded)
    edges, current = [], segment.start
    for edge in segment.edges:
        first, last = _ends(edge)
        forward = first.Distance(current) <= last.Distance(current)
        edges.append((edge, forward))
        current = last if forward else first
    return _run_of(edges)


def _run(part: Part, ref: SketchOrEdgeRef, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> _Run:
    if ref.sketch_entity_ref is not None:
        return _sketch_run(part, ref, bodies, excluded)
    if ref.sketch_3d_ref is not None:
        from app.document.sketch_3d import line_ends

        a, b = line_ends(part, ref.sketch_3d_ref, bodies, excluded)  # corner to corner: a bend does not shorten it
        if math.dist(a, b) <= SAME_PLACE:
            raise _unusable("the line has no length")
        return _run_of([(BRepBuilderAPI_MakeEdge(gp_Pnt(*a), gp_Pnt(*b)).Edge(), True)])
    if ref.edge_ref is not None:
        # Its own parameter, never the edge's orientation: that depends on which face it was found through.
        return _run_of([(topods.Edge(resolve_subshape_from_bodies(bodies, ref.edge_ref)), True)])
    from app.document.curve import resolve_curve_feature_by_id

    if not isinstance(part.get_feature(ref.curve_feature_id), CurveFeature):
        raise HTTPException(status_code=422, detail={"type": "missing_reference", "curve_feature_id": ref.curve_feature_id})
    wire = resolve_curve_feature_by_id(part, ref.curve_feature_id, bodies, excluded).wire
    edges = []
    explorer = BRepTools_WireExplorer(wire)
    while explorer.More():
        edges.append((explorer.Current(), explorer.Current().Orientation() != TopAbs_REVERSED))
        explorer.Next()
    return _run_of(edges)


def _off_square(run: _Run, s: float, point: gp_Pnt) -> float:
    """How far `point` is from the plane square to the line `s` mm along it."""
    place, tangent = run.at(s)
    return abs(gp_Vec(place, point).Dot(tangent))


def _through(run: _Run, point: gp_Pnt, curve_name: dict) -> float:
    """How far along the line its plane through `point` is. A straight line also has one for a point beside its ends; a curve takes its
    nearest place, which must be square to the point: it is not at an end that the point is past, nor at a sharp corner."""
    if run.is_straight:
        start, tangent = run.at(0.0)
        return gp_Vec(start, point).Dot(tangent)
    places, before = [], 0.0
    for piece in run.pieces:
        places.extend(before + s for s in piece.nearest(point))
        before += piece.length
    distances = [run.at(s)[0].Distance(point) for s in places]
    shortest = min(distances)
    # Where an arc or a spline starts again at its own start, or two places are as near (a point on a circle's axis), one that is square.
    square = [s for s, d in zip(places, distances) if d <= shortest + SAME_PLACE and _off_square(run, s, point) <= _SQUARE_ENOUGH]
    if not square:
        sentence = "No place on the curve is square to that point: the nearest is one of its ends"
        raise HTTPException(status_code=422, detail={"type": "point_not_square_to_curve", "detail": sentence, **curve_name})
    return min(square)


def _solve(part: Part, feature: CreatePlaneFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> SquarePlane:
    from app.document.create_plane import resolve_point_ref_position

    run = _run(part, feature.along, bodies, excluded)
    length = run.length
    warnings = []
    if feature.through is not None:
        point = gp_Pnt(*resolve_point_ref_position(part, bodies, feature.through, excluded))
        s = _through(run, point, {"length": length})
        distance = length - s if feature.from_end else s
    else:
        distance = feature.at_distance if feature.at_distance is not None else feature.at_fraction * length
        if distance > length + _LENGTH_SLACK:
            warnings.append(LINE_TOO_SHORT)
        distance = max(0.0, min(length, distance))
        s = length - distance if feature.from_end else distance
    if 0.0 <= s <= length:
        place, tangent = run.at(s)
    else:  # beside the ends of a straight line
        start, tangent = run.at(0.0)
        place = start.Translated(gp_Vec(tangent.XYZ().Multiplied(s)))
    plane = plane_square_to((place.X(), place.Y(), place.Z()), (tangent.X(), tangent.Y(), tangent.Z()))
    return SquarePlane(plane=plane, length=length, fraction=distance / length, distance=distance, warnings=warnings)


class SquarePlaneLost(OwnReferenceUnresolved):
    """The plane cannot be made any more: a rebuild leaves out whatever is built on it (`extrude._apply_feature_to_bodies`)."""


def resolve_square_to_line(
    part: Part, feature: CreatePlaneFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str] = frozenset()
) -> SquarePlane:
    try:
        return _solve(part, feature, bodies, excluded)
    except HTTPException as error:
        raise SquarePlaneLost(status_code=error.status_code, detail=error.detail) from None
    except RuntimeError:  # OCCT
        raise SquarePlaneLost(status_code=422, detail=_unusable_detail("the line cannot be measured")) from None


def refuse_outside_line(part: Part, feature: CreatePlaneFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> None:
    """422 `outside_line`, with the line's length, for an `at_distance` that a create or an update names and the line does not reach."""
    if feature.at_distance is None:
        return
    length = resolve_square_to_line(part, feature, bodies, excluded).length
    if not -_LENGTH_SLACK <= feature.at_distance <= length + _LENGTH_SLACK:
        sentence = f"The line is {round(length, 2):g} mm long, so a plane cannot be {feature.at_distance:g} mm along it"
        raise HTTPException(status_code=422, detail={"type": "outside_line", "detail": sentence, "length": length, "distance": feature.at_distance})


def lost_line_references(part: Part, feature: CreatePlaneFeature) -> dict[str, str]:
    """Which of `along` and `through` names something of a 2D sketch, or a curve feature, that is gone. (A Body's edge or vertex and a 3D
    sketch's line or point are found by the walks every Feature has.)"""
    lost = {}
    sketch_refs = {"along": feature.along.sketch_entity_ref if feature.along else None}
    sketch_refs["through"] = feature.through.sketch_point_ref if feature.through else None
    for path, ref in sketch_refs.items():
        if ref is None:
            continue
        try:
            resolve_sketch_entity(ref)
        except HTTPException:
            lost[path] = "point_missing" if ref.entity_type == SketchEntityType.POINT else "line_missing"
    curve_id = feature.along.curve_feature_id if feature.along else None
    if curve_id is not None and not isinstance(part.get_feature(curve_id), CurveFeature):
        lost["along"] = "curve_missing"
    return lost
