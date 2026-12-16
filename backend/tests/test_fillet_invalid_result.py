"""A Fillet whose blends run into each other is refused, not kept as an invalid solid.

The owner's file (bug report of 2026-12-16, "when fillet 8.5 bad geometry"): a 189 x 123 x 10 plate with a 25 mm boss whose outline has
a sharp (about 37 degree) corner; all 20 of the boss's root and upright edges filleted. Every edge fillets alone at 8.5, and r=9 is
refused (`IsDone() == False`), but at r=8.5 and 8.6 `BRepFilletAPI_MakeFillet` said done and returned an invalid solid about 10 cm3
too big, which the client drew as broken geometry. `app.document.fillet.opened_a_closed_body` now refuses it as `fillet_failed`, like
r=9 (the result has 3 free edges: its shell is open). The body is built here straight from OCCT (the same outline and heights), so the test needs no file and no origin conversion.
"""

import pytest
from fastapi import HTTPException
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Fuse
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakePolygon, BRepBuilderAPI_MakeFace
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakePrism
from OCC.Core.ShapeUpgrade import ShapeUpgrade_UnifySameDomain
from OCC.Core.TopAbs import TopAbs_EDGE
from OCC.Core.TopExp import topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape
from OCC.Core.BRep import BRep_Tool
from OCC.Core.TopoDS import topods
from OCC.Core.gp import gp_Pnt, gp_Vec

from app.document.chamfer import resolve_chamfer_from_bodies
from app.document.fillet import opened_a_closed_body, resolve_fillet_from_bodies
from app.document.models import ChamferFeature, FilletFeature, SubShapeRef, SubShapeType

# The boss outline in world (x, z), from the owner's file, in order round the loop.
_OUTLINE = [
    (-79.1137, 31.5255),
    (-53.0692, 19.0682),
    (-8.0597, 37.8471),
    (67.5424, 10.1435),
    (67.5424, -18.8616),
    (10.5190, -18.8616),
    (10.5190, -43.0326),
    (-19.8591, -43.0326),
    (-19.8591, -18.8616),
    (-53.0692, -18.8616),
]
_BODY = "body"


def _bracket():
    plate = BRepPrimAPI_MakeBox(gp_Pnt(-94.5821, 0.0, -61.6634), 2 * 94.5821, 10.0, 2 * 61.6634).Shape()
    polygon = BRepBuilderAPI_MakePolygon()
    for x, z in _OUTLINE:
        polygon.Add(gp_Pnt(x, 10.0, z))
    polygon.Close()
    boss = BRepPrimAPI_MakePrism(BRepBuilderAPI_MakeFace(polygon.Wire()).Face(), gp_Vec(0.0, 25.0, 0.0)).Shape()
    unify = ShapeUpgrade_UnifySameDomain(BRepAlgoAPI_Fuse(plate, boss).Shape())
    unify.Build()
    return unify.Shape()


def _edge_midpoint(edge):
    curve, first, last = BRep_Tool.Curve(topods.Edge(edge))
    p = curve.Value((first + last) / 2)
    return p.X(), p.Y(), p.Z()


def _boss_edge_refs(shape) -> list[SubShapeRef]:
    """The 20 edges the owner picked: the boss's 10 root edges (y = 10) and its 10 uprights."""
    wanted = [((ax + bx) / 2, 10.0, (az + bz) / 2) for (ax, az), (bx, bz) in zip(_OUTLINE, _OUTLINE[1:] + _OUTLINE[:1])]
    wanted += [(x, 22.5, z) for x, z in _OUTLINE]
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_EDGE, edges)
    refs = []
    for target in wanted:
        hits = [
            i - 1
            for i in range(1, edges.Size() + 1)
            if sum((a - b) ** 2 for a, b in zip(_edge_midpoint(edges.FindKey(i)), target)) < 1e-4
        ]
        assert len(hits) == 1, target
        refs.append(SubShapeRef(body_id=_BODY, shape_type=SubShapeType.EDGE, index=hits[0]))
    return refs


@pytest.fixture(scope="module")
def bracket():
    shape = _bracket()
    assert BRepCheck_Analyzer(shape).IsValid()
    return shape, _boss_edge_refs(shape)


def test_a_radius_that_fits_still_fillets(bracket):
    shape, refs = bracket
    body_id, result = resolve_fillet_from_bodies({_BODY: shape}, FilletFeature(id="f", edge_refs=refs, radius=8.0))
    assert body_id == _BODY
    assert BRepCheck_Analyzer(result).IsValid()


@pytest.mark.parametrize("radius", [8.5, 8.6])
def test_blends_that_run_into_each_other_are_refused_as_fillet_failed(bracket, radius):
    shape, refs = bracket
    with pytest.raises(HTTPException) as caught:
        resolve_fillet_from_bodies({_BODY: shape}, FilletFeature(id="f", edge_refs=refs, radius=radius))
    assert caught.value.status_code == 422
    assert caught.value.detail == {"type": "fillet_failed", "body_id": _BODY}


def test_a_chamfer_that_fits_still_chamfers(bracket):
    shape, refs = bracket
    _body_id, result = resolve_chamfer_from_bodies({_BODY: shape}, ChamferFeature(id="c", edge_refs=refs, distance=2.0))
    assert BRepCheck_Analyzer(result).IsValid()


def test_a_body_that_was_already_open_is_not_judged(bracket, monkeypatch):
    """Some imported files are open to begin with and fillet today: an open result from an open body is kept."""
    shape, _refs = bracket
    monkeypatch.setattr("app.document.fillet._has_free_edges", lambda _shape: True)
    assert not opened_a_closed_body(shape, shape)


def test_a_filleted_cylinder_is_not_mistaken_for_an_open_shell():
    """A cylinder's seam edge bounds one face twice: it must not read as a free edge, or every round part's fillet would be refused."""
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeCylinder

    cylinder = BRepPrimAPI_MakeCylinder(10.0, 20.0).Shape()
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(cylinder, TopAbs_EDGE, edges)
    circles = [i - 1 for i in range(1, edges.Size() + 1) if abs(_edge_midpoint(edges.FindKey(i))[2] - 20.0) < 1e-6]
    refs = [SubShapeRef(body_id=_BODY, shape_type=SubShapeType.EDGE, index=i) for i in circles]
    _body_id, result = resolve_fillet_from_bodies({_BODY: cylinder}, FilletFeature(id="f", edge_refs=refs, radius=2.0))
    assert BRepCheck_Analyzer(result).IsValid()


def test_a_result_that_lost_its_solid_is_refused(bracket):
    """A loose compound of faces has no shell for the free-edge check to load: losing the solid is refused on its own."""
    from OCC.Core.BRep import BRep_Builder
    from OCC.Core.TopAbs import TopAbs_FACE
    from OCC.Core.TopExp import TopExp_Explorer
    from OCC.Core.TopoDS import TopoDS_Compound

    shape, _refs = bracket
    loose = TopoDS_Compound()
    builder = BRep_Builder()
    builder.MakeCompound(loose)
    explorer = TopExp_Explorer(shape, TopAbs_FACE)
    while explorer.More():
        builder.Add(loose, explorer.Current())
        explorer.Next()
    assert opened_a_closed_body(shape, loose)

