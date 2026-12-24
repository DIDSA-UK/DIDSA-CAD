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
from app.slicer import arrange, engine, gcode_check, jobs, more_settings, router, settings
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
            "printer": printer.get("sent") or printer["id"],
            "filament": filament if isinstance(filament, dict) else named(f"/slicer/printers/{printer['id']}/filaments", filament)["id"],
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
    usual = client.get("/slicer/defaults", params=order).json()
    assert usual.pop("more")  # which the ladders do not use
    assert usual == known["defaults"] and printer["nozzle_mm"] == known["nozzle_mm"]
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


# What each of these comes to in the file, from its outside walls: how many separate outlines there are at that height.
JOINED = {
    "a face": (5, 1), "an upright edge": (5, 2), "an edge on a base": (5, 2), "overlapping": (5, 1), "one inside": (5, 1), "the same twice": (5, 1),
    "pin, no room": (5, 1), "pin, 0.2 of room": (5, 3), "ball, no room": (12, 1), "ball, 0.2 of room": (12, 3), "apart": (5, 2),
}  # fmt: skip


@pytest.mark.parametrize("name", JOINED)
def test_solids_joined_into_one_object_are_filled_once(name, tmp_path):
    """Solid all through, so that the plastic is the volume: less where something is left hollow, more where it is printed twice."""
    from app.document import solid_joiner, solid_mesher
    from tests.test_slicer_join import SHAPES, mesh_volume

    solids, _, _ = SHAPES[name]
    corners_, _ = solid_joiner.join(solids, tmp_path / "own.stl")
    corners_[..., 2] -= corners_[..., 2].min()
    solid_mesher.write_placed(corners_, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0], tmp_path / "whole.stl")
    result, gcode = slice_it({"infill_percent": 100, "supports": "off", "bed_grip": "off"}, data=(tmp_path / "whole.stl").read_bytes())
    # The skirt and the line drawn first are not in the part.
    mm3, layers = plastic(gcode)
    assert result["check"] == "passed"
    assert mm3 == pytest.approx(mesh_volume(corners_), rel=0.02)
    height, outlines = JOINED[name]
    assert len(layers) == round(corners_[..., 2].max() / 0.2)
    assert layers[round(height / 0.2) - 1] == outlines


def plastic(gcode: str) -> tuple[float, list[int]]:
    """How much is printed of the parts themselves, and how many outside walls each layer has."""
    total, layers, kind, wall = 0.0, [], "", False
    for line in gcode.splitlines():
        if line.startswith(";LAYER_CHANGE"):
            layers.append(0)
        elif line.startswith(";TYPE:"):
            kind, wall = line[6:].strip(), False
        elif line.startswith("G1 ") and layers and kind not in ("Skirt", "Custom", ""):
            words = dict(re.findall(r"([XYE])(-?[\d.]+)", line.split(";")[0]))
            if float(words.get("E", 0)) > 0 and ("X" in words or "Y" in words):
                total += float(words["E"]) * math.pi * 1.75**2 / 4
                if kind == "Outer wall" and not wall:
                    layers[-1], wall = layers[-1] + 1, True
            elif "X" in words or "Y" in words:
                wall = False  # the next one begins
    return total, layers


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


# --- all the other settings, and printers and filaments of the user's own (G1) ---


def own_printer(**changes) -> dict:
    """What `slice_it` takes, for a made-up printer based on the Ender. Its `id` is the Ender's, to look filaments up by."""
    base = ender()
    sent = {
        "base": base["id"], "shape": "rectangle", "width_mm": 300, "depth_mm": 300, "height_mm": 300, "zero": "corner", "nozzle_mm": 0.4,
        "max_nozzle_c": 280, "max_bed_c": 110, "max_speed_mm_s": 120, "max_acceleration_mm_s2": 1000, "confirmed": True,
    } | changes  # fmt: skip
    found = client.post("/slicer/printer", json={"printer": sent})
    assert found.status_code == 200, found.text
    return found.json() | {"id": base["id"], "sent": sent}


def corner_of(printer: dict) -> list:
    """The bracket (60 x 40) in the far corner."""
    return at(max(x for x, _ in printer["outline"]) - 34, max(y for _, y in printer["outline"]) - 24)


def test_a_made_up_printer_prints_at_its_far_corner_and_the_ender_refuses():
    big = own_printer()
    result, gcode = slice_it(matrix=corner_of(big), printer=big, filament="Creality Generic PLA")
    walls = printed(gcode)
    assert result["check"] == "passed" and max(x for x, _ in walls) > 294 and max(y for _, y in walls) > 294
    model = client.post("/slicer/models", content=BRACKET.read_bytes()).json()["model_id"]
    e = ender()
    order = {
        "printer": e["id"],
        "filament": named(f"/slicer/printers/{e['id']}/filaments", "Creality Generic PLA")["id"],
        "quality": e["default_quality"],
        "items": [{"model_id": model, "matrix": corner_of(big)}],
    }
    address = f"/slicer/jobs/{client.post('/slicer/jobs', json=order).json()['job_id']}"
    done = wait_for(lambda: (j := client.get(address).json())["state"] not in ("queued", "running") and j, 60)
    assert done["error"]["code"] == "off_plate"


@pytest.mark.parametrize("changes", [{"nozzle_mm": 0.6}, {"nozzle_mm": 0.25}, {"max_speed_mm_s": 25}, {"zero": "centre"}, {"width_mm": 160, "depth_mm": 160}])
def test_other_made_up_printers(changes):
    printer = own_printer(**changes)
    result, gcode = slice_it(settings={"speed_mm_s": printer["max_speed_mm_s"]}, matrix=corner_of(printer), printer=printer)
    assert result["check"] == "passed"
    assert f"; nozzle_diameter = {printer['nozzle_mm']:g}\n" in gcode


def test_a_plate_that_the_bases_start_code_leaves_is_refused():
    with pytest.raises(AssertionError, match="based on"):
        printer = own_printer(width_mm=120, depth_mm=120)
        slice_it(matrix=at(60, 60), printer=printer)


def test_a_filament_of_ones_own_reaches_the_file():
    base = named(f"/slicer/printers/{ender()['id']}/filaments", "Creality Generic PLA")["id"]
    own = {"base": base, "nozzle_c": 205, "first_layer_nozzle_c": 215, "bed_c": 45, "first_layer_bed_c": 50, "density_g_cm3": 2.48, "retraction_mm": 1.5}
    data = stl(box(20, 20, 5))
    result, gcode = slice_it(filament=own, data=data)
    usual, _ = slice_it(data=data)
    assert result["check"] == "passed" and "M109 S215" in gcode and "M104 S205" in gcode and "M190 S50" in gcode and "M140 S45" in gcode
    assert result["grams"] == pytest.approx(2 * usual["grams"], rel=0.02)


@pytest.mark.parametrize("usual, start", [(0, 60), (60, 0), (0, 0)])
def test_a_cold_bed_on_one_side_of_the_first_layer(usual, start):
    base = named(f"/slicer/printers/{ender()['id']}/filaments", "Creality Generic PLA")["id"]
    own = {"base": base, "bed_c": usual, "first_layer_bed_c": start}
    result, gcode = slice_it(filament=own, data=stl(box(20, 20, 5)))
    heats = [float(c) for c in re.findall(r"^M1[49]0 S([\d.]+)", gcode, re.M)]
    assert result["check"] == "passed" and max(heats) == max(usual, start)
    begins = gcode.index("G1 Z")
    assert f"M140 S{usual}" in gcode[begins:] or usual == start


@pytest.mark.parametrize("name, fastest", [("Sovol SV01 0.4 nozzle", 30), ("Creality CR-10 SE 0.4 nozzle", 60)])
def test_a_slow_printer_whose_base_writes_speeds_as_a_share(name, fastest):
    base = named("/slicer/printers", name)
    has = client.get(f"/slicer/printers/{base['id']}").json()
    xs, ys = [x for x, _ in has["outline"]], [y for _, y in has["outline"]]
    printer = own_printer(base=base["id"], width_mm=max(xs), depth_mm=max(ys), height_mm=has["height_mm"], max_speed_mm_s=fastest) | {"id": base["id"]}
    filament = next(f["name"] for f in client.get(f"/slicer/printers/{base['id']}/filaments").json() if "PLA" in f["name"])
    result, _ = slice_it(settings={"supports": "on"}, matrix=at(max(xs) / 2, max(ys) / 2), printer=printer, filament=filament)
    assert result["check"] in ("passed", "partial")


@pytest.mark.parametrize("nozzle, base", [(1.0, None), (1.1, None), (1.2, None), (1.2, "Creality CR-10 V2 0.4 nozzle"), (1.0, "Creality CR-10 V2 0.4 nozzle")])
def test_supports_from_a_wide_nozzle(nozzle, base):
    printer = own_printer(nozzle_mm=nozzle)
    if base:
        other = named("/slicer/printers", base)["id"]
        printer = own_printer(nozzle_mm=nozzle, base=other) | {"id": other}
    assert ";TYPE:Support" in slice_it(settings={"supports": "on"}, matrix=at(150, 150), printer=printer)[1]


def test_the_outline_makes_room_for_the_gap_round_the_part():
    near = {"bed_grip": "on", "brim_width_mm": 5, "skirt_loops": 1, "skirt_distance_mm": 2, "brim_gap_mm": 2}
    result, _ = slice_it(settings=near, matrix=at(18.6, 110), data=stl(box(20, 20, 5)))
    assert result["check"] == "passed"


def test_as_many_top_layers_as_said_when_the_layers_get_thinner():
    data = stl(box(20, 20, 6))
    offers = client.get("/slicer/defaults", params={"printer": ender()["id"], "filament": named(f"/slicer/printers/{ender()['id']}/filaments", "Creality Generic PLA")["id"], "quality": ender()["default_quality"]}).json()["more"]
    assert offers["top_layers"]["least_mm"] == 0.8 and offers["top_layers"]["value"] == 4
    _, usual = slice_it({"layer_height_mm": 0.1}, data=data)
    _, four = slice_it({"layer_height_mm": 0.1, "top_layers": 4, "bottom_layers": 3}, data=data)

    def solid(gcode: str) -> int:
        return sum(any(f";TYPE:{kind}" in layer for kind in ("Top surface", "Bottom surface", "Internal solid infill")) for layer in gcode.split(";LAYER_CHANGE")[1:])

    assert solid(four) == 7 and solid(usual) > 7


@pytest.fixture(scope="module")
def test_part(tmp_path_factory):
    """Small, and with something for every setting to show in: a slab with a hole, and a roof that needs supports from both the plate and the slab."""
    from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
    from OCC.Core.BRepMesh import BRepMesh_IncrementalMesh
    from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakeCylinder
    from OCC.Core.gp import gp_Ax2, gp_Dir, gp_Pnt
    from OCC.Core.StlAPI import StlAPI_Writer

    def block(x, y, z, *size):
        return BRepPrimAPI_MakeBox(gp_Pnt(x, y, z), *map(float, size)).Shape()

    shape = BRepAlgoAPI_Fuse(block(0, 0, 0, 24, 16, 3), block(0, 0, 3, 4, 16, 6)).Shape()
    shape = BRepAlgoAPI_Fuse(shape, block(0, 0, 9, 32, 16, 1.6)).Shape()
    shape = BRepAlgoAPI_Cut(shape, BRepPrimAPI_MakeCylinder(gp_Ax2(gp_Pnt(12, 8, -1), gp_Dir(0, 0, 1)), 3.0, 5.0).Shape()).Shape()
    BRepMesh_IncrementalMesh(shape, 0.01).Perform()
    path = tmp_path_factory.mktemp("part") / "part.stl"
    writer = StlAPI_Writer()
    writer.SetASCIIMode(False)
    writer.Write(shape, str(path))
    return path


def moves_of(path, more: dict, folder) -> list[str]:
    """What the printer would do, without Orca's comments: sliced directly, since the server does one job at a time."""
    library = router.get_slicer().library
    printer = library.printer(ender()["id"])
    qualities, default = library.qualities(printer)
    filament = next(f for f in library.filaments(printer) if f.name == "Creality Generic PLA")
    chosen = jobs.chosen_profiles(library, printer, filament, next(q for q in qualities if q.id == default))
    given = {"supports": "on", "bed_grip": "on", "walls": 2} | more
    ready = settings.build(chosen, settings.read(given, settings.defaults(chosen), printer, chosen), printer.limits)
    folder.mkdir()
    for kind in ("machine", "process", "filament"):
        data = getattr(ready, kind)
        assert kind == "machine" or not [k for k, v in data.items() if v == "" and k in {row.key for row in more_settings.TABLE.values()}]
        (folder / f"{kind}.json").write_text(json.dumps(data))
    from app.slicer import models

    part = folder / "part.stl"
    models.write_moved(path, np.array(at(95, 100), float).reshape(3, 4), part)
    gcode, _ = engine.run(engine.find(), folder, [part], time.monotonic() + 120, 2 << 30, lambda: False)
    lines = gcode.read_text().splitlines()
    report = gcode_check.check(lines, printer.outline, printer.height_mm, 260, 100)
    assert report.verdict == "passed", report.problems
    return [line.split(";")[0].strip() for line in lines if line[:1] in "GM" and not line.startswith("M73")]


# Both ways from the profile's own value: far enough to show, near enough to be a print. For the rest, one word each way.
EACH_WAY = {
    "outer_wall_speed_mm_s": (12, 60), "inner_wall_speed_mm_s": (20, 80), "solid_infill_speed_mm_s": (20, 80), "top_speed_mm_s": (15, 60), "support_speed_mm_s": (40, 200),
    "bridge_speed_mm_s": (12, 50), "first_layer_speed_mm_s": (10, 30), "travel_speed_mm_s": (80, 250), "acceleration_mm_s2": (100, 300), "outer_wall_acceleration_mm_s2": (100, 300),
    "first_layer_acceleration_mm_s2": (100, 300), "first_layer_height_mm": (0.12, 0.3), "outer_wall_line_mm": (0.35, 0.6), "inner_wall_line_mm": (0.35, 0.6), "infill_line_mm": (0.35, 0.6),
    "top_line_mm": (0.35, 0.6), "first_layer_line_mm": (0.4, 0.7), "top_layers": (1, 8), "bottom_layers": (1, 6), "infill_pattern": ("grid", "gyroid"), "infill_overlap_percent": (5, 45),
    "seam": ("back", "random"), "wall_order": ("outer_first", "inner_outer_inner"), "top_smoothing": ("last", "all"), "hole_size_mm": (-0.3, 0.3), "outer_size_mm": (-0.3, 0.3),
    "first_layer_shrink_mm": (0.1, 0.3), "closed_gap_mm": (0, 0.3), "support_shape": ("normal",), "support_from_plate_only": ("on",), "support_angle_deg": (10, 60), "support_gap_mm": (0, 0.6),
    "support_gap_below_mm": (0, 0.6), "support_side_gap_mm": (0.1, 1.5), "brim_width_mm": (2, 9), "brim_gap_mm": (0, 0.8), "skirt_loops": (0, 3), "skirt_distance_mm": (1, 6),
    "fan_percent": (20, 60), "fan_low_percent": (10, 50), "bridge_fan_percent": (), "fan_off_layers": (0, 5), "layer_time_s": (0, 30), "retraction_mm": (1, 7),
    "retraction_speed_mm_s": (20, 90), "lift_mm": (0, 1), "flow_percent": (90, 110),
}  # fmt: skip


def test_the_table_of_settings_is_complete():
    assert set(EACH_WAY) == set(more_settings.TABLE)


@pytest.mark.parametrize("name", [name for name, ways in EACH_WAY.items() if ways])
def test_each_of_the_other_settings_reaches_the_file(name, test_part, tmp_path):
    from concurrent.futures import ThreadPoolExecutor

    part = BRACKET if name == "support_angle_deg" else test_part  # which has slopes
    if name == "closed_gap_mm":
        part = tmp_path / "row.stl"
        part.write_bytes(row_of_blocks())
    ways = [{}, *({name: value} for value in EACH_WAY[name])]
    with ThreadPoolExecutor(3) as pool:
        files = list(pool.map(lambda i: moves_of(part, ways[i], tmp_path / str(i)), range(len(ways))))
    assert len({"\n".join(file) for file in files}) == len(ways)


GAPS = (0.05, 0.2, 0.4)


def row_of_blocks(gaps=GAPS, high=3.0) -> bytes:
    """Blocks of 8 by 8 side by side in one model, with these gaps between them."""
    faces, x = [], -(8 * (len(gaps) + 1) + sum(gaps)) / 2
    for gap in (*gaps, 0):
        faces += [[(px + x + 4, py, pz) for px, py, pz in face] for face in box(8, 8, high)]
        x += 8 + gap
    return stl(faces)


PLAIN = {"supports": "off", "bed_grip": "off"}


@pytest.mark.parametrize(("closed", "pieces"), [(None, 3), (0, 4), (0.1, 3), (0.3, 2), (0.5, 1), (1, 1)])
def test_gaps_up_to_the_setting_are_closed_and_no_others(closed, pieces):
    """The usual value of 0.098 closes the gap of 0.05 and leaves those of 0.2 and 0.4."""
    _, gcode = slice_it(PLAIN | ({} if closed is None else {"closed_gap_mm": closed}), data=row_of_blocks())
    assert set(plastic(gcode)[1]) == {pieces}


@pytest.mark.parametrize(("closed", "outlines"), [(0, 3), (0.05, 3), (0.3, 1)])
def test_a_pin_in_its_hole_with_room_all_round(closed, outlines):
    """0.1 mm on each side. Apart: the block, its hole and the pin. Set to that very 0.1, Orca joins them at a single spot."""
    data = (BRACKET.parent / "joined" / "pin-0.2-of-room.stl").read_bytes()
    _, gcode = slice_it(PLAIN | {"closed_gap_mm": closed}, data=data)
    assert plastic(gcode)[1][24] == outlines


def test_nothing_closes_the_gap_between_two_parts_of_the_plate():
    printer, block = ender(), send(stl(box(8, 8, 3)))
    gcode = ordered(printer, [{"model_id": block, "matrix": at(100 + x, 110)} for x in (0, 8.2)], settings=PLAIN | {"closed_gap_mm": 1})
    assert set(plastic(gcode)[1]) == {2}


def test_the_usual_closed_gap_and_its_range():
    printer = ender()
    filament = named(f"/slicer/printers/{printer['id']}/filaments", "Creality Generic PLA")["id"]
    more = client.get("/slicer/defaults", params={"printer": printer["id"], "filament": filament, "quality": printer["default_quality"]}).json()["more"]
    assert more["closed_gap_mm"] == {"value": 0.098, "low": 0, "high": 1}


def test_the_bridge_fan_reaches_the_file(test_part, tmp_path):
    slow = {"fan_percent": 20, "fan_low_percent": 20}
    files = ["\n".join(moves_of(test_part, slow | {"bridge_fan_percent": v}, tmp_path / str(v))) for v in (20, 90)]
    assert "M106 S229" in files[1] and "M106 S229" not in files[0]  # 90% of 255


def test_hole_and_outer_size_are_across(tmp_path):
    """20 by 20 with a hole of 10 by 10. How wide each comes out, from the middle of the outer wall's line."""
    outer, inner = [(-10, -10), (10, -10), (10, 10), (-10, 10)], [(-5, -5), (5, -5), (5, 5), (-5, 5)]
    faces = []
    for i in range(4):
        (a, b), (c, d) = (outer[i], outer[(i + 1) % 4]), (inner[i], inner[(i + 1) % 4])
        for quad in ([(*a, 0), (*b, 0), (*b, 3), (*a, 3)], [(*d, 0), (*c, 0), (*c, 3), (*d, 3)], [(*a, 3), (*b, 3), (*d, 3), (*c, 3)], [(*b, 0), (*a, 0), (*c, 0), (*d, 0)]):
            faces += [(quad[0], quad[1], quad[2]), (quad[0], quad[2], quad[3])]
    path = tmp_path / "ring.stl"
    path.write_bytes(stl(faces))

    def widths(more: dict, folder: str) -> tuple[float, float]:
        spots = []
        moves = moves_of(path, {"supports": "off", "bed_grip": "off", "infill_percent": 0} | more, tmp_path / folder)
        x = y = 0.0
        for line in moves:
            words = dict(re.findall(r"([XYE])(-?[\d.]+)", line))
            before, x, y = (x, y), float(words.get("X", x)), float(words.get("Y", y))
            if float(words.get("E", 0)) > 0 and before[0] == x and abs(before[1] - y) > 5:
                spots.append(x - 95)
        return 2 * max(spots), 2 * min(abs(s) for s in spots)

    usual, larger = widths({}, "a"), widths({"hole_size_mm": 0.4, "outer_size_mm": 0.6}, "b")
    assert larger[0] - usual[0] == pytest.approx(0.6, abs=0.03)
    assert larger[1] - usual[1] == pytest.approx(0.4, abs=0.03)
