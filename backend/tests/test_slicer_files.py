"""`/slicer/files`: a model of each solid of a STEP, IGES or `.didsa` file. The file is not to be trusted, and no open design may notice."""

import json
import os
import sys

import numpy as np
import pytest
from fastapi.testclient import TestClient

from app.document.revision import current as current_revision
from app.main import app
from app.slicer import engine, files, router
from tests import cad_files as cad
from tests.slicer_support import KEY, FakeOrca, alive, wait_for
from tests.test_slicer_from_design import Design, box_of, corners

http = TestClient(app, headers=KEY)


@pytest.fixture(autouse=True)
def server(tmp_path, monkeypatch):
    """Without Orca: none of this needs it."""
    monkeypatch.delenv("ORCA_SLICER_DIR", raising=False)
    router.reset()
    yield
    router.reset()


@pytest.fixture
def design(request):
    return Design(f"files-{request.node.name}")


def send(kind: str, data: bytes) -> str:
    answer = http.post(f"/slicer/files?kind={kind}", content=data)
    assert answer.status_code == 200, answer.text
    return answer.json()["file_id"]


def about(file_id: str) -> dict:
    answer = http.get(f"/slicer/files/{file_id}")
    assert answer.status_code == 200, answer.text
    return answer.json()


def finished(file_id: str) -> dict:
    return wait_for(lambda: (now := about(file_id))["state"] in ("done", "failed", "cancelled") and now, 60)


def read(kind: str, data: bytes) -> dict:
    now = finished(send(kind, data))
    assert now["state"] == "done", now
    return now["result"]


def refused(kind: str, data: bytes) -> dict:
    now = finished(send(kind, data))
    assert now["state"] == "failed" and now["result"] is None, now
    return now["error"]


def didsa(design: Design, part: str | None = None) -> bytes:
    answer = design.http.get("/document/export/native", params={"part_id": part} if part else {})
    assert answer.status_code == 200
    return answer.content


# --- STEP and IGES ---


@pytest.mark.parametrize("kind", ["step", "iges"])
@pytest.mark.parametrize("unit", ["MM", "INCH", "M"])
def test_a_box_has_its_real_size_in_any_unit(tmp_path, kind, unit):
    shape = cad.box(25.4, 50.8, 5, at=(3, 4, 5))
    data = cad.step(tmp_path, shape, unit=unit) if kind == "step" else cad.iges(tmp_path, shape, unit="IN" if unit == "INCH" else unit)
    (solid,) = read(kind, data)["solids"]
    assert solid["size_mm"] == pytest.approx([25.4, 50.8, 5], abs=1e-3)
    assert solid["closed"] and solid["triangles"] == 12 and solid["name"] == "" and not solid["hidden"]
    assert box_of(solid) == pytest.approx([3, 4, 5, 28.4, 54.8, 10], abs=1e-3)


@pytest.mark.parametrize("kind", ["step", "iges"])
def test_a_cylinder_is_within_the_tolerance(tmp_path, kind):
    (solid,) = read(kind, getattr(cad, kind)(tmp_path, cad.cylinder(60, 10)))["solids"]
    v = corners(solid["model_id"]).reshape(-1, 3, 3).astype(float)
    side = v[np.ptp(v[..., 2], axis=1) > 5]  # not the flat ends
    middles = (side + np.roll(side, 1, axis=1)) / 2
    assert np.hypot(v[..., 0], v[..., 1]).max() < 60.001
    assert np.hypot(middles[..., 0], middles[..., 1]).min() > 60 - 0.03


def test_an_assembly_from_step_has_names_and_places(tmp_path):
    data = cad.step_assembly(
        tmp_path, [("Bolt", cad.cylinder(3, 10), [cad.moved(0, 0, 0), cad.moved(20, 0, 5)]), ("Plate\n with a\tname " + "x" * 200, cad.box(40, 20, 3), [cad.moved(50, 0, 0, 90)])]
    )
    found = {s["name"][:12]: s for s in read("step", data)["solids"]}
    assert set(found) == {"Bolt 1", "Bolt 2", "Plate with a"}
    assert box_of(found["Bolt 2"]) == pytest.approx([17, -3, 5, 23, 3, 15], abs=0.02)
    assert box_of(found["Plate with a"]) == pytest.approx([30, 0, 0, 50, 40, 3], abs=1e-3)
    assert len(found["Plate with a"]["name"]) == 80


def test_a_mirrored_solid_is_not_inside_out(tmp_path):
    from OCC.Core.gp import gp_Ax2, gp_Dir, gp_Pnt, gp_Trsf

    from app.document import file_solids, step_assembly

    mirror = gp_Trsf()
    mirror.SetMirror(gp_Ax2(gp_Pnt(0, 0, 0), gp_Dir(1, 0, 0)))
    leaf = step_assembly.ProductNode(key="1", name="Left", shape=cad.box(20, 10, 5))
    root = step_assembly.ProductNode(key="0", name="", children=[(leaf, mirror)])
    structure = step_assembly.StepStructure([root], 1, 1, 1, 1, "")
    given = pytest.MonkeyPatch()
    given.setattr(step_assembly, "_read_step_structure", lambda data: structure)
    try:
        (one,) = file_solids.read_step(b"END-ISO-10303-21;", 10).solids
    finally:
        given.undo()
    v = file_solids.solid_mesher.mesh(one.shape, tmp_path / "x.stl")
    assert np.einsum("ij,ij->i", np.cross(v[:, 0], v[:, 1]), v[:, 2]).sum() / 6 == pytest.approx(1000)
    assert v[..., 0].min() == pytest.approx(-20) and v[..., 0].max() == pytest.approx(0, abs=1e-6)


def test_several_solids_and_what_is_left_out(tmp_path):
    for kind, make in (("step", cad.step), ("iges", cad.iges)):
        found = read(kind, make(tmp_path, cad.box(20, 10, 5), cad.cylinder(8, 3), cad.sheet()))
        assert [s["size_mm"][2] for s in found["solids"]] == [5, 3]
        assert found["left_out"] == 1 and found["missing"] == []


def test_faces_that_close_when_sewn_are_a_solid_and_nothing_is_left_out(tmp_path):
    data = cad.step_assembly(tmp_path, [("Sewn", cad.loose_faces(cad.box(20, 10, 5)), [cad.moved(0, 0, 0)]), ("Solid", cad.box(5, 5, 5), [cad.moved(40, 0, 0)])])
    found = read("step", data)
    assert sorted(s["name"] for s in found["solids"]) == ["Sewn", "Solid"] and found["left_out"] == 0


def test_one_solid_too_far_away_does_not_spoil_the_others(tmp_path):
    for kind, make in (("step", cad.step), ("iges", cad.iges)):
        found = read(kind, make(tmp_path, cad.box(20, 10, 5), cad.box(20, 10, 5, (2e6, 0, 0))))
        assert [s["size_mm"] for s in found["solids"]] == [pytest.approx([20, 10, 5], abs=1e-3)] and found["left_out"] == 1


def test_an_iges_file_may_end_as_old_programs_end_it(tmp_path):
    data = cad.iges(tmp_path, cad.box(20, 10, 5))
    for end in (b"\x1a", b"\r\n\x1a" + bytes(500)):
        assert len(read("iges", data + end)["solids"]) == 1


def test_a_file_with_only_surfaces_says_so(tmp_path):
    for kind, data in (("step", cad.step(tmp_path, cad.sheet())), ("iges", cad.iges(tmp_path, cad.sheet(), solids=False))):
        error = refused(kind, data)
        assert error["code"] == "not_solid" and "no solid to print" in error["message"]


def test_damaged_files_are_refused_and_never_opened_in_part(tmp_path):
    step = cad.step(tmp_path, cad.box(20, 10, 5), cad.cylinder(8, 3))
    iges = cad.iges(tmp_path, cad.box(20, 10, 5), cad.cylinder(8, 3))
    broken = [("step", b""), ("step", b"hello"), ("step", step[: len(step) * 2 // 3]), ("step", iges), ("iges", iges[: len(iges) * 2 // 3])]
    broken += [("iges", step), ("iges", os.urandom(5000)), ("didsa", b"{"), ("didsa", b"[]"), ("didsa", step), ("didsa", b"[" * 100_000)]
    for kind, data in broken:
        error = refused(kind, data)
        assert error["code"] == "bad_model", (kind, data[:20], error)


# --- .didsa ---


def test_a_part_from_didsa(design):
    part = design.part("Lid")
    design.box(part, 20, 10, 5)
    design.gear(part)
    file = didsa(design, part)
    found = read("didsa", file)
    assert [s["name"] for s in found["solids"]] == ["Lid 1", "Lid 2"]
    assert found["solids"][0]["size_mm"] == [20, 10, 5] and all(s["closed"] for s in found["solids"])


def test_an_assembly_from_didsa_with_something_hidden(design):
    root, plate, middle = (design.part(n) for n in ("Machine", "Plate", "Gearbox"))
    own = design.box(root, 4, 4, 4)
    design.box(plate)
    design.place(root, plate, "a", (50, 0, 7))
    design.place(root, middle, "b", (0, 100, 0))
    design.place(middle, plate, "c", (1, 2, 3))
    whole = json.loads(didsa(design))
    whole["document"]["root_part_id"] = root
    for part in whole["document"]["parts"]:
        for o in part.get("occurrences", []):
            o["hidden"] = o["id"] == "b"
        if part["id"] == root:
            part["hidden_feature_ids"] = [own["id"]]
    found = read("didsa", json.dumps(whole).encode())
    assert [(s["name"], s["hidden"]) for s in found["solids"]] == [("Machine", True), ("Plate 1", False), ("Plate 2", True)]
    assert box_of(found["solids"][2]) == pytest.approx([1, 102, 3, 21, 112, 8], abs=1e-3)
    assert found["missing"] == []


def test_one_hidden_body_of_two_from_one_extrude(design):
    part = design.part("Lid")
    sketch, _ = design.sketch(part, [(0, 0), (20, 0), (20, 10), (0, 10)])
    address = f"/sketch/sketches/{next(f for f in design.http.get(f'/document/parts/{part}/features').json() if f['id'] == sketch)['sketch_id']}"
    points = [design.post(f"{address}/points", {"x": x, "y": y})["id"] for x, y in [(40, 0), (45, 0), (45, 10), (40, 10)]]
    for a, b in zip(points, points[1:] + points[:1]):
        design.post(f"{address}/lines", {"start_point_id": a, "end_point_id": b})
    body = {"sketch_feature_id": sketch, "extrude_type": "boss", "start_distance": 0.0, "end_distance": 5.0, "target_body_ids": []}
    made = design.post(f"/document/parts/{part}/extrude-features", body)
    answer = design.http.patch(f"/document/parts/{part}/visibility", json={"hidden": True, "body_ids": [f"{made['id']}#1"]})
    assert answer.status_code == 200, answer.text
    found = read("didsa", didsa(design, part))
    assert [(s["size_mm"], s["hidden"]) for s in found["solids"]] == [([20, 10, 5], False), ([5, 10, 5], True)]


def test_files_that_an_assembly_needs_are_named(design):
    root, plate = design.part("Machine"), design.part("Plate")
    design.box(plate)
    design.place(root, plate, "a")
    alone = json.loads(didsa(design, root))
    error = refused("didsa", json.dumps(alone).encode())
    assert error["code"] == "files_missing" and f"{plate}.didsa" in error["message"]
    design.box(root)
    found = read("didsa", didsa(design, root))
    assert len(found["solids"]) == 1 and found["missing"] == [f"{plate}.didsa"]


def test_a_didsa_file_of_another_version_says_so(design):
    given = json.loads(didsa(design, design.part("Lid")))
    given["schema_version"] = 99
    error = refused("didsa", json.dumps(given).encode())
    assert error["code"] == "bad_model" and "another version" in error["message"]


@pytest.mark.parametrize("session", ["same ids", "default"])
def test_an_open_design_stays_as_it_was(design, session):
    """The very design that the file is of is open, also in the session that a request without a name gets."""
    here = design if session == "same ids" else Design("default")
    part = here.part("Lid")
    here.box(part, 20, 10, 5)
    file = didsa(here, part)
    here.box(part, 3, 3, 30, start=(40, 0))
    before, revision = didsa(here), current_revision(here.session)
    assert len(read("didsa", file)["solids"]) == 1
    assert didsa(here) == before and current_revision(here.session) == revision
    mesh = here.http.get(f"/document/parts/{part}/mesh").json()
    assert len(mesh["bodies"] if isinstance(mesh, dict) else mesh) == 2


# --- a server that others use ---


class Program:
    """Stands in for the program that reads files: runs [code] instead."""

    def __init__(self, monkeypatch, folder, code: str):
        self.pid_file = folder / "pid"
        text = f"import os, sys, time\nopen({str(self.pid_file)!r}, 'w').write(str(os.getpid()))\n{code}"
        real = engine.supervise

        def run(module, work, home, deadline, most, cancelled):
            assert module == "app.document.file_solids"
            return real([sys.executable, "-c", text, str(work)], home, deadline, most, cancelled)

        monkeypatch.setattr(engine, "supervise_our_own", run)

    @property
    def pid(self) -> int:
        return int(wait_for(lambda: self.pid_file.exists() and self.pid_file.read_text()))


def left() -> list:
    return [p.name for p in router.get_models().root.iterdir()]


def test_a_crash_in_the_reader_is_only_a_message(tmp_path, monkeypatch):
    Program(monkeypatch, tmp_path, "os.abort()")
    assert refused("step", b"x")["code"] == "bad_model"
    assert http.get("/health").status_code == 200 and left() == []


def test_out_of_memory_and_out_of_time(tmp_path, monkeypatch):
    slicer = router.get_models()
    monkeypatch.setattr(slicer, "memory_limit", 150 * 1024 * 1024)
    hog = Program(monkeypatch, tmp_path, "x = bytearray(os.urandom(1) * (400 * 1024 * 1024)); time.sleep(600)")
    assert refused("step", b"x")["code"] == "too_large"
    assert not alive(hog.pid)
    monkeypatch.setattr(slicer.files, "time_limit", 0.5)
    slow = Program(monkeypatch, tmp_path, "time.sleep(600)")
    error = refused("step", b"x")
    assert error["code"] == "timed_out" and "layers" not in error["message"]
    assert not alive(slow.pid) and left() == []


def test_the_system_ending_the_reader_is_told_as_too_large(tmp_path, monkeypatch):
    Program(monkeypatch, tmp_path, "os.kill(os.getpid(), 9)")
    assert refused("step", b"x")["code"] == "too_large"


def test_cancel_ends_the_program_and_the_next_one_goes_on(tmp_path, monkeypatch):
    slow = Program(monkeypatch, tmp_path, "time.sleep(600)")
    first, second = send("step", b"x"), send("step", b"x")
    pid = slow.pid
    assert about(first)["state"] == "running" and about(second)["state"] == "queued"
    assert http.delete(f"/slicer/files/{second}").status_code == 204
    assert finished(second)["state"] == "cancelled"
    assert alive(pid)
    http.delete(f"/slicer/files/{first}")
    assert finished(first)["state"] == "cancelled"
    assert not alive(pid) and left() == []
    monkeypatch.undo()
    assert len(read("step", cad.step(tmp_path, cad.box(1, 2, 3)))["solids"]) == 1
    http.delete(f"/slicer/files/{first}")
    assert http.get(f"/slicer/files/{first}").json()["detail"]["code"] == "unknown_job"


def test_only_a_few_at_a_time_and_other_work_goes_on(tmp_path, monkeypatch, design):
    slow = Program(monkeypatch, tmp_path, "time.sleep(600)")
    ids = [send("step", b"x") for _ in range(files.MAX_FILES)]
    assert slow.pid
    answer = http.post("/slicer/files?kind=step", content=b"x")
    assert answer.status_code == 503 and answer.json()["detail"]["code"] == "queue_full"
    design.box(design.part("Lid"))
    assert alive(slow.pid)  # the design did not wait for it
    for one in ids:
        http.delete(f"/slicer/files/{one}")
    assert all(finished(one)["state"] == "cancelled" for one in ids)


def test_closing_the_server_ends_the_program(tmp_path, monkeypatch):
    slow = Program(monkeypatch, tmp_path, "time.sleep(600)")
    send("step", b"x")
    pid = slow.pid
    router.reset()
    assert not alive(pid)


def test_what_is_too_big_or_unknown_is_refused_at_once(monkeypatch):
    monkeypatch.setattr(router, "MAX_FILE_BYTES", 1000)
    answer = http.post("/slicer/files?kind=step", content=b"x" * 1001)
    assert answer.status_code == 413 and answer.json()["detail"]["code"] == "too_large"
    assert http.post("/slicer/files?kind=dwg", content=b"x").json()["detail"]["code"] == "bad_request"
    assert http.get("/slicer/files/nothing").status_code == 404
    assert left() == [] and TestClient(app).post("/slicer/files?kind=step", content=b"x").status_code == 401


def test_too_many_solids_and_too_much_detail(tmp_path, monkeypatch):
    data = cad.step(tmp_path, *[cad.box(1, 1, 1, at=(2 * i, 0, 0)) for i in range(4)])
    monkeypatch.setattr(files, "MAX_SOLIDS", 3)
    assert refused("step", data)["code"] == "too_large"
    monkeypatch.setattr(files, "MAX_SOLIDS", 4)
    assert len(read("step", data)["solids"]) == 4
    monkeypatch.setattr("app.slicer.jobs.MAX_MODEL_BYTES", 2000)
    assert refused("step", data)["code"] == "too_large"
    assert refused("step", cad.step(tmp_path, cad.cylinder(50, 5)))["code"] == "too_large"


def test_the_server_says_that_it_can_and_the_key_stays_here(tmp_path, monkeypatch):
    assert "slicer.files" in http.get("/health").json()["api_features"]
    Program(monkeypatch, tmp_path, "open(sys.argv[1] + '/done.json', 'w').write('{\"error\": \"damaged\"}'); open(" + repr(str(tmp_path / "env")) + ", 'w').write(str(dict(os.environ)))")
    refused("step", b"x")
    assert KEY["X-API-Key"] not in (tmp_path / "env").read_text()


def test_a_model_of_a_file_can_be_sliced(tmp_path, monkeypatch):
    monkeypatch.setenv("ORCA_SLICER_DIR", str(FakeOrca(tmp_path / "orca").folder))
    (solid,) = read("step", cad.step(tmp_path, cad.box(20, 10, 5)))["solids"]
    fetched = http.get(f"/slicer/models/{solid['model_id']}")
    assert len(fetched.content) == 84 + 50 * 12
    printer = next(p["id"] for p in http.get("/slicer/printers").json() if p["name"].startswith("Square"))
    answer = http.post("/slicer/orient", json={"printer": printer, "model_id": solid["model_id"]})
    assert answer.status_code == 200, answer.text
