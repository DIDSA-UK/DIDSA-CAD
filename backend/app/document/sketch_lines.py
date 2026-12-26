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
from app.document.extrude import _text_world_transform, bodies_before_each
from app.document.graph import build_feature_graph, used_up_sketch_ids
from app.document.models import Part, Sketch3DFeature, SketchFeature
from app.document.part_bodies import PartBodies
from app.document.projected_curves import sketch_edges
from app.document.sketch_3d import drawn_edges, solve_sketch
from app.document.subshape_identity import bodies_before_feature
from app.sketch.models import TextEntity
from app.sketch.store import get_sketch_or_404
from app.sketch.text_geometry import text_to_shape

logger = logging.getLogger(__name__)

# A curve's points: how far it may turn from one to the next, and how far it may stand out from the straight line between them, as a part of
# its own length. The first gives a circle, of any size, about 40 points; the second keeps a long shallow arc from coming out straight.
_TURN = 0.16
_SAG = 0.001


@dataclass(frozen=True)
class SketchLines:
    """One sketch. `polylines`: each a list of points in the Part's own frame, in mm. No construction lines."""

    feature_id: str
    is_3d: bool
    hidden: bool  # saved hidden, or used up by a later Feature
    polylines: list[list[tuple[float, float, float]]]


def part_sketch_lines(
    part: Part, has_body: bool, excluded: frozenset[str] = frozenset(), hidden: frozenset[str] = frozenset(), whole_part: bool = True
) -> list[SketchLines]:
    """Every sketch of `part` that has a line to draw, in the order of its history. `excluded` (rolled back) and `hidden` are those of
    `GET /parts/{id}/mesh`; the Part's saved hidden set counts too. A sketch is only used up when the Part `has_body`: when nothing came of
    what was made from it, it is all there is to see. `whole_part`: the Part's Bodies are wanted anyway, so get them from the cache.

    A sketch whose plane cannot be found any more is left out: there is no telling where it is. One that only no longer solves keeps the
    shape it had."""
    out_of_sight = hidden | part.hidden_feature_ids | (used_up_sketch_ids(part, excluded) if has_body else frozenset())
    sketches = [f for f in part.features if isinstance(f, (SketchFeature, Sketch3DFeature)) and f.id not in excluded]
    depends_on = {node.id: node.depends_on for node in build_feature_graph(part)}
    standing_on_something = {feature.id for feature in sketches if depends_on[feature.id]}
    cached = whole_part and not excluded
    before = bodies_before_each(part, standing_on_something, excluded) if standing_on_something and not cached else {}
    found = []
    for feature in sketches:
        try:
            if cached and feature.id in standing_on_something:
                before[feature.id] = _bodies_before(part, feature.id)
            polylines = [_points(edge) for edge in _edges(part, feature, before.get(feature.id, PartBodies()), excluded)]
        except (HTTPException, RuntimeError, ValueError, KeyError):  # RuntimeError: OCCT. One bad sketch must not take the whole model away.
            logger.warning("Sketch %s of Part %s has no lines to show", feature.id, part.id, exc_info=True)
            continue
        if polylines:
            found.append(SketchLines(feature.id, isinstance(feature, Sketch3DFeature), feature.id in out_of_sight, polylines))
    return found


def _bodies_before(part: Part, feature_id: str) -> PartBodies:
    try:
        return bodies_before_feature(part, feature_id)
    except HTTPException:  # what comes before it cannot be built
        return PartBodies()


def _edges(part: Part, feature: SketchFeature | Sketch3DFeature, bodies: PartBodies, excluded: frozenset[str]) -> Iterable[TopoDS_Edge]:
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
            letters = text_to_shape(text.content, text.font, text.size)
        except ValueError:  # a font this server does not have
            logger.warning("Text %s of sketch %s has no outlines", text.id, feature.id, exc_info=True)
            continue
        explorer = TopExp_Explorer(BRepBuilderAPI_Transform(letters, _text_world_transform(text, sketch, basis), True).Shape(), TopAbs_EDGE)
        while explorer.More():
            yield topods.Edge(explorer.Current())
            explorer.Next()


def _points(edge: TopoDS_Edge) -> list[tuple[float, float, float]]:
    curve = BRepAdaptor_Curve(edge)
    if curve.GetType() == GeomAbs_Line:
        ends = (curve.Value(curve.FirstParameter()), curve.Value(curve.LastParameter()))
        return [(p.X(), p.Y(), p.Z()) for p in ends]
    sampler = GCPnts_TangentialDeflection(curve, _TURN, _SAG * GCPnts_AbscissaPoint.Length(curve), 3)
    return [(p.X(), p.Y(), p.Z()) for p in (sampler.Value(i) for i in range(1, sampler.NbPoints() + 1))]
