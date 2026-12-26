"""The lines of a Part's sketches, 2D and 3D, as points to draw (docs/3d-sketch-worker-briefs.md, brief G4): `assembly-mesh.glb` sends them
with `include_sketches=true`, so that a client can show a Part that has no Body yet."""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Iterable, Iterator

from fastapi import HTTPException
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
from OCC.Core.GCPnts import GCPnts_TangentialDeflection
from OCC.Core.GeomAbs import GeomAbs_Line
from OCC.Core.TopAbs import TopAbs_EDGE
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Edge, topods

from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import _text_world_transform, compute_part_bodies
from app.document.graph import build_feature_graph, topological_order, used_up_sketch_ids
from app.document.models import Part, Sketch3DFeature, SketchFeature
from app.document.part_bodies import PartBodies
from app.document.projected_curves import sketch_edges
from app.document.sketch_3d import drawn_edges, solve_sketch
from app.document.subshape_identity import bodies_before_feature
from app.sketch.models import TextEntity
from app.sketch.store import get_sketch_or_404
from app.sketch.text_geometry import text_to_shape

logger = logging.getLogger(__name__)

# How far a curve may turn between two of its points: about 40 points for a circle, of any size.
_TURN = 0.16
_NO_SAG_LIMIT = 1e9


@dataclass(frozen=True)
class SketchLines:
    """One sketch. `polylines`: each a list of points in the Part's own frame, in mm. No construction lines."""

    feature_id: str
    is_3d: bool
    hidden: bool  # saved hidden, or used up by a later Feature
    polylines: list[list[tuple[float, float, float]]]


def part_sketch_lines(part: Part, excluded: frozenset[str] = frozenset(), hidden: frozenset[str] = frozenset()) -> list[SketchLines]:
    """Every sketch of `part` that has a line to draw, in the order of its history. `excluded` (rolled back) and `hidden` are those of
    `GET /parts/{id}/mesh`; the Part's saved hidden set counts too. A sketch whose plane cannot be found any more is left out: there is no
    telling where it is. One that only no longer solves keeps the shape it had."""
    out_of_sight = hidden | part.hidden_feature_ids | used_up_sketch_ids(part, excluded)
    found = []
    for feature in part.features:
        if feature.id in excluded or not isinstance(feature, (SketchFeature, Sketch3DFeature)):
            continue
        try:
            edges = _edges(part, feature, excluded)
            polylines = [points for edge in edges if len(points := _points(edge)) > 1]
        except (HTTPException, RuntimeError):  # RuntimeError: OCCT
            logger.warning("Sketch %s of Part %s has no lines to show", feature.id, part.id, exc_info=True)
            continue
        if polylines:
            found.append(SketchLines(feature.id, isinstance(feature, Sketch3DFeature), feature.id in out_of_sight, polylines))
    return found


def _edges(part: Part, feature: SketchFeature | Sketch3DFeature, excluded: frozenset[str]) -> Iterable[TopoDS_Edge]:
    bodies = _bodies_before(part, feature.id, excluded)
    if isinstance(feature, Sketch3DFeature):
        return drawn_edges(solve_sketch(part, feature, bodies, excluded))
    basis = resolve_sketch_basis(part, feature, bodies, excluded)
    return [*sketch_edges(part, feature, basis=basis).values(), *_text_edges(feature, basis)]


def _bodies_before(part: Part, feature_id: str, excluded: frozenset[str]) -> PartBodies:
    """What the sketch stands on. Nothing is built for one that stands on nothing, nor when what comes before it cannot be built."""
    graph = build_feature_graph(part)
    if not next(node for node in graph if node.id == feature_id).depends_on:
        return PartBodies()
    try:
        if not excluded:
            return bodies_before_feature(part, feature_id)
        order = topological_order(graph)
        return compute_part_bodies(part, excluded | frozenset(order[order.index(feature_id) :]))
    except HTTPException:
        return PartBodies()


def _text_edges(feature: SketchFeature, basis) -> Iterator[TopoDS_Edge]:
    sketch = get_sketch_or_404(feature.sketch_id).expand_pattern_and_mirror_instances()
    for entity in sketch.entities.values():
        if isinstance(entity, TextEntity) and not entity.construction:
            letters = text_to_shape(entity.content, entity.font, entity.size)
            placed = BRepBuilderAPI_Transform(letters, _text_world_transform(entity, sketch, basis), True).Shape()
            explorer = TopExp_Explorer(placed, TopAbs_EDGE)
            while explorer.More():
                yield topods.Edge(explorer.Current())
                explorer.Next()


def _points(edge: TopoDS_Edge) -> list[tuple[float, float, float]]:
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() == GeomAbs_Line:
        ends = (curve.Value(curve.FirstParameter()), curve.Value(curve.LastParameter()))
        return [(p.X(), p.Y(), p.Z()) for p in ends]
    sampler = GCPnts_TangentialDeflection(curve, _TURN, _NO_SAG_LIMIT)
    return [(p.X(), p.Y(), p.Z()) for p in (sampler.Value(i) for i in range(1, sampler.NbPoints() + 1))]
