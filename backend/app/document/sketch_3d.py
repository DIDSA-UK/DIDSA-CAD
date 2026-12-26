"""3D sketches in a Part (docs/3d-sketch-scope.md): what a sketch follows is turned into numbers for `app.sketch3d`, and the solved sketch
into points, axes and paths for the other Features. The HTTP calls are in `sketch_3d_routes`.

Everything that needs a sketch's points gets them from `resolved_sketch_3d`. It never changes the saved sketch."""

from __future__ import annotations

import dataclasses
import logging
from dataclasses import dataclass, field
from functools import lru_cache
from typing import Iterator

import numpy as np
from fastapi import HTTPException
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge
from OCC.Core.GC import GC_MakeArcOfCircle
from OCC.Core.GCPnts import GCPnts_AbscissaPoint
from OCC.Core.GeomAbs import GeomAbs_Line
from OCC.Core.gp import gp_Pnt
from OCC.Core.TopoDS import TopoDS_Edge, TopoDS_Shape, topods

from app.document.create_plane import _circle_centre_of_edge, _resolve_vertex_position, resolve_plane_ref
from app.document.extrude import OwnReferenceUnresolved, resolve_subshape_from_bodies
from app.document.models import (
    Feature,
    Part,
    PlaneRef,
    Sketch3DEntityRef,
    Sketch3DEntityType,
    Sketch3DFeature,
    Sketch3DPartRef,
    SketchOrEdgeRef,
    SubShapeRef,
)
from app.document.subshape_identity import find_refs
from app.sketch3d import steps
from app.sketch3d.models import (
    ORIGIN,
    EdgeAt,
    Item,
    Line3D,
    PlaneAt,
    PointAt,
    Resolved,
    Sketch3D,
    Vec,
    add,
    norm,
    sub,
    times,
)
from app.sketch3d.steps import Answer
from app.sketch3d.validate import bend_tangent, check_bends

logger = logging.getLogger(__name__)

# Found, but not something of the kind a relation needs: the `reason` of the refusal.
_UNUSABLE = {
    "non_planar_reference": "not_flat",
    "not_a_circular_edge": "not_round",
    "not_a_straight_edge": "not_straight",
}
LOST = "lost_reference"
_SHORTEST_EDGE = 1e-6
_FLATTEST_ARC = 1e-9


class Sketch3DEntityLost(OwnReferenceUnresolved):
    """A Feature uses a line or a point of a 3D sketch that is not there any more. A create or an update is refused; a rebuild leaves the
    Feature out (`extrude._apply_feature_to_bodies`) and the Feature's response reports it, so the rest of the Part is still made."""

    def __init__(self, ref: Sketch3DEntityRef):
        detail = {"type": "missing_reference", **dataclasses.asdict(ref)}
        super().__init__(status_code=422, detail=detail)


# --- What a sketch takes from the Part ------------------------------------------------------------------------------------------------


def items_with_part(state: Sketch3D) -> list[Item]:
    return [item for item in (*state.relations, *state.sizes) if item.part is not None]


def _xyz(point: gp_Pnt) -> Vec:
    return (point.X(), point.Y(), point.Z())


def _curve(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> BRepAdaptor_Curve:
    return BRepAdaptor_Curve(topods.Edge(resolve_subshape_from_bodies(bodies, ref)))


def _plane_at(part: Part, bodies: dict[str, TopoDS_Shape], ref: PlaneRef, excluded: frozenset[str]) -> PlaneAt:
    plane = resolve_plane_ref(part, bodies, ref, excluded)
    return PlaneAt(plane.origin, plane.normal)


def resolve_part_ref(
    part: Part, bodies: dict[str, TopoDS_Shape], ref: Sketch3DPartRef, excluded: frozenset[str]
) -> PlaneAt | EdgeAt | PointAt | str:
    """Where it is now, or in one word why it cannot be used: `lost_reference`, `not_flat`, `not_round` or `not_straight`."""
    try:
        if ref.plane is not None:
            return _plane_at(part, bodies, ref.plane, excluded)
        if ref.vertex is not None:
            return PointAt(_xyz(_resolve_vertex_position(bodies, ref.vertex)))
        if ref.circle_centre is not None:
            return PointAt(_circle_centre_of_edge(bodies, ref.circle_centre))
        if ref.edge_middle is not None:
            curve = _curve(bodies, ref.edge_middle)
            half = GCPnts_AbscissaPoint.Length(curve) / 2
            return PointAt(_xyz(curve.Value(GCPnts_AbscissaPoint(curve, half, curve.FirstParameter()).Parameter())))
        assert ref.edge is not None
        curve = _curve(bodies, ref.edge)
        if curve.GetType() != GeomAbs_Line:
            return _UNUSABLE["not_a_straight_edge"]
        line = curve.Line()
        direction = line.Direction()
        return EdgeAt(_xyz(line.Location()), (direction.X(), direction.Y(), direction.Z()))
    except HTTPException as error:
        detail = error.detail if isinstance(error.detail, dict) else {}
        return _UNUSABLE.get(str(detail.get("type")), LOST)
    except RuntimeError:  # OCCT, on a shape it cannot measure
        return LOST


def _last_seen(ref: Sketch3DPartRef) -> PointAt | None:
    """Where a corner, a circle's centre or an edge's middle was when it was last found. The saved point can be older than that: it
    follows on a copy, and only an edit saves it."""
    shape = ref.vertex or ref.circle_centre or ref.edge_middle
    if shape is None or shape.signature is None:
        return None
    return PointAt(shape.signature.centre if ref.circle_centre is not None else shape.signature.position)


# --- Solving -------------------------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class SolvedSketch3D:
    """A 3D sketch where the Part is now. One of these is shared by all who read the sketch: change nothing in it."""

    answer: Answer
    resolved: Resolved
    lost: dict[str, str]  # relation or size id: why what it takes from the Part cannot be used

    def places(self) -> dict[str, Vec]:
        return {ORIGIN: (0.0, 0.0, 0.0), **{point.id: point.at for point in self.answer.state.points}}


@dataclass(frozen=True)
class _Question:
    """What an answer depends on. Equal when `key` is, so an unchanged sketch in an unchanged Part is not solved again."""

    key: str
    state: Sketch3D = field(compare=False)
    resolved: Resolved = field(compare=False)
    seen: Resolved = field(compare=False)
    planes: dict[str, PlaneAt] = field(compare=False)


def solve_sketch(part: Part, feature: Sketch3DFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> SolvedSketch3D:
    """`feature`'s sketch against `bodies`, which must be the Bodies before it."""
    found = {item.id: resolve_part_ref(part, bodies, item.part, excluded) for item in items_with_part(feature.state)}
    resolved = {item_id: where for item_id, where in found.items() if not isinstance(where, str)}
    lost = {item_id: why for item_id, why in found.items() if isinstance(why, str)}
    follows = [r for r in feature.state.relations if r.kind == "follow" and r.id in lost]
    seen = {relation.id: where for relation in follows if (where := _last_seen(relation.part)) is not None}
    # A reference's signature is not in its `repr`, and the answer hands the reference on.
    signatures = [ref.signature for _, ref in find_refs(feature.state, SubShapeRef)]
    key = repr((feature.state, resolved, seen, feature.planes, signatures))
    return SolvedSketch3D(_answer(_Question(key, feature.state, resolved, seen, feature.planes)), resolved, lost)


@lru_cache(maxsize=64)
def _answer(question: _Question) -> Answer:
    known = {**question.resolved, **question.seen}
    before = {size_id: plane for size_id, plane in question.planes.items() if known.get(size_id, plane) != plane}
    answer = steps.read(question.state, known)
    if before or not answer.solved:
        try:
            answer = steps.solve(question.state, known, before)
        except (ArithmeticError, np.linalg.LinAlgError):
            logger.exception("A 3D sketch could not be solved again; it keeps its last shape")
            answer.solved = False
            answer.warnings.append({"type": "cannot_solve", "blamed": []})
    if not question.seen:
        return answer
    # Now that the lost points are where they were last seen, say that they are lost.
    left = steps.read(answer.state, question.resolved)
    left.solved = left.solved and answer.solved
    left.warnings += [warning for warning in answer.warnings if warning not in left.warnings]
    return left


def resolved_sketch_3d(
    part: Part, feature: Sketch3DFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]
) -> SolvedSketch3D:
    """The one way to a 3D sketch's points. `bodies`: those of a rebuild that has passed the sketch (which knows it as it was solved at
    its own place in the history, `PartBodies`), or else the Bodies before it."""
    known = getattr(bodies, "sketches_3d", {}).get(feature.id)
    return known if known is not None else solve_sketch(part, feature, bodies, excluded)


def planes_of_sizes(state: Sketch3D, resolved: Resolved, before: dict[str, PlaneAt]) -> dict[str, PlaneAt]:
    """`Sketch3DFeature.planes` for a state that is saved: each `to_plane` size's plane as it is now, or as it was if it is lost."""
    known = {**before, **resolved}
    return {size.id: known[size.id] for size in state.sizes if size.kind == "to_plane" and size.id in known}


# --- For the Features that use a sketch -----------------------------------------------------------------------------------------------


def _solved_for(
    part: Part, ref: Sketch3DEntityRef, wanted: Sketch3DEntityType, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]
) -> SolvedSketch3D:
    feature = part.get_feature(ref.feature_id)
    if not isinstance(feature, Sketch3DFeature) or ref.entity_type != wanted:
        raise Sketch3DEntityLost(ref)
    return resolved_sketch_3d(part, feature, bodies, excluded)


def point_position(part: Part, ref: Sketch3DEntityRef, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> Vec:
    place = _solved_for(part, ref, Sketch3DEntityType.POINT, bodies, excluded).places().get(ref.entity_id)
    if place is None:
        raise Sketch3DEntityLost(ref)
    return place


def line_ends(part: Part, ref: Sketch3DEntityRef, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> tuple[Vec, Vec]:
    """From its `a` to its `b`, corner to corner: a bend does not shorten it."""
    solved = _solved_for(part, ref, Sketch3DEntityType.LINE, bodies, excluded)
    line = next((line for line in solved.answer.state.lines if line.id == ref.entity_id), None)
    if line is None:
        raise Sketch3DEntityLost(ref)
    places = solved.places()
    return places[line.a], places[line.b]


def line_edge(a: Vec, b: Vec) -> TopoDS_Edge:
    return BRepBuilderAPI_MakeEdge(gp_Pnt(*a), gp_Pnt(*b)).Edge()


def lost_entities(part: Part, feature: Feature) -> dict[str, str]:
    """The lines and points of 3D sketches that `feature` uses and that are gone: where in the Feature each is named, and why."""
    lost = {}
    for path, ref in find_refs(feature, Sketch3DEntityRef):
        sketch = part.get_feature(ref.feature_id)
        if not isinstance(sketch, Sketch3DFeature):
            lost[path] = "sketch_missing"
            continue
        is_line = ref.entity_type == Sketch3DEntityType.LINE
        things = {line.id for line in sketch.state.lines} if is_line else {ORIGIN, *(point.id for point in sketch.state.points)}
        if ref.entity_id not in things:
            lost[path] = f"{ref.entity_type.value}_missing"
    return lost


# --- Paths ---------------------------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class PathLine:
    """One line of a path. `start` and `end` are its corners, by which it is joined to the next; `edges` run from `start` to `end`: the
    line, cut back at a bend, and the arc of each bend that no earlier line of the path has."""

    start: Vec
    end: Vec
    edges: list[TopoDS_Edge]


def path_segments(
    part: Part, path_refs: list[SketchOrEdgeRef], bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]
) -> dict[int, PathLine]:
    """The lines of 3D sketches in a path, by their index in it. A corner's bend is made when both its lines are in the path; a line whose
    neighbour is not runs on to the sharp corner. A bend that no longer fits is left out (the sketch carries a warning for it)."""
    by_sketch: dict[str, dict[str, int]] = {}
    ends = {}
    for index, ref in enumerate(path_refs):
        if (line_ref := ref.sketch_3d_ref) is not None:
            ends[index] = line_ends(part, line_ref, bodies, excluded)
            by_sketch.setdefault(line_ref.feature_id, {}).setdefault(line_ref.entity_id, index)
    made = {index: PathLine(a, b, [line_edge(a, b)]) for index, (a, b) in ends.items()}
    for feature_id, index_of in by_sketch.items():
        sketch = part.get_feature(feature_id)
        assert isinstance(sketch, Sketch3DFeature)
        made.update(_bent(resolved_sketch_3d(part, sketch, bodies, excluded), index_of))
    return made


def drawn_edges(solved: SolvedSketch3D) -> list[TopoDS_Edge]:
    """Every line of a sketch as it is drawn: not the construction lines, and with its bends. A corner where one of the two lines is a
    construction line stays sharp, as in a path."""
    places = solved.places()
    lines = {line.id: line for line in solved.answer.state.lines if not line.construction}
    index_of = {line_id: index for index, line_id in enumerate(lines)}
    made = {index_of[line.id]: [line_edge(places[line.a], places[line.b])] for line in lines.values()}
    made.update((index, bent.edges) for index, bent in _bent(solved, index_of))
    return [edge for edges in made.values() for edge in edges]


def _bends_that_fit(state: Sketch3D) -> dict[str, float]:
    bends = {bend.point_id: bend.radius for bend in state.bends}
    while (bad := check_bends(dataclasses.replace(state, bends=[b for b in state.bends if b.point_id in bends]))) is not None:
        del bends[bad[0]]
    return bends


def _bent(solved: SolvedSketch3D, index_of: dict[str, int]) -> Iterator[tuple[int, PathLine]]:
    """The lines in `index_of` (line id: index in the path) that have a bend at an end."""
    places = solved.places()
    lines = {line.id: line for line in solved.answer.state.lines if line.id in index_of}
    cut: dict[tuple[str, str], Vec] = {}  # (line, corner): where the line stops short of the corner
    arcs: dict[str, dict[str, tuple[str, Vec]]] = {}  # line that has the arc: {corner: (the other line, the arc's middle)}
    for corner, radius in _bends_that_fit(solved.answer.state).items():
        pair = sorted((line for line in lines.values() if corner in (line.a, line.b)), key=lambda line: index_of[line.id])
        if len(pair) != 2:
            continue
        at = places[corner]
        out = [_unit(sub(places[_other(line, corner)], at)) for line in pair]
        tangent = bend_tangent(radius, at, *(add(at, way) for way in out))
        if tangent**2 / (2 * radius) <= _FLATTEST_ARC:  # how far the arc stands out: OCCT makes none from three points in a row
            continue
        for line, way in zip(pair, out):
            cut[line.id, corner] = add(at, times(way, tangent))
        to_centre = norm((tangent, radius, 0.0))
        middle = add(at, times(_unit(add(*out)), to_centre - radius))
        arcs.setdefault(pair[1].id, {})[corner] = (pair[0].id, middle)
    for line in lines.values():
        if (line.id, line.a) not in cut and (line.id, line.b) not in cut:
            continue
        start, end = cut.get((line.id, line.a), places[line.a]), cut.get((line.id, line.b), places[line.b])
        own = arcs.get(line.id, {})
        edges = []
        if line.a in own:
            other, middle = own[line.a]
            edges.append(_arc(cut[other, line.a], middle, start))
        if norm(sub(end, start)) > _SHORTEST_EDGE:  # two bends can meet in the middle of a line
            edges.append(line_edge(start, end))
        if line.b in own:
            other, middle = own[line.b]
            edges.append(_arc(end, middle, cut[other, line.b]))
        yield index_of[line.id], PathLine(places[line.a], places[line.b], edges)


def _other(line: Line3D, point_id: str) -> str:
    return line.b if line.a == point_id else line.a


def _unit(v: Vec) -> Vec:
    return times(v, 1 / norm(v))


def _arc(start: Vec, middle: Vec, end: Vec) -> TopoDS_Edge:
    return BRepBuilderAPI_MakeEdge(GC_MakeArcOfCircle(gp_Pnt(*start), gp_Pnt(*middle), gp_Pnt(*end)).Value()).Edge()
