"""Slicing for real, with OrcaSlicer. Skipped where it is not installed (`backend/install_orca.sh`), unless DIDSA_REQUIRE_SLICER=1 (CI)."""

import math
import os
import re
import time

import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.slicer import engine, router
from tests.slicer_support import BRACKET, KEY, at, box, stl, wait_for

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
