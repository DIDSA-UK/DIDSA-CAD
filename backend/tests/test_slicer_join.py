"""Several solids as one object: `app.document.solid_joiner` on solids that are apart, touch, overlap and lie in one another, and `/slicer/join`.
What Orca makes of them is in test_slicer_orca.py; what the offline slicer does, in client/test/live/offline_engine_live_test.dart, which slices
the files of `tests/data/slicer/joined`, made and checked here."""

import json
import math
from collections import Counter
from pathlib import Path

import numpy as np
import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeSphere
from OCC.Core.gp import gp_Pnt
from OCC.Core.GProp import GProp_GProps

from app.document import solid_joiner, solid_mesher
from app.main import app
from app.slicer import engine, files, router
from tests import cad_files as cad
from tests.cad_files import box
from tests.slicer_support import KEY, wait_for
from tests.test_slicer_files import about, didsa, finished, read
from tests.test_slicer_from_design import Design, corners

http = TestClient(app, headers=KEY)


def rod(r: float, high: float, x: float = 0, y: float = 0, z: float = 0):
    return cad.placed(cad.cylinder(r, high), (x, y, z), copy=True)


def ball(r: float, z: float):
    return BRepPrimAPI_MakeSphere(gp_Pnt(0, 0, z), r).Shape()


def cut(a, b):
    return BRepAlgoAPI_Cut(a, b).Shape()


def drilled(r: float, high: float = 12):
    return cut(box(30, 30, high, at=(-15, -15, 0)), rod(r, 40, z=-1))


def volume(shape) -> float:
    g = GProp_GProps()
    brepgprop.VolumeProperties(shape, g)
    return g.Mass()


# Solids, the volume of them all together, and how many pieces that is.
SHAPES = {
    "apart": ([box(15, 20, 10, at=(-20, -10, 0)), box(15, 20, 10, at=(0, -10, 0))], 6000, 2),
    "a face": ([box(15, 20, 10, at=(-15, -10, 0)), box(15, 10, 8, at=(0, -5, 0))], 4200, 1),
    "a face, a millionth apart": ([box(15, 20, 10, at=(-15, -10, 0)), box(15, 10, 8, at=(1e-6, -5, 0))], 4200, 1),
    "on top": ([box(30, 30, 6, at=(-15, -15, 0)), box(10, 10, 6, at=(-5, -5, 6))], 6000, 1),
    "an upright edge": ([box(15, 15, 10, at=(-15, -15, 0)), box(15, 15, 10)], 4500, 2),
    "an edge on a base": ([box(15, 15, 10, at=(-15, -15, 0)), box(15, 15, 10), box(30, 30, 2, at=(-15, -15, -2))], 6300, 1),
    "overlapping": ([box(20, 20, 10, at=(-15, -10, 0)), box(20, 20, 10, at=(-5, -10, 0)), box(20, 20, 10, at=(-10, -5, 0))], 7000, 1),
    "one inside": ([box(30, 30, 12, at=(-15, -15, 0)), box(10, 10, 6, at=(-5, -5, 3))], 10800, 1),
    "the same twice": ([box(30, 30, 12, at=(-15, -15, 0))] * 2, 10800, 1),
    "pin, no room": ([drilled(5), rod(5, 18)], 10800 + math.pi * 25 * 6, 1),
    "pin, too thick": ([drilled(5), rod(5.05, 18)], 10800 + math.pi * 5.05**2 * 6, 1),
    "pin, 0.2 of room": ([drilled(5), rod(4.9, 18)], 10800 - math.pi * 25 * 12 + math.pi * 4.9**2 * 18, 2),
    "ball, no room": ([cut(box(30, 30, 16, at=(-15, -15, 0)), ball(8, 12)), ball(8, 12)], 14400 + math.pi * 16 * (8 - 4 / 3), 1),
    "ball, 0.2 of room": ([cut(box(30, 30, 16, at=(-15, -15, 0)), ball(8, 12)), ball(7.8, 12)], None, 2),
    "two rods side by side": ([rod(7, 6, x=-7), rod(6, 6, x=6)], math.pi * 85 * 6, 2),
}


def mesh_volume(v: np.ndarray) -> float:
    return float(np.einsum("ij,ij->i", np.cross(v[:, 0], v[:, 1]), v[:, 2]).sum() / 6)


def edges(v: np.ndarray) -> Counter:
    """How often each edge is there, each way round."""
    _, at = np.unique(v.reshape(-1, 3).astype("<f4"), axis=0, return_inverse=True)
    at = np.asarray(at).reshape(-1, 3)
    return Counter((int(a), int(b)) for a, b in np.stack([at, np.roll(at, -1, axis=1)], -1).reshape(-1, 2) if a != b)


@pytest.mark.parametrize("name", SHAPES)
def test_joined_they_have_the_volume_of_all_and_no_more(tmp_path, name):
    solids, true, pieces = SHAPES[name]
    joined, found = solid_joiner.join(solids, tmp_path / "own.stl")
    assert found == pieces
    assert mesh_volume(joined) == pytest.approx(true or sum(map(volume, solids)), rel=0.002)
    # Every edge between two triangles, once each way: nothing for a slicer to guess at, nor any wall left inside.
    counted = edges(joined)
    assert set(counted.values()) == {1} and all((b, a) in counted for a, b in counted)


def test_joined_when_tipped_and_turned(tmp_path):
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
    from OCC.Core.gp import gp_Ax1, gp_Dir, gp_Trsf

    tip = gp_Trsf()
    tip.SetRotation(gp_Ax1(gp_Pnt(0, 0, 0), gp_Dir(1, 0.3, 0.2)), 0.6)
    for name in ("a face", "an edge on a base", "overlapping", "pin, no room", "pin, 0.2 of room"):
        solids, true, pieces = SHAPES[name]
        joined, found = solid_joiner.join([BRepBuilderAPI_Transform(s, tip, True).Shape() for s in solids], tmp_path / "own.stl")
        assert found == pieces and mesh_volume(joined) == pytest.approx(true, rel=0.002), name


def test_many_at_once(tmp_path):
    """Two plates with pins through both."""
    plates = []
    for z in (0, 15):
        plate = box(72, 72, 5, at=(0, 0, z))
        for i in range(36):
            plate = cut(plate, rod(2.5, 9, 6 + 12 * (i % 6), 6 + 12 * (i // 6), z - 2))
        plates.append(plate)
    pins = [rod(2.5, 20, 6 + 12 * (i % 6), 6 + 12 * (i // 6)) for i in range(36)]
    joined, pieces = solid_joiner.join([*plates, *pins], tmp_path / "own.stl")
    assert pieces == 1 and mesh_volume(joined) == pytest.approx(2 * 72 * 72 * 5 + 36 * math.pi * 6.25 * 10, rel=0.002)


def test_a_wrong_union_is_noticed(tmp_path):
    def mesh(shape) -> np.ndarray:
        return solid_mesher.mesh(shape, tmp_path / "own.stl")

    block, pin = SHAPES["pin, 0.2 of room"][0]
    parts = [mesh(block), mesh(pin)]
    assert solid_joiner.same_inside(parts, np.concatenate(parts))
    assert not solid_joiner.same_inside(parts, np.concatenate([parts[0], mesh(rod(5, 18))]))  # the room is gone
    assert not solid_joiner.same_inside(parts, np.concatenate([parts[0], mesh(rod(4.7, 18))]))
    assert not solid_joiner.same_inside(parts, parts[0])
    a, b, c = (mesh(s) for s in SHAPES["overlapping"][0])
    assert not solid_joiner.same_inside([a, b, c], np.concatenate([a, b, c]))  # hollow where two overlap
    small = [mesh(box(100, 100, 5)), *(mesh(rod(2, 10, 10 + 20 * i, 50)) for i in range(5))]
    whole = solid_mesher.only_solids(solid_joiner.fuse([box(100, 100, 5), *(rod(2, 10, 10 + 20 * i, 50) for i in range(4))], 0.002))
    assert not solid_joiner.same_inside(small, mesh(whole))  # one of five pins is missing


def test_when_the_first_try_is_wrong_another_is_made_and_a_wrong_one_is_never_given(tmp_path, monkeypatch):
    solids, true, _ = SHAPES["overlapping"]
    real, asked = solid_joiner.fuse, []

    def first_wrong(shapes, touching):
        asked.append(touching)
        return shapes[0] if len(asked) == 1 else real(shapes, touching)

    monkeypatch.setattr(solid_joiner, "fuse", first_wrong)
    assert mesh_volume(solid_joiner.join(solids, tmp_path / "own.stl")[0]) == pytest.approx(true) and len(asked) == 2
    monkeypatch.setattr(solid_joiner, "fuse", lambda shapes, touching: shapes[0])
    with pytest.raises(solid_joiner.NotJoined):
        solid_joiner.join(solids, tmp_path / "own.stl")


KEPT = Path(__file__).parent / "data" / "slicer" / "joined"


@pytest.mark.parametrize("name", ["a face", "an edge on a base", "overlapping", "one inside", "pin, no room", "pin, 0.2 of room"])
def test_the_files_the_offline_slicer_is_tried_with_are_still_what_is_made(tmp_path, name):
    """To make them again: delete them, and run this test twice."""
    joined, _ = solid_joiner.join(SHAPES[name][0], tmp_path / "own.stl")
    kept = KEPT / f"{name.replace(', ', ' ').replace(' ', '-')}.stl"
    if not kept.exists():
        kept.parent.mkdir(exist_ok=True)
        solid_mesher.write_placed(joined, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0], kept)
        pytest.fail("made anew")
    old = np.fromfile(kept, solid_mesher.TRIANGLE, offset=84)["v"].astype(float)
    assert mesh_volume(old) == pytest.approx(mesh_volume(joined), rel=1e-4) and solid_joiner.same_inside([old], joined)


# --- the address ---


@pytest.fixture(autouse=True)
def server(monkeypatch):
    monkeypatch.delenv("ORCA_SLICER_DIR", raising=False)
    router.reset()
    yield
    router.reset()


def join(model_ids) -> str:
    answer = http.post("/slicer/join", json={"models": model_ids})
    assert answer.status_code == 200, answer.text
    return answer.json()["file_id"]


def whole(model_ids) -> tuple[dict, dict]:
    done = finished(join(model_ids))
    assert done["state"] == "done", done
    (one,) = done["result"]["solids"]
    return one, done["result"]


def test_solids_of_a_file_joined_where_they_stand(tmp_path):
    data = cad.step_assembly(tmp_path, [("Base", box(30, 30, 6), [cad.moved(0, 0, 0)]), ("Knob", cad.cylinder(4, 10), [cad.moved(8, 8, 6), cad.moved(22, 22, 6)])])
    found = read("step", data)["solids"]
    assert all("matrix" not in one and "solid" not in one for one in found)  # which are the server's own
    one, result = whole([s["model_id"] for s in found])
    assert result["pieces"] == 1 and one["closed"] and one["size_mm"] == pytest.approx([30, 30, 16], abs=1e-3)
    assert mesh_volume(corners(one["model_id"]).reshape(-1, 3, 3).astype(float)) == pytest.approx(5400 + 2 * math.pi * 16 * 10, rel=0.002)
    # Only some of them, and more than once: nothing was used up.
    base, first = (next(s for s in found if s["name"].startswith(name)) for name in ("Base", "Knob"))
    two, _ = whole([base["model_id"], first["model_id"]])
    assert mesh_volume(corners(two["model_id"]).reshape(-1, 3, 3).astype(float)) == pytest.approx(5400 + math.pi * 16 * 10, rel=0.002)
    assert http.get(f"/slicer/models/{one['model_id']}").status_code == 200


def test_a_design_turned_and_placed_several_times(monkeypatch, tmp_path):
    from tests.slicer_support import FakeOrca

    monkeypatch.setenv("ORCA_SLICER_DIR", str(FakeOrca(tmp_path / "orca").folder))
    router.reset()
    design = Design("joined-design")
    root, base, post = (design.part(n) for n in ("Table", "Top", "Leg"))
    design.box(base, 40, 20, 5)
    design.box(post, 4, 4, 12)
    design.place(root, base, "top", (0, 0, 12))
    for i, (x, y) in enumerate(((0, 0), (36, 0), (0, 16))):
        design.place(root, post, f"leg{i}", (x, y, 0))
    design.place(root, post, "turned", (40, 16, 0), degrees=90)  # stands on x 36 to 40, y 16 to 20
    sent = design.send(root)
    one, result = whole([s["model_id"] for s in sent])
    v = corners(one["model_id"]).reshape(-1, 3, 3).astype(float)
    assert result["pieces"] == 1 and mesh_volume(v) == pytest.approx(4000 + 4 * 192, rel=1e-4)
    assert [*v.min((0, 1)), *v.max((0, 1))] == pytest.approx([0, 0, 0, 40, 20, 17], abs=1e-3)
    # The same from the design saved in a file.
    saved = json.loads(didsa(design))
    saved["document"]["root_part_id"] = root
    found = read("didsa", json.dumps(saved).encode())["solids"]
    again, _ = whole([s["model_id"] for s in found])
    assert again["size_mm"] == pytest.approx(one["size_mm"]) and again["triangles"] == one["triangles"]


def test_what_cannot_be_joined_says_so(tmp_path):
    (box_,) = read("step", cad.step(tmp_path, box(20, 10, 5)))["solids"]

    def refused(models, code: str, field: str | None, status: int = 422) -> None:
        answer = http.post("/slicer/join", json={"models": models} if models != "nothing" else [])
        assert answer.status_code == status and (answer.json()["detail"]["code"], answer.json()["detail"]["field"]) == (code, field), answer.text

    refused("nothing", "bad_request", None)
    refused(None, "bad_request", "models")
    refused([box_["model_id"]], "bad_request", "models")
    refused([box_["model_id"]] * (files.MAX_SOLIDS + 1), "bad_request", "models")
    refused([box_["model_id"], 7], "model_expired", "models[1]", 404)
    refused([box_["model_id"], "gone"], "model_expired", "models[1]", 404)
    # One that is only a mesh.
    slicer = router.get_models()
    (tmp_path / "mesh.stl").write_bytes(slicer.model_file(box_["model_id"]).read_bytes())
    refused([box_["model_id"], slicer.add_model(tmp_path / "mesh.stl").id], "not_solid", "models[1]")
    # None of these left anything behind, or takes up a place.
    assert not slicer.files._all.get("x") and not [p for p in slicer.root.glob("file-*")]


@pytest.mark.parametrize(("says", "code", "words"), [("not_joined", "not_joined", "separate parts"), ("damaged", "not_joined", "separate parts"), ("too_large", "too_large", "Choose fewer")])
def test_a_join_that_fails_has_words_of_its_own(tmp_path, monkeypatch, says, code, words):
    found = read("step", cad.step(tmp_path, box(20, 10, 5), box(20, 10, 5, at=(20, 0, 0))))["solids"]

    def program(module, folder, *_):
        assert module == "app.document.solid_joiner"
        (folder / "done.json").write_text(json.dumps({"error": says}))
        return 0

    monkeypatch.setattr(engine, "supervise_our_own", program)
    done = finished(join([s["model_id"] for s in found]))
    assert done["state"] == "failed" and done["error"]["code"] == code and words in done["error"]["message"]


def test_it_can_be_stopped_and_too_much_detail_or_time_is_refused(tmp_path, monkeypatch):
    found = [s["model_id"] for s in read("step", cad.step(tmp_path, box(20, 10, 5), cad.cylinder(8, 3)))["solids"]]
    reader = router.get_models().files
    # Not `monkeypatch.undo()`: it would also undo what the fixtures set, and the server's folder with it.
    with monkeypatch.context() as only:
        only.setattr("app.slicer.jobs.MAX_MODEL_BYTES", 2000)
        assert finished(join(found))["error"]["code"] == "too_large"
    with monkeypatch.context() as only:
        only.setattr(reader, "time_limit", 0.05)
        done = finished(join(found))["error"]
    assert done["code"] == "timed_out" and "Joining" in done["message"]
    with reader._turn:  # another file is being read
        waiting = join(found)
        assert about(waiting)["state"] == "queued"
        assert http.delete(f"/slicer/files/{waiting}").status_code == 204
    wait_for(lambda: about(waiting)["state"] == "cancelled")


def test_the_solids_go_with_their_models(tmp_path):
    found = read("step", cad.step(tmp_path, box(20, 10, 5), cad.cylinder(8, 3)))["solids"]
    slicer = router.get_models()
    assert len(list(slicer.root.glob("*.brep"))) == 2
    now = slicer.clock()
    slicer.clock = lambda: now + 4000
    slicer.sweep()
    assert not list(slicer.root.glob("*.brep")) and not list(slicer.root.glob("*.stl"))
    assert http.get(f"/slicer/models/{found[0]['model_id']}").status_code == 404


def test_the_server_says_that_it_can():
    assert "slicer.join" in http.get("/health").json()["api_features"]
