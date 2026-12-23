"""Overlaps, arranging and ways up: `app.slicer.outline`, `arrange` and `orient`, and the API over them with a stand-in for OrcaSlicer (so all the
arranging here is our own packer's; Orca's is in `test_slicer_orca.py`)."""

import math
from types import SimpleNamespace

import numpy as np
import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.slicer import arrange, models, orient, outline, router
from tests.slicer_support import BRACKET, KEY, FakeOrca, alive, at, box, stl, wait_for

client = TestClient(app, headers=KEY)


@pytest.fixture
def orca(tmp_path, monkeypatch):
    fake = FakeOrca(tmp_path / "orca")
    monkeypatch.setenv("ORCA_SLICER_DIR", str(fake.folder))
    router.reset()
    yield fake
    router.reset()


def upload(data: bytes) -> str:
    return client.post("/slicer/models", content=data).json()["model_id"]


def printer(name: str = "Square 0.4") -> str:
    return next(p["id"] for p in client.get("/slicer/printers").json() if p["name"] == name)


def order(items: list) -> dict:
    p = printer()
    filament = next(f["id"] for f in client.get(f"/slicer/printers/{p}/filaments").json() if f["name"].startswith("Plastic"))
    quality = client.get(f"/slicer/printers/{p}").json()["default_quality"]
    return {"printer": p, "filament": filament, "quality": quality, "settings": {}, "items": [{"model_id": m, "matrix": x} for m, x in items]}


def turned(x: float, y: float, degrees: float) -> list:
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    return [c, -s, 0, x, s, c, 0, y, 0, 0, 1, 0]


def ring(outer: float, inner: float, z: float = 10, n: int = 48) -> list:
    """A square-cut tube round 0,0."""
    angles = [2 * math.pi * i / n for i in range(n)]
    o, i = ([(r * math.cos(a), r * math.sin(a)) for a in angles] for r in (outer, inner))
    out = []
    for k in range(n):
        m = (k + 1) % n
        for a, b, za, zb in ((o[k], o[m], 0, z), (i[m], i[k], 0, z)):
            out += [((*a, za), (*b, za), (*b, zb)), ((*a, za), (*b, zb), (*a, zb))]
        out += [((*o[k], z), (*o[m], z), (*i[m], z)), ((*o[k], z), (*i[m], z), (*i[k], z))]
        out += [((*o[m], 0), (*o[k], 0), (*i[m], 0)), ((*o[k], 0), (*i[k], 0), (*i[m], 0))]
    return out


def outline_of(tmp_path, triangles: list, matrix: list | None = None) -> outline.Outline:
    path = tmp_path / "part.stl"
    path.write_bytes(stl(triangles))
    return outline.of_model(path, models.read_matrix(matrix or at(0, 0), "m"))


# --- overlaps ---


def test_an_outline_is_only_its_outer_sides(tmp_path):
    o = outline_of(tmp_path, box())
    assert len(o.sides) == 4 and set(np.abs(o.weight)) == {2} and (o.low_z, o.high_z) == (0, 10)
    assert outline_of(tmp_path, ring(20, 10)).sides.shape == (96, 4)
    path = tmp_path / "bracket.stl"
    path.write_bytes(BRACKET.read_bytes())
    assert len(outline.of_model(path, np.eye(3, 4)).sides) < 300  # of 3,210


@pytest.mark.parametrize("degrees", [0, 30, 45, 90])
def test_how_much_is_an_overlap(tmp_path, degrees):
    a = outline_of(tmp_path, box(), turned(50, 50, degrees))
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    for along, expected in [(20.0, False), (19.96, False), (19.89, True), (10, True), (0, True), (21, False)]:
        for x, y in ((along, 0), (0, along), (-along, 0), (along, 7)):
            b = outline_of(tmp_path, box(), turned(50 + c * x - s * y, 50 + s * x + c * y, degrees))
            assert outline.overlap(a, b) is expected and outline.overlap(b, a) is expected, (along, x, y)


def test_nested_parts_do_not_overlap(tmp_path):
    tube = outline_of(tmp_path, ring(20, 10))
    assert not outline.overlap(tube, outline_of(tmp_path, box(12, 12)))
    assert outline.overlap(tube, outline_of(tmp_path, box(16, 16)))
    assert outline.overlap(outline_of(tmp_path, box(60, 60)), outline_of(tmp_path, box(2, 2)))  # one wholly under the other
    inside_out = [t[::-1] for t in ring(20, 10)]
    assert not outline.overlap(outline_of(tmp_path, inside_out), outline_of(tmp_path, box(12, 12)))


def test_overlaps_against_a_slow_check(tmp_path):
    """Turned tubes and boxes put down at random, against points tried one by one."""
    random = np.random.default_rng(4)
    grid = np.stack(np.meshgrid(np.arange(-40, 40, 0.2), np.arange(-40, 40, 0.2)), -1).reshape(-1, 2) + 0.0123
    seen = {True: 0, False: 0}
    for _ in range(60):
        x, y, turn = *random.uniform(-28, 28, 2), random.uniform(0, 360)
        c, s = math.cos(math.radians(turn)), math.sin(math.radians(turn))
        own = (grid - [x, y]) @ np.array([[c, -s], [s, c]])
        far = np.hypot(*grid.T)
        both = (abs(own[:, 0]) < 9) & (abs(own[:, 1]) < 3) & (far < 20) & (far > 14 / math.cos(math.pi / 96))
        found = outline.overlap(outline_of(tmp_path, ring(20, 14, n=96)), outline_of(tmp_path, box(18, 6), turned(x, y, turn)))
        if both.sum() == 0 and found:
            continue  # smaller than the points are apart, or between the circle and its sides
        assert found == bool(both.sum()), (x, y, turn)
        seen[found] += 1
    assert min(seen.values()) > 10


def sliced(items: list) -> dict:
    answer = client.post("/slicer/jobs", json=order(items))
    assert answer.status_code == 200, answer.text
    address = f"/slicer/jobs/{answer.json()['job_id']}"
    return wait_for(lambda: (job := client.get(address).json())["state"] not in ("queued", "running") and job)


def test_a_job_with_overlapping_parts_is_refused(orca):
    cube, tube = upload(stl(box())), upload(stl(ring(20, 10)))
    failed = sliced([(cube, at(20, 60)), (cube, at(60, 60)), (cube, at(75, 65))])
    assert failed["error"] == {"code": "overlap", "message": "Part 3 overlaps part 2. Move them apart.", "field": "items[2]"}
    assert orca.runs == 0
    assert sliced([(cube, at(30, 60)), (cube, at(50, 60)), (cube, at(50, 80))])["state"] == "done"  # touching
    small = upload(stl(box(10, 10)))
    assert sliced([(tube, at(50, 50)), (small, at(50, 50))])["state"] == "done"


# --- arranging ---


def put(items: list, name: str = "Square 0.4", gap: float = 2, status: int = 200):
    items = [{"model_id": m, "matrix": x, "keep": keep} for m, x, keep in items]
    answer = client.post("/slicer/arrange", json={"printer": printer(name), "gap_mm": gap, "items": items})
    assert answer.status_code == status, answer.text
    return answer.json()["items"] if status == 200 else answer.json()["detail"]


def test_copies_go_onto_as_many_plates_as_they_need(orca):
    cube = upload(stl(box()))
    places = put([(cube, at(5, 5, 3), False)] * 30)
    assert {p["plate"] for p in places} == {0, 1}  # 4 rows of 4 with 2 mm between, less where the corner is kept clear
    for plate in (0, 1):
        here = [p["matrix"] for p in places if p["plate"] == plate]
        assert client.post("/slicer/jobs", json=order([(cube, m) for m in here])).status_code == 200
        for i, a in enumerate(here):
            assert a[11] == 0
            for b in here[:i]:
                assert max(abs(a[3] - b[3]), abs(a[7] - b[7])) >= 22 - 1e-6


def test_kept_parts_stay_and_the_rest_go_round_them(orca):
    cube, tube = upload(stl(box())), upload(stl(ring(24, 18)))
    small = upload(stl(box(8, 8)))
    fixed = turned(61.234, 47.71, 17)
    places = put([(small, at(0, 0), False), (tube, fixed, True), (cube, at(0, 0), False), (cube, at(0, 0), False)], gap=1)
    assert places[1] == {"plate": 0, "matrix": fixed}
    assert {p["plate"] for p in places} == {0}
    assert client.post("/slicer/jobs", json=order([(m, p["matrix"]) for m, p in zip((small, tube, cube, cube), places)])).status_code == 200
    # In the hole of the one that stays: it is asked for the real outline, not its box.
    full = put([(tube, at(50, 50), True), (upload(stl(box(24, 24))), at(0, 0), False)], gap=0.5)
    assert full[1]["matrix"][3] == pytest.approx(50, abs=1) and full[1]["matrix"][7] == pytest.approx(50, abs=1)


def test_kept_parts_that_cannot_stay(orca):
    cube = upload(stl(box()))
    assert put([(cube, at(50, 50), False), (cube, at(95, 50), True)], status=422)["code"] == "off_plate"
    detail = put([(cube, at(50, 50), True), (cube, at(5, 5), False), (cube, at(60, 50), True)], status=422)
    assert (detail["code"], detail["field"], detail["message"]) == ("overlap", "items[2]", "Part 3 overlaps part 1. Move them apart.")
    assert put([(cube, at(50, 50, 1), True)], status=422)["code"] == "off_plate"


def test_parts_too_big_for_the_plate(orca):
    cube = upload(stl(box()))
    detail = put([(cube, at(0, 0), False), (upload(stl(box(150, 90))), at(0, 0), False)], status=422)
    assert (detail["code"], detail["field"]) == ("off_plate", "items[1]")
    detail = put([(upload(stl(box(20, 20, 120))), at(0, 0), False)], status=422)
    assert (detail["code"], detail["field"]) == ("too_tall", "items[0]")
    corner_to_corner = put([(upload(stl(box(120, 5))), at(0, 0), False)])[0]["matrix"]
    assert abs(corner_to_corner[0]) == pytest.approx(math.sqrt(0.5))
    assert put([(upload(stl(box(100, 88))), at(0, 0), False)])[0]["plate"] == 0  # to the very edges, past the corner kept clear


def test_a_round_plate(tmp_path):
    corners = [[90 * math.cos(a), 90 * math.sin(a)] for a in np.linspace(0, 2 * math.pi, 60, endpoint=False)]
    around = SimpleNamespace(outline=corners, excluded=[[[-10, -10], [10, -10], [10, 10], [-10, 10]]], height_mm=100)
    parts = [outline_of(tmp_path, box(30, 30))] * 14
    spots = arrange.pack(parts, ["box"] * 14, [], around, 2, lambda: None, [""] * 14)
    assert {s.plate for s in spots} == {0}
    for a in spots:
        x, y = np.array([a.x, a.x + 30000, a.x + 30000, a.x]) / 1000, np.array([a.y, a.y, a.y + 30000, a.y + 30000]) / 1000
        assert (np.hypot(x, y) <= 90).all() and not (x[0] < 10 and x[1] > -10 and y[0] < 10 and y[2] > -10)
        assert sum(max(abs(a.x - b.x), abs(a.y - b.y)) < 32000 for b in spots) == 1


def test_what_arranging_refuses(orca):
    cube = upload(stl(box()))
    good = {"printer": printer(), "gap_mm": 2, "items": [{"model_id": cube, "matrix": at(0, 0), "keep": False}]}
    for change, code, field in [
        ({"gap_mm": -1}, "out_of_range", "gap_mm"),
        ({"gap_mm": "2"}, "out_of_range", "gap_mm"),
        ({"items": []}, "bad_request", "items"),
        ({"items": good["items"] * 201}, "too_large", "items"),
        ({"items": [{**good["items"][0], "keep": 1}]}, "bad_request", "items[0]"),
        ({"items": [{**good["items"][0], "matrix": [1]}]}, "out_of_range", "items[0].matrix"),
        ({"items": [{**good["items"][0], "model_id": "x"}]}, "model_expired", "items[0]"),
        ({"printer": "x"}, "unknown_printer", "printer"),
    ]:
        detail = client.post("/slicer/arrange", json={**good, **change}).json()["detail"]
        assert (detail["code"], detail["field"]) == (code, field)
    for address in ("arrange", "orient"):
        assert client.post(f"/slicer/{address}", content=b"[").json()["detail"]["code"] == "bad_request"
        assert client.post(f"/slicer/{address}", json=[]).json()["detail"]["code"] == "bad_request"


def test_beside_a_running_job_and_within_its_time(orca, monkeypatch):
    cube = upload(stl(box()))
    orca.mode("hang")
    job = client.post("/slicer/jobs", json=order([(cube, at(50, 50))])).json()["job_id"]
    running = orca.pids()
    orca.mode("ok")
    assert put([(cube, at(0, 0), False)] * 2, gap=1)
    assert client.get(f"/slicer/jobs/{job}").json()["state"] == "running" and alive(running[0])
    client.delete(f"/slicer/jobs/{job}")
    wait_for(lambda: not alive(running[0]))

    (orca.folder / "bin" / "pids").unlink()
    monkeypatch.setenv("SLICER_QUICK_LIMIT_S", "4")
    router.reset()
    cube = upload(stl(box()))
    orca.mode("hang")
    # Orca is given half the time, and our own packer answers when that is not enough.
    assert [place["plate"] for place in put([(cube, at(0, 0), False)] * 2)] == [0, 0]
    wait_for(lambda: not any(alive(pid) for pid in orca.pids()))
    assert not list(router.get_slicer().root.glob("scratch-*"))
    # The same for a way up: the flat faces are answered all the same.
    answer = client.post("/slicer/orient", json={"printer": printer(), "model_id": cube})
    assert answer.status_code == 200 and len(answer.json()["candidates"]) == 2


# --- ways up ---


def ways(data: bytes, name: str = "Square 0.4") -> list:
    answer = client.post("/slicer/orient", json={"printer": printer(name), "model_id": upload(data)})
    assert answer.status_code == 200, answer.text
    return answer.json()["candidates"]


def height(data: bytes, matrix: list) -> tuple[np.ndarray, np.ndarray]:
    v = np.frombuffer(data[84:], models.TRIANGLE)["v"].reshape(-1, 3) @ np.array(matrix).reshape(3, 4)[:, :3].T + np.array(matrix).reshape(3, 4)[:, 3]
    return v.min(0), v.max(0)


def test_ways_up_for_the_bracket(orca):
    data = BRACKET.read_bytes()
    found = ways(data)
    assert 3 <= len(found) <= 4 and all(set(w) == {"matrix", "note"} for w in found)
    for way in found:
        low, high = height(data, way["matrix"])
        assert low[2] == pytest.approx(0, abs=1e-4) and (low + high)[:2] / 2 == pytest.approx([50, 50], abs=1e-3)
        turn = np.array(way["matrix"]).reshape(3, 4)[:, :3]
        assert turn @ turn.T == pytest.approx(np.eye(3)) and np.linalg.det(turn) == pytest.approx(1)
    assert {round(float(height(data, w["matrix"])[1][2])) for w in found} == {40, 60}


def test_ways_up_leaves_out_what_looks_the_same_or_does_not_fit(orca):
    assert len(ways(stl(box(10, 10, 10)))) == 1
    assert len(ways(stl(box(10, 20, 30)))) == 3
    assert [round(float(height(stl(box(10, 20, 130)), w["matrix"])[1][2])) for w in ways(stl(box(10, 20, 130)))] == [20]  # too tall on end, and 20 mm wide does not go cornerwise
    assert ways(stl(box(150, 150, 150))) == []


def test_a_sloping_face_goes_flat_on_the_plate(tmp_path):
    lean = models.read_matrix([1, 0, 0, 0, 0, 0.8, -0.6, 0, 0, 0.6, 0.8, 0], "m")
    path = tmp_path / "part.stl"
    v = np.array(box(30, 20, 5)) @ lean[:, :3].T
    path.write_bytes(stl([tuple(map(tuple, t)) for t in v]))
    down = orient.flat_faces(path, lambda: None)[0]
    z = v @ orient.onto_plate(down)[2]
    assert z.max() - z.min() == pytest.approx(5, abs=1e-5)


def test_unknown_parts_and_printers(orca):
    for body, code in [({"printer": "x", "model_id": "y"}, "unknown_printer"), ({"printer": printer(), "model_id": "y"}, "model_expired")]:
        assert client.post("/slicer/orient", json=body).json()["detail"]["code"] == code


def test_a_part_without_thickness(orca):
    flat = upload(stl([((0, 0, 0), (10, 0, 0), (10, 0, 10)), ((0, 0, 0), (10, 0, 10), (10, 0, 0))]))
    assert put([(flat, at(0, 0), False)], status=422)["code"] == "bad_model"
    detail = put([(upload(stl(box())), at(0, 0), False), (flat, at(50, 50), True)], status=422)
    assert (detail["code"], detail["field"]) == ("bad_model", "items[1]")


@pytest.mark.parametrize("degrees", [0, 20, 45, 71.3])
def test_a_long_part_goes_corner_to_corner_however_it_was_lying(orca, degrees):
    assert put([(upload(stl(box(122, 4))), turned(0, 0, degrees), False)])[0]["plate"] == 0


def test_an_odd_shape_that_only_just_fits(orca):
    """Found by the review: it needs a 67 mm square turned 45 degrees, and more in line with its smallest box."""
    corners = np.array([(68.4, 3.3), (98.4, 62.2), (70.5, 96.1), (43.5, 56.6)]) * 99 / 67.1
    n = len(corners)
    fan = [(0, i, i + 1) for i in range(1, n - 1)]
    low, high = np.column_stack([corners, np.zeros(n)]), np.column_stack([corners, np.full(n, 5)])
    sides = [t for i in range(n) for j in [(i + 1) % n] for t in ((low[i], low[j], high[j]), (low[i], high[j], high[i]))]
    triangles = [(low[c], low[b], low[a]) for a, b, c in fan] + [(high[a], high[b], high[c]) for a, b, c in fan] + sides
    part = upload(stl([tuple(map(tuple, t)) for t in triangles]))
    around = {"printer": printer("Macro 0.4"), "gap_mm": 1, "items": [{"model_id": part, "matrix": at(0, 0)}]}  # nothing kept clear there
    assert client.post("/slicer/arrange", json=around).status_code == 200


def test_no_plate_gets_more_parts_than_a_job_takes(orca):
    pin = upload(stl(box(5, 5)))
    places = put([(pin, at(50, 50), True)] + [(pin, at(0, 0), False)] * 79)
    assert sorted(sum(p["plate"] == n for p in places) for n in (0, 1)) == [30, 50]
    assert sliced([(pin, p["matrix"]) for p in places if p["plate"] == 0])["state"] == "done"


def test_the_overlap_check_has_a_time_limit(orca, monkeypatch):
    tube, small = upload(stl(ring(30, 20))), upload(stl(box(10, 10)))
    monkeypatch.setattr(router.get_slicer(), "time_limit", -1)
    assert sliced([(tube, at(50, 50)), (small, at(50, 50))])["error"]["code"] == "timed_out"
