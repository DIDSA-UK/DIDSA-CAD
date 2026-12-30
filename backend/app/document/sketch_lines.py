"""The lines of a Part's sketches, 2D and 3D, as points to draw (docs/3d-sketch-worker-briefs.md, brief G4): `assembly-mesh.glb` sends them
with `include_sketches=true`, so that a client can show a Part that has no Body yet."""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Iterable, Iterator

from fastapi import HTTPException
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
from OCC.Core.GCPnts import GCPnts_AbscissaPoint, GCPnts_TangentialDeflection
from OCC.Core.GeomAbs import GeomAbs_Line
from OCC.Core.TopAbs import TopAbs_EDGE
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Edge, topods

from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import _text_world_transform, rebuild_steps
from app.document.graph import build_feature_graph, used_up_sketch_ids
from app.document.models import Part, Sketch3DFeature, SketchFeature
from app.document.part_bodies import PartBodies
from app.document.projected_curves import sketch_edges
from app.document.sketch_3d import drawn_edges, solve_sketch
from app.sketch.models import TextEntity
from app.sketch.store import get_sketch_or_404
from app.sketch.text_geometry import text_to_shape
from app.sketch.text_path import placed_text

logger = logging.getLogger(__name__)

# A curve's points: how far it may turn from one to the next, and how far it may stand out from the straight line between them, as a part of
# its own length. The first gives a circle, of any size, about 40 points; the second keeps a long shallow arc from coming out straight.
_TURN = 0.16
_SAG = 0.001
_LEAST_SAG = 1e-6  # mm: OCCT refuses much less


@dataclass(frozen=True)
class SketchLines:
    """One sketch. `polylines`: each a list of points in the Part's own frame, in mm. No construction lines."""

    feature_id: str
    is_3d: bool
    hidden: bool  # saved hidden, or used up by a later Feature
    polylines: list[list[tuple[float, float, float]]]


def part_sketch_lines(
    part: Part, excluded: frozenset[str] = frozenset(), hidden: frozenset[str] = frozenset(), quick: bool = False
) -> list[SketchLines]:
    """Every sketch of `part` that has a line to draw, in the order of its history. `excluded` (rolled back) and `hidden` are those of
    `GET /parts/{id}/mesh`; the Part's saved hidden set counts too. A sketch is only used up when something came of what was made from it.
    `quick`: if the Part was never built, build only what the sketches stand on; what is made from them later is then taken to work.

    A sketch whose plane cannot be found any more is left out: there is no telling where it is. One that only no longer solves keeps the
    shape it had."""
    sketches = [f for f in part.features if isinstance(f, (SketchFeature, Sketch3DFeature)) and f.id not in excluded]
    depends_on = {node.id: node.depends_on for node in build_feature_graph(part)}
    standing_on_something = {feature.id for feature in sketches if depends_on[feature.id]}
    steps = {}
    if standing_on_something or used_up_sketch_ids(part, excluded):
        steps = rebuild_steps(part, excluded, standing_on_something if quick else None)
    nothing_came_of_it = {feature_id for feature_id, (before, after) in steps.items() if _same(before, after)}
    out_of_sight = hidden | part.hidden_feature_ids | used_up_sketch_ids(part, excluded | nothing_came_of_it)
    found = []
    for feature in sketches:
        bodies = steps[feature.id][0] if feature.id in steps else PartBodies()
        try:
            polylines = [_points(edge) for edge in drawn_sketch_edges(part, feature, bodies, excluded)]
        except (HTTPException, RuntimeError, ValueError, KeyError):  # RuntimeError: OCCT. One bad sketch must not take the whole model away.
            logger.warning("Sketch %s of Part %s has no lines to show", feature.id, part.id, exc_info=True)
            continue
        if polylines:
            found.append(SketchLines(feature.id, isinstance(feature, Sketch3DFeature), feature.id in out_of_sight, polylines))
    return found


def _same(before: PartBodies, after: PartBodies) -> bool:
    """A Feature that did something has put a new shape in the place of the old one, or taken one away."""
    return before.keys() == after.keys() and all(shape is before[body_id] for body_id, shape in after.items())


def drawn_sketch_edges(
    part: Part, feature: SketchFeature | Sketch3DFeature, bodies: PartBodies, excluded: frozenset[str]
) -> Iterable[TopoDS_Edge]:
    """What one sketch draws, in the Part's own frame. `bodies`: as they were when it was drawn."""
    if isinstance(feature, Sketch3DFeature):
        return drawn_edges(solve_sketch(part, feature, bodies, excluded))
    basis = resolve_sketch_basis(part, feature, bodies, excluded)
    return [*sketch_edges(part, feature, basis=basis).values(), *_text_edges(feature, basis)]


def _text_edges(feature: SketchFeature, basis) -> Iterator[TopoDS_Edge]:
    sketch = get_sketch_or_404(feature.sketch_id).expand_pattern_and_mirror_instances()
    for text in sketch.entities.values():
        if not isinstance(text, TextEntity) or text.construction:
            continue
        try:
            placed = placed_text(sketch, text)
            letters = text_to_shape(placed.style)
        except ValueError:  # a font this server does not have
            logger.warning("Text %s of sketch %s has no outlines", text.id, feature.id, exc_info=True)
            continue
        explorer = TopExp_Explorer(BRepBuilderAPI_Transform(letters, _text_world_transform(placed, basis), True).Shape(), TopAbs_EDGE)
        while explorer.More():
            yield topods.Edge(explorer.Current())
            explorer.Next()


def _points(edge: TopoDS_Edge) -> list[tuple[float, float, float]]:
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() == GeomAbs_Line:
        ends = (curve.Value(curve.FirstParameter()), curve.Value(curve.LastParameter()))
        return [(p.X(), p.Y(), p.Z()) for p in ends]
    sampler = GCPnts_TangentialDeflection(curve, _TURN, max(_SAG * GCPnts_AbscissaPoint.Length(curve), _LEAST_SAG), 3)
    return [(p.X(), p.Y(), p.Z()) for p in (sampler.Value(i) for i in range(1, sampler.NbPoints() + 1))]
