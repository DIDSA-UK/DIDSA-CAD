"""Slicing for real, with OrcaSlicer. Skipped where it is not installed (`backend/install_orca.sh`), unless DIDSA_REQUIRE_SLICER=1 (CI)."""

import json
import math
import os
import re
import time

import numpy as np
import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.slicer import arrange, engine, router
from tests.slicer_support import BRACKET, KEY, at, box, stl, wait_for
from tests.test_slicer_from_design import Design, assembly, corners

if not engine.find() and os.path.isdir("/opt/orca-slicer"):
    os.environ["ORCA_SLICER_DIR"] = "/opt/orca-slicer"
if not engine.find() and os.environ.get("DIDSA_REQUIRE_SLICER") != "1":
    pytest.skip("OrcaSlicer is not installed", allow_module_level=True)

client = TestClient(app, headers=KEY)
FOLDER = os.environ.get("ORCA_SLICER_DIR", "")


@pytest.fixture(autouse=True)
def with_orca(monkeypatch):
    monkeypatch.setenv("ORCA_SLICER_DIR", FOLDER)
    assert engine.find(), "DIDSA_REQUIRE_SLICER is set and OrcaSlicer is not where ORCA_SLICER_DIR says"


@pytest.fixture(scope="module", autouse=True)
def clean_up():
    yield
    router.reset()


def named(address: str, name: str) -> dict:
    return next(item for item in client.get(address).json() if item["name"] == name)


def ender() -> dict:
    return client.get(f"/slicer/printers/{named('/slicer/printers', 'Creality Ender-3 V2 Neo 0.4 nozzle')['id']}").json()


def slice_it(settings=None, matrix=None, filament="Creality Generic PLA", data=None, printer=None) -> tuple[dict, str]:
    printer = printer or ender()
    model = client.post("/slicer/models", content=data or BRACKET.read_bytes()).json()
    assert model["closed"]
    answer = client.post(
        "/slicer/jobs",
        json={
            "printer": printer["id"],
            "filament": named(f"/slicer/printers/{printer['id']}/filaments", filament)["id"],
            "quality": printer["default_quality"],
            "settings": settings or {},
            "items": [{"model_id": model["model_id"], "matrix": matrix or at(110, 110)}],
        },
    )
    assert answer.status_code == 200, answer.text
    address = f"/slicer/jobs/{answer.json()['job_id']}"
    done = wait_for(lambda: (j := client.get(address).json())["state"] not in ("queued", "running") and j, 300)
    assert done["state"] == "done", done
    return done["result"], client.get(f"{address}/gcode").text


def printed(gcode: str) -> list[tuple[float, float]]:
    """Where the outer walls are."""
    out, wall, x, y = [], False, 0.0, 0.0
    for line in gcode.splitlines():
        if line.startswith(";TYPE:"):
            wall = line == ";TYPE:Outer wall"
        elif line.startswith("G1 "):
            words = dict(re.findall(r"([XYE])(-?[\d.]+)", line))
            x, y = float(words.get("X", x)), float(words.get("Y", y))
            if wall and "X" in words and float(words.get("E", 0)) > 0:
                out.append((x, y))
    return out


def test_the_bracket_as_measured():
    """The figures of docs/slicer-worker-briefs.md, on every platform."""
    started = time.monotonic()
    result, gcode = slice_it({"supports": "off"})
    print(f"\nSLICED the bracket in {time.monotonic() - started:.1f} s")
    assert result["seconds"] == pytest.approx(5877, rel=0.03) and result["grams"] == pytest.approx(15.15, rel=0.03)
    assert result["layers"] == 200 and result["check"] == "passed" and result["supports_needed"] is True
    assert "M190 S60" in gcode and "M109 S220" in gcode
    started = time.monotonic()
    result, _ = slice_it({"supports": "on"})
    print(f"SLICED the bracket with supports in {time.monotonic() - started:.1f} s")
    assert result["seconds"] == pytest.approx(9582, rel=0.03) and result["grams"] == pytest.approx(19.30, rel=0.03)
    assert result["supports_needed"] is False


LADDERS = json.loads((BRACKET.parent / "ladders.json").read_text())  # written by client/test/slicer_ladder_test.dart


@pytest.mark.parametrize("known", LADDERS, ids=lambda known: known["printer"])
def test_the_time_sliders_stops_are_accepted(known):
    """The app works the stops out from these figures, so they must be what the server still gives."""
    p = named("/slicer/printers", known["printer"])["id"]
    printer = client.get(f"/slicer/printers/{p}").json()
    order = {"printer": p, "filament": named(f"/slicer/printers/{p}/filaments", known["filament"])["id"], "quality": printer["default_quality"]}
    assert client.get("/slicer/defaults", params=order).json() == known["defaults"] and printer["nozzle_mm"] == known["nozzle_mm"]
    model = send(stl(box()))
    middle = [(min(q[i] for q in printer["outline"]) + max(q[i] for q in printer["outline"])) / 2 for i in (0, 1)]
    slicer = router.get_slicer()
    for name, stops in known["ladders"].items():
        assert len(stops) >= 5, name
        for stop in stops:
            slicer.prepare({**order, "settings": stop, "items": [{"model_id": model, "matrix": at(*middle)}]})  # raises when refused


@pytest.mark.parametrize("shape", ["bracket", "cube"])
@pytest.mark.parametrize("name", LADDERS[0]["ladders"])
def test_every_stop_is_quicker_than_the_one_before(name, shape):
    """And the ladder that saves plastic never takes more of it on the way."""
    data = BRACKET.read_bytes() if shape == "bracket" else stl(box(12, 12, 12))
    done = [slice_it(stop, data=data)[0] for stop in LADDERS[0]["ladders"][name]]
    times, grams = [d["seconds"] for d in done], [d["grams"] for d in done]
    print(f"\nLADDER {name}, {shape}: {[round(t / 60, 1) for t in times]} min, {grams} g")
    assert all(b < a for a, b in zip(times, times[1:])), times
    if name == "leastPlastic":
        assert all(b <= a for a, b in zip(grams, grams[1:])), grams


def config(gcode: str, key: str) -> str:
    return re.search(rf"^; {key} = (.*)$", gcode, re.M)[1]


def test_every_setting_reaches_the_file():
    small = stl(box(20, 20, 6))
    base, plain = slice_it(data=small)

    result, gcode = slice_it({"layer_height_mm": 0.12}, data=small)
    assert result["layers"] > base["layers"] and config(gcode, "initial_layer_print_height") == config(plain, "initial_layer_print_height")
    result, gcode = slice_it({"speed_mm_s": 100}, data=small)
    assert result["seconds"] < base["seconds"]
    assert [float(config(gcode, k)) for k in ("sparse_infill_speed", "outer_wall_speed", "inner_wall_speed")] == [100, 50, 80]
    assert [config(gcode, k) for k in ("initial_layer_speed", "support_speed", "travel_speed")] == ["15", "150", "150"]
    assert slice_it({"walls": 6}, data=small)[0]["grams"] > base["grams"]
    assert slice_it({"infill_percent": 60}, data=small)[0]["grams"] > base["grams"]
    _, gcode = slice_it({"nozzle_c": 205, "bed_c": 50}, data=small)
    assert "M109 S205" in gcode and "M190 S50" in gcode and "S220" not in re.sub(r"^;.*$", "", gcode, flags=re.M)

    on, off = (slice_it({"bed_grip": grip}, data=small) for grip in ("on", "off"))
    assert ";TYPE:Brim" in on[1] and ";TYPE:Brim" not in off[1] and on[0]["grams"] > off[0]["grams"]
    assert config(slice_it({"bed_grip": "auto"}, data=small)[1], "brim_type") == "auto_brim"
    assert ";TYPE:Support" in slice_it({"supports": "on"})[1] and ";TYPE:Support" not in plain


def test_petg_gets_its_own_bed_temperature():
    """Left to itself, Orca's command line takes the numbers for another kind of plate: 60 C."""
    _, gcode = slice_it(filament="Creality Generic PETG", data=stl(box()))
    assert "M109 S255" in gcode and "M190 S80" in gcode


def test_a_filament_with_an_empty_note_does_not_crash_orca():
    """Its profile says "filament_notes": "" where Orca wants a list."""
    result, _ = slice_it(filament="Overture ABS Basic", data=stl(box(12, 8, 30)))
    assert result["seconds"] > 0


def test_a_turned_part_lands_where_it_was_put():
    c, s = math.cos(math.radians(30)), math.sin(math.radians(30))
    _, gcode = slice_it(matrix=[c, -s, 0, 90, s, c, 0, 130, 0, 0, 1, 0], data=stl(box(60, 40, 4)))
    points = printed(gcode)
    corners = [(90 + c * x - s * y, 130 + s * x + c * y) for x in (-30, 30) for y in (-20, 20)]
    for axis in (0, 1):  # the nozzle runs half a line inside the wall
        assert min(p[axis] for p in points) == pytest.approx(min(q[axis] for q in corners), abs=0.4)
        assert max(p[axis] for p in points) == pytest.approx(max(q[axis] for q in corners), abs=0.4)


def test_a_part_right_at_the_edge():
    result, gcode = slice_it(matrix=at(10, 10), data=stl(box()))
    assert result["check"] == "passed" and min(p[0] for p in printed(gcode)) == pytest.approx(0.2, abs=0.1)


def test_the_enders_limits():
    printer = ender()
    assert (printer["max_nozzle_c"], printer["max_bed_c"], printer["limits_confirmed"]) == (260, 100, True)
    assert printer["outline"] == [[0, 0], [220, 0], [220, 220], [0, 220]] and printer["height_mm"] == 250
    assert [q["layer_height_mm"] for q in printer["qualities"]] == [0.12, 0.16, 0.2, 0.24]
    filaments = client.get(f"/slicer/printers/{printer['id']}/filaments").json()
    assert not [f for f in filaments if "PA-CF" in f["type"] or "PA-CF" in f["name"]]
    assert {"PLA", "PETG"} <= {f["type"] for f in filaments}


def test_every_maker_is_read():
    found = client.get("/slicer/printers").json()
    assert len(found) > 950 and len({p["id"] for p in found}) == len(found) and len({p["maker"] for p in found}) > 55
    assert 0.4 < sum(not p["checked"] for p in found) / len(found) < 0.6


@pytest.mark.parametrize(
    "name, check",
    [
        ("Bambu Lab A1 mini 0.4 nozzle", "partial"),  # its own time-lapse and waste moves beside the plate; its own note of the time
        ("Prusa CORE One 0.4 nozzle", "partial"),  # says what fits it in a condition, not a list
        ("Voron 2.4 350 0.4 nozzle", "partial"),  # starts with a macro
        ("Flashforge Adventurer 5M 0.4 Nozzle", "partial"),  # zero in the middle, and leaves the bed's heater to the printer
        ("Creality CR-10 V3 0.4 nozzle", "partial"),  # its first line is beside the plate
    ],
)
def test_other_kinds_of_printer(name, check):
    printer = client.get(f"/slicer/printers/{named('/slicer/printers', name)['id']}").json()
    filaments = client.get(f"/slicer/printers/{printer['id']}/filaments").json()
    middle = [(min(p[i] for p in printer["outline"]) + max(p[i] for p in printer["outline"])) / 2 for i in (0, 1)]
    pla = next(f["name"] for f in filaments if f["type"] == "PLA")
    result, _ = slice_it(matrix=at(*middle), filament=pla, data=stl(box(z=2)), printer=printer)
    assert result["check"] == check and result["seconds"] > 0 and result["grams"] > 0


# --- from the design to the plate ---


def ordered(printer: dict, items: list, filament: str = "Creality Generic PLA", settings=None) -> str:
    """Slices what has been arranged and gives the G-code."""
    body = {"printer": printer["id"], "quality": printer["default_quality"], "settings": settings or {}, "items": items}
    body["filament"] = named(f"/slicer/printers/{printer['id']}/filaments", filament)["id"]
    answer = client.post("/slicer/jobs", json=body)
    assert answer.status_code == 200, answer.text
    address = f"/slicer/jobs/{answer.json()['job_id']}"
    done = wait_for(lambda: (j := client.get(address).json())["state"] not in ("queued", "running") and j, 300)
    assert done["state"] == "done", done
    return client.get(f"{address}/gcode").text


def arranged(printer: dict, models: list, gap: float = 2) -> list:
    items = [{"model_id": m, "matrix": at(0, 0), "keep": False} for m in models]
    answer = client.post("/slicer/arrange", json={"printer": printer["id"], "gap_mm": gap, "items": items})
    assert answer.status_code == 200, answer.text
    return answer.json()["items"]


def send(data: bytes) -> str:
    return client.post("/slicer/models", content=data).json()["model_id"]


def test_two_bodies_of_an_assembly_all_the_way_to_the_file():
    design = Design("slicer-orca")
    made = assembly(design)
    sent = design.send(made["root"])
    printer = ender()
    chosen = [sent[1], sent[3]]  # the turned plate, and a patterned gear that lies on its side in the design
    ways = client.post("/slicer/orient", json={"printer": printer["id"], "model_id": chosen[1]["model_id"]}).json()["candidates"]
    flat = next(w["matrix"] for w in ways if abs(w["matrix"][9]) > 0.999)  # on a face of the gear, whose axis is along Y
    items = [{"model_id": chosen[0]["model_id"], "matrix": at(0, 0)}, {"model_id": chosen[1]["model_id"], "matrix": flat}]
    places = client.post("/slicer/arrange", json={"printer": printer["id"], "gap_mm": 5, "items": items}).json()["items"]
    assert [p["plate"] for p in places] == [0, 0]
    ready = [{"model_id": i["model_id"], "matrix": p["matrix"]} for i, p in zip(items, places)]
    gcode = ordered(printer, ready, settings={"bed_grip": "off"})
    walls, half = np.array(printed(gcode)), float(config(gcode, "outer_wall_line_width")) / 2
    boxes = []
    for item in ready:
        matrix = np.array(item["matrix"]).reshape(3, 4)
        v = corners(item["model_id"]) @ matrix[:, :3].T + matrix[:, 3]
        low, high = v.min(0)[:2], v.max(0)[:2]
        boxes.append((low, high))
        here = walls[((walls > low - 1) & (walls < high + 1)).all(1)]
        assert here.min(0) - half == pytest.approx(low, abs=0.1) and here.max(0) + half == pytest.approx(high, abs=0.1)
    inside = [((walls > low - 0.1) & (walls < high + 0.1)).all(1) for low, high in boxes]
    assert (inside[0] | inside[1]).all()


def only_orca(monkeypatch) -> None:
    monkeypatch.setattr(arrange, "pack", lambda *args: pytest.fail("Orca did not arrange this"))


@pytest.mark.parametrize("gap", [2, 6])
def test_orca_arranges_on_several_plates(monkeypatch, gap):
    only_orca(monkeypatch)
    printer = ender()
    started = time.monotonic()
    places = arranged(printer, [send(BRACKET.read_bytes())] * 40, gap)
    print(f"\nARRANGED 40 brackets in {time.monotonic() - started:.2f} s")
    each = 15 if gap == 2 else 12
    assert max(p["plate"] for p in places) == math.ceil(40 / each) - 1  # each has been checked against the plate and the others already
    for plate in range(max(p["plate"] for p in places) + 1):
        here = [p["matrix"] for p in places if p["plate"] == plate]
        for i, a in enumerate(here):
            for b in here[:i]:
                size = (60, 40) if abs(a[0]) > 0.5 and abs(b[0]) > 0.5 else (0, 0)
                assert abs(a[3] - b[3]) >= size[0] + gap - 0.01 or abs(a[7] - b[7]) >= size[1] + gap - 0.01


@pytest.mark.parametrize("name", ["Anycubic Predator 0.4 nozzle", "Bambu Lab X1 Carbon 0.4 nozzle", "Voron 2.4 350 0.4 nozzle"])
def test_other_plates(monkeypatch, name):
    """A round one with zero in the middle, one with areas kept clear, and a large one: mixed parts, on more than one plate. On the round one
    Orca puts some over the edge, which our check finds, and then our own packer does it."""
    if "Predator" not in name:
        only_orca(monkeypatch)
    printer = client.get(f"/slicer/printers/{named('/slicer/printers', name)['id']}").json()
    size = max(p[0] for p in printer["outline"]) - min(p[0] for p in printer["outline"])
    parts = [send(stl(box(size / 3, size / 5, 5))), send(stl(box(size / 2, size / 9, 5))), send(BRACKET.read_bytes())]
    assert max(p["plate"] for p in arranged(printer, parts * 9)) >= 1


def test_what_orca_cannot_arrange_we_do():
    printer = ender()
    assert arranged(printer, [send(stl(box(219.5, 219.5, 3)))])[0]["plate"] == 0  # Orca wants 5 mm to spare
    assert {p["plate"] for p in arranged(printer, [send(BRACKET.read_bytes())] * 15, gap=0.5)} == {0}


def test_orcas_way_up_for_the_bracket():
    answer = client.post("/slicer/orient", json={"printer": ender()["id"], "model_id": send(BRACKET.read_bytes())}).json()["candidates"]
    assert answer[0]["note"] == "The slicer's own choice" and len(answer) == 4
    data = np.frombuffer(BRACKET.read_bytes()[84:], np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))["v"]
    first = np.array(answer[0]["matrix"]).reshape(3, 4)
    z = data @ first[2, :3] + first[2, 3]
    assert (z.min(), z.max()) == pytest.approx((0, 60), abs=1e-4)  # on end, as measured on 22 December
