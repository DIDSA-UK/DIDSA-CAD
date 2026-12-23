"""`POST /document/parts/{id}/slicer-models`: bodies of a real assembly as models for the slicer, their places, fingerprints and refusals."""

import asyncio
import json
import math
import struct
import threading

import httpx
import numpy as np
import pytest
from fastapi.testclient import TestClient

from app.document import slicer_models, solid_mesher
from app.document.revision import current as current_revision
from app.main import app
from app.slicer import engine, models, router
from tests.slicer_support import KEY, FakeOrca, at

plain = TestClient(app, headers=KEY)


@pytest.fixture
def orca(tmp_path, monkeypatch):
    fake = FakeOrca(tmp_path / "orca")
    monkeypatch.setenv("ORCA_SLICER_DIR", str(fake.folder))
    router.reset()
    yield fake
    router.reset()


class Design:
    """One document session."""

    def __init__(self, session: str):
        self.http = TestClient(app, headers={**KEY, "X-Document-Session": session})
        self.session = session

    def post(self, address: str, body: dict, status: int = 201) -> dict:
        answer = self.http.post(address, json=body)
        assert answer.status_code == status, answer.text
        return answer.json()

    def part(self, name: str) -> str:
        return self.post("/document/parts", {"name": name})["id"]

    def sketch(self, part: str, corners: list) -> tuple[str, str]:
        made = self.post(f"/document/parts/{part}/features/sketch", {"plane": "XY"})
        address = f"/sketch/sketches/{made['sketch_id']}"
        points = [self.post(f"{address}/points", {"x": x, "y": y})["id"] for x, y in corners]
        for a, b in zip(points, points[1:] + points[:1]):
            self.post(f"{address}/lines", {"start_point_id": a, "end_point_id": b})
        return made["id"], points

    def box(self, part: str, x: float = 20, y: float = 10, z: float = 5, start: tuple = (0, 0)) -> dict:
        a, b = start
        sketch, _ = self.sketch(part, [(a, b), (a + x, b), (a + x, b + y), (a, b + y)])
        body = {"sketch_feature_id": sketch, "extrude_type": "boss", "start_distance": 0.0, "end_distance": z, "target_body_ids": []}
        return self.post(f"/document/parts/{part}/extrude-features", body)

    def gear(self, part: str) -> dict:
        body = {"plane": "XY", "gear_type": "boss", "is_internal": False, "module": 2, "tooth_count": 20, "face_width": 8, "bore_diameter": 8}
        return self.post(f"/document/parts/{part}/gear-features", body)

    def place(self, parent: str, child: str, name: str, move=(0.0, 0.0, 0.0), axis=(0.0, 0.0, 1.0), degrees: float = 0.0) -> None:
        transform = {"translation": list(move), "rotation_axis": list(axis), "rotation_angle_degrees": degrees}
        self.post(f"/document/parts/{parent}/occurrences", {"id": name, "external_ref": f"{child}.didsa", "resolved_part_id": child, "transform": transform})

    def send(self, part: str, bodies: list | None = None) -> list[dict]:
        answer = self.http.post(f"/document/parts/{part}/slicer-models", json={} if bodies is None else {"bodies": bodies})
        assert answer.status_code == 200, answer.text
        return answer.json()

    def refused(self, part: str, bodies, status: int = 422) -> dict:
        answer = self.http.post(f"/document/parts/{part}/slicer-models", json={"bodies": bodies})
        assert answer.status_code == status, answer.text
        return answer.json()["detail"]


@pytest.fixture
def design(orca, request):
    return Design(f"slicer-{request.node.name}")


def corners(model_id: str) -> np.ndarray:
    return np.concatenate([v.reshape(-1, 3) for v in models.moved(router.get_slicer()._models[model_id].path, np.eye(3, 4))])


def box_of(model: dict) -> list:
    v = corners(model["model_id"])
    return [*v.min(0), *v.max(0)]


def exported(design: Design, part: str) -> np.ndarray:
    data = design.http.get(f"/document/parts/{part}/export/assembly-stl").content
    return np.frombuffer(data[84:], models.TRIANGLE, struct.unpack_from("<I", data, 80)[0])["v"].reshape(-1, 3)


def assembly(design: Design) -> dict:
    """A root with a box of its own, a turned plate, and a gear in a sub-assembly that is moved, tipped up and patterned."""
    root, plate, middle, gear = (design.part(n) for n in ("Machine", "Plate", "Gearbox", "Gear"))
    own = design.box(root, 4, 4, 4)
    design.box(plate)
    design.gear(gear)
    design.place(root, plate, "plate", (50, 0, 7), degrees=30)
    design.place(middle, gear, "gear", (0, 0, 10))
    design.post(
        f"/document/parts/{middle}/component-patterns",
        {"source_occurrence_ids": ["gear"], "pattern_type": "linear", "direction": [1, 0, 0], "count": 3, "spacing": 60},
    )
    design.place(root, middle, "box", (0, 100, 0), (1, 0, 0), 90)
    return {"root": root, "plate": plate, "middle": middle, "gear": gear, "own": own}


# --- what is sent ---


def test_every_solid_of_an_assembly_where_the_design_puts_it(design):
    made = assembly(design)
    sent = design.send(made["root"])
    assert set(sent[0]) == {"occurrence_path", "body_id", "name", "matrix", "fingerprint", "model_id", "triangles", "size_mm", "closed"}
    assert [len(s["occurrence_path"]) for s in sent] == [0, 1, 2, 2, 2] and all(s["closed"] for s in sent)
    assert [s["name"] for s in sent] == ["Machine", "Plate", "Gear", "Gear", "Gear"]
    assert box_of(sent[0]) == pytest.approx([0, 0, 0, 4, 4, 4], abs=1e-5)
    c, s = math.cos(math.radians(30)), math.sin(math.radians(30))
    assert box_of(sent[1]) == pytest.approx([50 - 10 * s, 0, 7, 50 + 20 * c, 20 * s + 10 * c, 12], abs=1e-4)
    for i, gear in enumerate(sent[2:]):  # turned a quarter about X: its axis, which was Z, is -Y, and the 10 mm up is 10 mm towards -Y
        box = box_of(gear)
        assert (box[0] + box[3]) / 2 == pytest.approx(60 * i, abs=0.05) and box[3] - box[0] == pytest.approx(44, abs=0.6)
        assert [box[1], box[4]] == pytest.approx([82, 90], abs=1e-4)
    assert sent[0]["matrix"] == [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]
    assert sent[1]["matrix"] == pytest.approx([c, -s, 0, 50, s, c, 0, 0, 0, 0, 1, 7], abs=1e-9)
    fetched = plain.get(f"/slicer/models/{sent[1]['model_id']}").content  # what the app draws
    assert np.array_equal(np.frombuffer(fetched[84:], models.TRIANGLE)["v"].reshape(-1, 3), corners(sent[1]["model_id"]))
    everything = np.concatenate([corners(s["model_id"]) for s in sent])
    old = exported(design, made["root"])
    assert everything.min(0) == pytest.approx(old.min(0), abs=0.05) and everything.max(0) == pytest.approx(old.max(0), abs=0.05)
    assert len({s["fingerprint"] for s in sent[2:]}) == 1 and len({s["fingerprint"] for s in sent}) == 3
    assert len({s["model_id"] for s in sent}) == 5


def test_only_the_bodies_asked_for_in_that_order(design):
    made = assembly(design)
    every = [{k: s[k] for k in ("occurrence_path", "body_id")} for s in design.send(made["root"])]
    asked = [every[4], every[0], every[4]]
    sent = design.send(made["root"], asked)
    assert [{k: s[k] for k in ("occurrence_path", "body_id")} for s in sent] == asked
    assert design.send(made["root"], [{"body_id": every[0]["body_id"]}])[0]["name"] == "Machine"  # no path: the part's own


def test_a_hidden_body_and_a_part_with_two(design):
    part = design.part("Pair")
    design.box(part)
    second = design.box(part, start=(50, 0))
    design.http.patch(f"/document/parts/{part}/visibility", json={"hidden": True, "feature_ids": [second["id"]]}).raise_for_status()
    sent = design.send(part)  # hiding is only for the eye, as in every export
    assert [s["name"] for s in sent] == ["Pair 1", "Pair 2"] and [round(box_of(s)[0]) for s in sent] == [0, 50]


def test_what_cannot_be_sent(design):
    part = design.part("Mixed")
    solid = design.send(part) if design.box(part) else None
    sketch, points = design.sketch(part, [(50, 0), (60, 0), (60, 10), (50, 10)])
    surface = design.post(f"/document/parts/{part}/surface-features", {"sketch_feature_id": sketch, "start_distance": 0.0, "end_distance": 5.0})
    assert len(design.send(part)) == 1  # the surface is left out when everything is asked for
    body = {"occurrence_path": [], "body_id": solid[0]["body_id"]}
    named = next(b["body_id"] for b in design.http.get(f"/document/parts/{part}/mesh").json() if surface["id"] in b["body_id"])
    detail = design.refused(part, [body, {"occurrence_path": [], "body_id": named}])
    assert (detail["code"], detail["field"]) == ("not_solid", "bodies[1]")
    for wrong in ({**body, "body_id": "nobody"}, {**body, "occurrence_path": ["nowhere"]}):
        detail = design.refused(part, [wrong])
        assert (detail["code"], detail["field"]) == ("unknown_body", "bodies[0]")
    for wrong in ([], "all", [3], [{"occurrence_path": "x", "body_id": "y"}], [{"occurrence_path": []}]):
        assert design.refused(part, wrong)["code"] == "bad_request"
    assert design.refused(part, [body] * 201, 413)["code"] == "too_large"
    assert design.refused(design.part("Empty"), None)["code"] == "not_solid"
    assert design.http.post("/document/parts/none/slicer-models", json={}).status_code == 404


def test_without_a_slicer(monkeypatch):
    monkeypatch.setenv("ORCA_SLICER_DIR", "")
    answer = plain.post("/document/parts/x/slicer-models", json={})
    assert answer.status_code == 503 and answer.json()["detail"]["code"] == "not_installed"


def test_two_documents_in_two_sessions(orca):
    one, two = Design("slicer-one"), Design("slicer-two")
    a, b = one.part("A"), two.part("B")
    one.box(a, 20)
    two.box(b, 30)
    assert one.send(a)[0]["size_mm"] == [20, 10, 5] and two.send(b)[0]["size_mm"] == [30, 10, 5]
    assert one.http.post(f"/document/parts/{b}/slicer-models", json={}).status_code == 404


# --- fingerprints ---


def test_only_the_fingerprints_makes_no_models(design):
    made = assembly(design)
    before = design.send(made["root"])
    held = set(router.get_slicer()._models)
    only = design.post(f"/document/parts/{made['root']}/slicer-models", {"fingerprints_only": True}, 200)
    assert only == [{k: one[k] for k in ("occurrence_path", "body_id", "name", "matrix", "fingerprint")} for one in before]
    assert set(router.get_slicer()._models) == held
    gone = design.http.post(f"/document/parts/{made['root']}/slicer-models", json={"fingerprints_only": True, "bodies": [{"body_id": "gone"}]})
    assert (gone.status_code, gone.json()["detail"]["code"]) == (422, "unknown_body")


def test_a_fingerprint_follows_the_shape_and_nothing_else(design):
    made = assembly(design)
    before = [s["fingerprint"] for s in design.send(made["root"])]

    moved = {"transform": {"translation": [5, 6, 7], "rotation_axis": [0, 1, 0], "rotation_angle_degrees": 12}}
    design.http.patch(f"/document/parts/{made['root']}/occurrences/plate", json=moved).raise_for_status()
    assert [s["fingerprint"] for s in design.send(made["root"])] == before

    design.http.patch(f"/document/parts/{made['root']}/extrude-features/{made['own']['id']}", json={"end_distance": 4.01}).raise_for_status()
    after = [s["fingerprint"] for s in design.send(made["root"])]
    assert after[0] != before[0] and after[1:] == before[1:]

    # A restart: all that is left is the saved file, opened in a session that has seen nothing.
    for part, wanted in ((made["gear"], before[2]), (made["plate"], before[1])):
        saved = design.http.get("/document/export/native", params={"part_id": part}).json()
        again = Design(f"{design.session}-{part}")
        again.post("/document/import/native", saved, 200)
        assert again.send(part)[0]["fingerprint"] == wanted


def test_shapes_that_differ_a_little():
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakeCylinder, BRepPrimAPI_MakeSphere
    from OCC.Core.gp import gp_Pnt

    prints = [
        solid_mesher.fingerprint(s.Shape())
        for s in (BRepPrimAPI_MakeSphere(5), BRepPrimAPI_MakeSphere(5.001), BRepPrimAPI_MakeCylinder(5, 10), BRepPrimAPI_MakeBox(5, 5, 5), BRepPrimAPI_MakeBox(5, 5, 5.001))
    ]
    assert len(set(prints)) == 5
    assert solid_mesher.fingerprint(BRepPrimAPI_MakeBox(gp_Pnt(3.3, 4.1, -7.7), 5, 5, 5).Shape()) == prints[3]  # shifted, not changed


def test_an_edge_that_bulges_the_other_way():
    """The same ends, middle, volume and surface as before."""
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakeWire
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
    from OCC.Core.Geom import Geom_BezierCurve
    from OCC.Core.gp import gp_Pnt, gp_Vec
    from OCC.Core.TColgp import TColgp_Array1OfPnt

    def bulging(out: float):
        poles = TColgp_Array1OfPnt(1, 4)
        for i, (x, y) in enumerate([(40, 0), (40 + out, 10), (40 - out, 20), (40, 30)], 1):
            poles.SetValue(i, gp_Pnt(x, y, 0))
        wire = BRepBuilderAPI_MakeWire(BRepBuilderAPI_MakeEdge(Geom_BezierCurve(poles)).Edge())
        corners = [gp_Pnt(40, 30, 0), gp_Pnt(0, 30, 0), gp_Pnt(0, 0, 0), gp_Pnt(40, 0, 0)]
        for a, b in zip(corners, corners[1:]):
            wire.Add(BRepBuilderAPI_MakeEdge(a, b).Edge())
        return BRepPrimAPI_MakePrism(BRepBuilderAPI_MakeFace(wire.Wire()).Face(), gp_Vec(0, 0, 5)).Shape()

    assert solid_mesher.fingerprint(bulging(12)) != solid_mesher.fingerprint(bulging(-12))
    assert solid_mesher.fingerprint(bulging(12)) == solid_mesher.fingerprint(bulging(12))


# --- the mesh ---


def test_loose_surfaces_beside_a_solid_are_left_out(tmp_path):
    from OCC.Core.BRep import BRep_Builder
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeFace
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox
    from OCC.Core.gp import gp_Dir, gp_Pln, gp_Pnt
    from OCC.Core.TopAbs import TopAbs_SHELL
    from OCC.Core.TopExp import TopExp_Explorer
    from OCC.Core.TopoDS import TopoDS_Compound

    both, builder, cube = TopoDS_Compound(), BRep_Builder(), BRepPrimAPI_MakeBox(10, 10, 10).Shape()
    builder.MakeCompound(both)
    builder.Add(both, cube)
    builder.Add(both, BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(30, 0, 0), gp_Dir(0, 0, 1)), 0, 5, 0, 5).Face())
    only = solid_mesher.only_solids(both)
    assert len(solid_mesher.mesh(both, tmp_path / "a.stl")) == 14 and len(solid_mesher.mesh(only, tmp_path / "b.stl")) == 12
    assert solid_mesher.fingerprint(only) == solid_mesher.fingerprint(cube)

    shell = TopExp_Explorer(BRepPrimAPI_MakeBox(gp_Pnt(50, 0, 0), 10, 10, 10).Shape(), TopAbs_SHELL).Current()
    builder.Add(both, shell)  # closed, though the file does not call it a solid
    assert len(solid_mesher.mesh(solid_mesher.only_solids(both), tmp_path / "c.stl")) == 24


def test_the_mesh_is_fine_enough(tmp_path):
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeCylinder, BRepPrimAPI_MakeSphere

    ball = solid_mesher.mesh(BRepPrimAPI_MakeSphere(30).Shape(), tmp_path / "a.stl")
    middles = (ball + np.roll(ball, -1, axis=1)) / 2
    assert 30 - np.linalg.norm(middles, axis=2).min() < 0.012 and 30 - np.linalg.norm(ball.mean(1), axis=1).min() < 0.02
    rod = solid_mesher.mesh(BRepPrimAPI_MakeCylinder(1, 5).Shape(), tmp_path / "b.stl")
    middles = (rod + np.roll(rod, -1, axis=1)) / 2
    on_side = np.ptp(rod[..., 2], axis=1) > 1
    assert 1 - np.linalg.norm(middles[on_side][..., :2], axis=2).min() < 0.012
    assert solid_mesher.deflection(20) == 0.01 and solid_mesher.deflection(120) == 0.02 and solid_mesher.deflection(900) == 0.03


def test_the_3d_view_and_the_revision_are_left_alone(design):
    part = design.part("Gear")
    design.gear(part)
    before = design.http.get(f"/document/parts/{part}/mesh").json()
    revision = current_revision(design.session)
    sent = design.send(part)[0]
    after = design.http.get(f"/document/parts/{part}/mesh").json()
    assert before == after and current_revision(design.session) == revision
    assert sent["triangles"] > 2 * len(before[0]["mesh"]["triangle_indices"]) / 3


def test_cad_work_goes_on_beside_it(design, monkeypatch):
    part = design.part("Box")
    design.box(part)
    started, go_on = threading.Event(), threading.Event()
    real = engine.supervise

    def slow(*args, **more):
        started.set()
        assert go_on.wait(30)
        return real(*args, **more)

    monkeypatch.setattr(engine, "supervise", slow)

    async def both() -> tuple:
        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url="http://test", headers={**KEY, "X-Document-Session": design.session}) as http:
            sending = asyncio.create_task(http.post(f"/document/parts/{part}/slicer-models", json={}))
            await asyncio.to_thread(started.wait, 30)
            edit = await asyncio.wait_for(http.post("/document/parts", json={"name": "Another"}), 20)
            busy = not sending.done()
            go_on.set()
            return edit.status_code, busy, (await sending).status_code

    assert asyncio.run(both()) == (201, True, 200)


def test_a_mesher_that_fails_or_takes_too_long(design, monkeypatch):
    part = design.part("Box")
    design.box(part)
    with monkeypatch.context() as patch:
        patch.setattr(slicer_models, "_matrix", lambda transform: [1.0])
        answer = design.http.post(f"/document/parts/{part}/slicer-models", json={})
    assert answer.status_code == 422 and answer.json()["detail"]["code"] == "slicer_failed"
    monkeypatch.setattr(router.get_slicer(), "quick_limit", 0.05)
    answer = design.http.post(f"/document/parts/{part}/slicer-models", json={})
    assert answer.json()["detail"]["code"] == "timed_out"
    monkeypatch.setattr(router.get_slicer(), "quick_limit", 60)
    monkeypatch.setattr(router.get_slicer(), "memory_limit", 1_000_000)
    answer = design.http.post(f"/document/parts/{part}/slicer-models", json={})
    assert answer.json()["detail"]["code"] == "too_large"
    slicer = router.get_slicer()
    assert not list(slicer.root.glob("scratch-*")) and not slicer._models


def test_too_much_detail(design, monkeypatch, tmp_path):
    part = design.part("Box")
    design.box(part)
    monkeypatch.setattr(slicer_models.jobs, "MAX_MODEL_BYTES", 600)
    answer = design.http.post(f"/document/parts/{part}/slicer-models", json={})
    assert answer.status_code == 413 and answer.json()["detail"]["code"] == "too_large"


def test_sent_arranged_and_sliced(design):
    """All the way, with the stand-in: `test_slicer_orca.py` does it for real."""
    made = assembly(design)
    sent = design.send(made["root"])
    printer = next(p["id"] for p in plain.get("/slicer/printers").json() if p["name"] == "Square 0.4")
    items = [{"model_id": s["model_id"], "matrix": at(0, 0)} for s in (sent[0], sent[1])]
    places = plain.post("/slicer/arrange", json={"printer": printer, "gap_mm": 1, "items": items}).json()["items"]
    filament = next(f["id"] for f in plain.get(f"/slicer/printers/{printer}/filaments").json() if f["name"].startswith("Plastic"))
    quality = plain.get(f"/slicer/printers/{printer}").json()["default_quality"]
    body = {"printer": printer, "filament": filament, "quality": quality, "settings": {}}
    body["items"] = [{"model_id": i["model_id"], "matrix": p["matrix"]} for i, p in zip(items, places)]
    answer = plain.post("/slicer/jobs", json=body)
    assert answer.status_code == 200, json.dumps(answer.json())
