"""All the other settings, and printers and filaments of the user's own (docs/slicer-worker-briefs.md, "Added by G1"), with a stand-in for Orca.

The rule that matters most: nothing a client sends gets a printer past the server's own ceiling.
"""

import json

import pytest

from app.slicer import custom, gcode_check, limits, more_settings, router
from app.slicer.words import BODY_MARK, END_MARK, START_MARK
from tests.slicer_support import at, box, stl
from tests.test_slicer_api import by_name, client, finish, orca, order, start, upload  # noqa: F401 (orca is a fixture)

HOT = "over_temperature"


def base_id() -> str:
    return by_name("/slicer/printers", "Square 0.4")["id"]


def mine(**changes) -> dict:
    usual = {
        "base": base_id(), "shape": "rectangle", "width_mm": 300, "depth_mm": 300, "height_mm": 250, "zero": "corner", "nozzle_mm": 0.4,
        "max_nozzle_c": 280, "max_bed_c": 90, "max_speed_mm_s": 120, "max_acceleration_mm_s2": 1500, "confirmed": True,
    }  # fmt: skip
    return {k: v for k, v in (usual | changes).items() if v is not ...}


def refused(answer) -> tuple[str, str]:
    assert answer.status_code in (404, 422), answer.text
    detail = answer.json()["detail"]
    assert detail["message"].endswith(".")
    return detail["code"], detail["field"]


# --- the table of settings ---


def more(**changes) -> dict:
    o = order(**changes)
    return client.post("/slicer/defaults", json={k: o[k] for k in ("printer", "filament", "quality")}).json()["more"]


def test_what_is_offered(orca):
    found = more()
    assert found["outer_wall_speed_mm_s"] == {"value": 25, "low": 1, "high": 200}
    assert found["seam"] == {"value": "aligned", "choices": ["aligned", "aligned_back", "back", "nearest", "random"]}
    assert found["inner_wall_line_mm"]["value"] == 0.44  # 110% of the nozzle
    # Nothing is said of what the profile does not say, and Orca does not take a known value for.
    assert "top_speed_mm_s" not in found and "fan_percent" not in found
    o = order()
    assert client.get("/slicer/defaults", params={k: o[k] for k in ("printer", "filament", "quality")}).json()["more"] == found


def test_our_names_hold_no_program_path_or_text():
    keys = {row.key for row in more_settings.TABLE.values()}
    assert not [k for k in keys if any(word in k for word in ("gcode", "post_process", "script", "path", "file", "host", "notes", "url"))]
    assert not set(more_settings.TABLE) & {"layer_height_mm", "speed_mm_s", "walls", "infill_percent", "nozzle_c", "bed_c", "supports", "bed_grip"}


def test_every_range_is_kept_just_outside(orca):
    o, tried = order(), 0
    for name, can in more().items():
        if "choices" in can:
            wrong = ["", "none", can["choices"][0] + " ", can["choices"][0].upper(), 1, None, ["grid"]]
        else:
            step = 1 if more_settings.TABLE[name].whole else 0.001
            wrong = [can["low"] - step, can["high"] + step, "10", "10; M104 S400", "1\nM104 S400", True, None, [1], {}, 1e400]
        for value in wrong:
            text = json.dumps(o | {"settings": {name: value}})  # 1e400 becomes Infinity
            assert refused(client.post("/slicer/jobs", content=text)) == ("out_of_range", name), value
            tried += 1
    assert tried > 200 and orca.runs == 0


def test_only_what_was_set_is_written(orca):
    finish(start(order(settings={"seam": "back", "support_shape": "normal", "hole_size_mm": 0.2})))
    process, filament = orca.seen["process"], orca.seen["filament"]
    assert (process["seam_position"], process["support_type"]) == ("back", "normal(auto)")
    assert process["xy_hole_compensation"] == "0.1"  # half on each side
    assert "outer_wall_line_width" in process and "xy_contour_compensation" not in process and "filament_retraction_length" not in filament


def test_settings_that_follow_another(orca):
    finish(start(order(settings={"speed_mm_s": 100})))
    assert (orca.seen["process"]["outer_wall_speed"], orca.seen["process"]["inner_wall_speed"]) == ("50", ["80"])
    finish(start(order(settings={"speed_mm_s": 100, "outer_wall_speed_mm_s": 25})))  # its usual value, but asked for
    assert (orca.seen["process"]["outer_wall_speed"], orca.seen["process"]["inner_wall_speed"]) == ("25", ["80"])


def test_a_line_must_be_wider_than_its_layer_is_thick(orca):
    assert refused(client.post("/slicer/jobs", json=order(settings={"infill_line_mm": 0.2}))) == ("out_of_range", "infill_line_mm")
    assert refused(client.post("/slicer/jobs", json=order(settings={"infill_line_mm": 0.3, "layer_height_mm": 0.32}))) == ("out_of_range", "infill_line_mm")
    finish(start(order(settings={"infill_line_mm": 0.3})))


def test_the_fan_that_was_not_set_gives_way():
    for chosen, slow, quick in (({"fan_percent": 40}, "40", "40"), ({"fan_low_percent": 90}, "90", "90"), ({"fan_percent": 60, "fan_low_percent": 10}, "10", "60")):
        filament = {"fan_max_speed": ["80"], "fan_min_speed": ["50"]}
        more_settings.write_filament(filament, chosen)
        assert (filament["fan_min_speed"], filament["fan_max_speed"]) == ([slow], [quick])
    with pytest.raises(Exception, match="cannot be faster"):
        more_settings.check_fans({"fan_percent": 40, "fan_low_percent": 50})


# --- the ceiling ---


def test_no_limits_above_the_ceiling_can_be_made():
    for nozzle, bed in ((301, 60), (400, 60), (260, 121), (float("inf"), 60), (float("nan"), 60), (-1, 60)):
        with pytest.raises(ValueError):
            limits.Limits(nozzle, bed, True)
    assert all(limits.Limits(x.max_nozzle_c, x.max_bed_c, True) for x in (limits.DEFAULT, *limits.CONFIRMED.values()))


ADDRESSES = {
    "/slicer/printer": lambda p: {"printer": p},
    "/slicer/filaments": lambda p: {"printer": p},
    "/slicer/defaults": lambda p: order() | {"printer": p},
    "/slicer/jobs": lambda p: order() | {"printer": p},
    "/slicer/arrange": lambda p: {"printer": p, "items": order()["items"]},
    "/slicer/orient": lambda p: {"printer": p, "model_id": upload()},
}


@pytest.mark.parametrize("address", ADDRESSES)
def test_a_printer_that_may_do_400_c_is_refused_everywhere(orca, address):
    for field, value in (("max_nozzle_c", 400), ("max_nozzle_c", limits.HARDEST_NOZZLE_C + 0.1), ("max_bed_c", limits.HARDEST_BED_C + 0.1)):
        assert refused(client.post(address, json=ADDRESSES[address](mine(**{field: value})))) == (HOT, f"printer.{field}")
    for value in ("260", "Infinity", True, None, [260], 1e400):
        text = json.dumps(ADDRESSES[address](mine(max_nozzle_c=value)))
        assert refused(client.post(address, content=text)) == ("out_of_range", "printer.max_nozzle_c")
    assert orca.runs == 0


def test_400_c_is_refused_for_settings_and_filaments_too(orca):
    printer = mine(max_nozzle_c=300, max_bed_c=120)
    base = order()["filament"]
    for p in (base_id(), printer):
        assert refused(client.post("/slicer/jobs", json=order() | {"printer": p, "settings": {"nozzle_c": 400}})) == (HOT, "nozzle_c")
        for field in ("nozzle_c", "first_layer_nozzle_c", "nozzle_low_c", "nozzle_high_c"):
            for address in ("/slicer/jobs", "/slicer/defaults"):
                answer = client.post(address, json=order() | {"printer": p, "filament": {"base": base, field: 400}})
                assert refused(answer) == (HOT, f"filament.{field}")
        for field in ("bed_c", "first_layer_bed_c"):
            assert refused(client.post("/slicer/jobs", json=order() | {"printer": p, "filament": {"base": base, field: 121}})) == (HOT, f"filament.{field}")
    assert orca.runs == 0


def test_a_filament_keeps_to_its_printers_own_limits(orca):
    base = order()["filament"]
    cool = mine(max_nozzle_c=230, max_bed_c=70)
    for values, field in (({"nozzle_c": 240}, "nozzle_c"), ({"first_layer_nozzle_c": 231}, "first_layer_nozzle_c"), ({"bed_c": 80}, "bed_c")):
        assert refused(client.post("/slicer/jobs", json=order() | {"printer": cool, "filament": {"base": base} | values})) == (HOT, f"filament.{field}")
    assert refused(client.post("/slicer/jobs", json=order() | {"printer": cool, "settings": {"nozzle_c": 231}})) == (HOT, "nozzle_c")
    # 228 C with the profile's own 5 C more for the first layer would be 233: held at the limit.
    finish(start(order() | {"printer": cool, "filament": {"base": base, "nozzle_c": 228}}))
    assert orca.seen["filament"]["nozzle_temperature"] == ["228"] and orca.seen["filament"]["nozzle_temperature_initial_layer"] == ["230"]


@pytest.mark.parametrize("usual, first, asked, then", [(60, 65, 70, 75), (60, 65, 60, 65), (60, 65, 0, 0), (0, 60, 70, 70), (0, 60, 0, 60), (60, 0, 80, 0), (60, 0, 60, 0), (60, 50, 5, 0)])
def test_the_first_layers_bed_when_another_is_set_for_the_print(orca, usual, first, asked, then):
    """The app's own slicer goes by the same rules: `kFirstLayerBeds` in `client/test/slicer_offline_test.dart` has the same figures. Change both."""
    own = {"base": order()["filament"], "bed_c": usual, "first_layer_bed_c": first}
    finish(start(order() | {"filament": own, "settings": {"bed_c": asked}}))
    found = [v if isinstance(v, str) else v[0] for k, v in orca.seen["filament"].items() if k.endswith("_plate_temp_initial_layer")]
    assert set(found) == {str(then)}


def test_the_file_is_checked_against_the_users_printer_and_not_its_base(orca):
    orca.mode("hot")  # writes 400 C whatever it was told
    done = finish(start(order() | {"printer": mine(max_nozzle_c=300)}))
    assert done["error"]["code"] == "unsafe_gcode" and "over the limit of 300 C" in done["error"]["message"]


# --- a printer of the user's own ---


def test_what_the_server_makes_of_it(orca):
    found = client.post("/slicer/printer", json={"printer": mine()}).json()
    assert (found["id"], found["name"]) == ("", "Square 0.4")
    assert found["outline"] == [[0, 0], [300, 0], [300, 300], [0, 300]] and found["height_mm"] == 250
    assert (found["max_nozzle_c"], found["max_bed_c"], found["limits_confirmed"]) == (280, 90, True)
    assert (found["max_speed_mm_s"], found["max_acceleration_mm_s2"]) == (120, 1500)
    assert found["excluded"] == [[[0, 0], [10, 0], [10, 10], [0, 10]]]
    centred = client.post("/slicer/printer", json={"printer": mine(zero="centre")}).json()
    assert centred["outline"][0] == [-150, -150] and centred["excluded"][0][0] == [-150, -150]
    # A hotter printer can use a filament that its base cannot.
    names = {f["name"] for f in client.post("/slicer/filaments", json={"printer": mine()}).json()}
    assert "Hot first layer" in names and "Too hot" not in names
    assert "Hot first layer" not in {f["name"] for f in client.get(f"/slicer/printers/{base_id()}/filaments").json()}
    assert [p["name"] for p in client.get("/slicer/printers").json()].count("Square 0.4") == 1  # it is not kept


def test_a_round_plate(orca):
    found = client.post("/slicer/printer", json={"printer": mine(shape="round", zero="centre", width_mm=200, depth_mm=...)}).json()
    assert len(found["outline"]) == 72 and max(x for x, _ in found["outline"]) == 100 and min(y for _, y in found["outline"]) == -100
    assert refused(client.post("/slicer/printer", json={"printer": mine(shape="round", depth_mm=200)})) == ("bad_request", "printer.depth_mm")


def test_a_smaller_printer_refuses_a_part_that_fits_its_base(orca):
    place = [{"model_id": upload(), "matrix": at(80, 80)}]
    assert finish(start(order(items=place)))["state"] == "done"
    small = mine(width_mm=60, depth_mm=60, height_mm=100)
    assert finish(start(order(items=place) | {"printer": small}))["error"]["code"] == "off_plate"
    low = mine(height_mm=50)
    tall = [{"model_id": upload(stl(box(10, 10, 60))), "matrix": at(50, 50)}]
    assert finish(start(order(items=tall)))["state"] == "done"
    assert finish(start(order(items=tall) | {"printer": low}))["error"]["code"] == "too_tall"


def test_what_orca_gets(orca):
    finish(start(order() | {"printer": mine(max_speed_mm_s=30), "items": [{"model_id": upload(), "matrix": at(280, 280)}]}))
    machine, process = orca.seen["machine"], orca.seen["process"]
    assert machine["printable_area"] == ["0x0", "300x0", "300x300", "0x300"] and machine["printable_height"] == "250"
    assert machine["name"] == "Square 0.4" and machine["machine_max_speed_x"] == ["30"]
    assert "G28" in machine["machine_start_gcode"]  # the base's
    assert process["support_speed"] == process["skirt_speed"] == process["sparse_infill_speed"] == "30"  # were 150, not mentioned, and 50
    assert not [k for k, v in (machine | process | orca.seen["filament"]).items() if v == ""]


def test_where_the_bed_is_probed_moves_with_the_zero_point(orca):
    own = custom.read_printer(mine(zero="centre"))
    base = {"bed_mesh_min": "10,10", "bed_mesh_max": ["290", "310"], "nozzle_diameter": ["0.4"]}
    made = custom.machine(base, own, 0.4, [[0, 0], [300, 0], [300, 300], [0, 300]], [])
    assert (made["bed_mesh_min"], made["bed_mesh_max"]) == ("-140,-140", ["140", "150"])


def test_a_share_that_orca_reads_as_a_speed(orca):
    slow, quick = (custom.read_printer(mine(max_speed_mm_s=v)) for v in (30, 300))
    said = {"initial_layer_speed": "35%", "support_interface_speed": ["100%"], "internal_bridge_speed": "150%", "small_perimeter_speed": "50%"}
    made = custom.process(said, slow, 0.4)
    assert [made[k] for k in said] == ["30", ["30"], "100%", "50%"]
    assert custom.process(said, quick, 0.4)["initial_layer_speed"] == "35%"


def test_another_nozzle_scales_the_lines_and_layers(orca):
    found = client.post("/slicer/printer", json={"printer": mine(nozzle_mm=0.6)}).json()
    usual = next(q for q in found["qualities"] if q["id"] == found["default_quality"])
    assert usual["layer_height_mm"] == 0.3 and usual["name"].startswith("0.30mm")
    finish(start(order() | {"printer": mine(nozzle_mm=0.6), "items": [{"model_id": upload(), "matrix": at(150, 150)}]}))
    assert orca.seen["machine"]["nozzle_diameter"] == ["0.6"] and orca.seen["process"]["outer_wall_line_width"] == "0.6"
    assert orca.seen["process"]["inner_wall_line_width"] == "110%"
    finish(start(order() | {"printer": mine(nozzle_mm=0.2), "items": [{"model_id": upload(), "matrix": at(150, 150)}]}))
    assert orca.seen["filament"]["filament_max_volumetric_speed"] == ["3"]


@pytest.mark.parametrize(
    "changes, field",
    [
        ({"confirmed": ...}, "printer.confirmed"),
        ({"confirmed": "yes"}, "printer.confirmed"),
        ({"confirmed": 1}, "printer.confirmed"),
        ({"max_nozzle_c": ...}, "printer.max_nozzle_c"),
        ({"height_mm": ...}, "printer.height_mm"),
        ({"machine_start_gcode": "M104 S400"}, "printer"),
        ({"post_process": "rm -rf /"}, "printer"),
        ({"name": "mine"}, "printer"),
        ({"base": ...}, "printer.base"),
        ({"base": {"id": 1}}, "printer.base"),
        ({"shape": "star"}, "shape"),
        ({"zero": 0}, "zero"),
    ],
)
def test_a_printer_that_is_not_as_agreed(orca, changes, field):
    assert refused(client.post("/slicer/printer", json={"printer": mine(**changes)}))[1] == field


def test_every_field_is_kept_to_its_range(orca):
    for name, (low, high) in custom.PRINTER_RANGES.items():
        for value in (low - 0.001, high + 0.001, str(low), None, True):
            assert refused(client.post("/slicer/printer", json={"printer": mine(**{name: value})}))[1] == f"printer.{name}"
    base = order()["filament"]
    for name, (low, high) in custom.FILAMENT_RANGES.items():
        for value in (low - 1, high + 1, str(low), None, True, "20;M104 S400"):
            answer = client.post("/slicer/defaults", json=order() | {"filament": {"base": base, name: value}})
            assert refused(answer)[1] == f"filament.{name}"


# --- a filament of the user's own ---


def test_a_filament_of_ones_own(orca):
    base = order()["filament"]
    own = {"base": base, "nozzle_c": 210, "bed_c": 50, "density_g_cm3": 1.3, "max_flow_mm3_s": 8, "retraction_mm": 2, "fan_percent": 30, "flow_percent": 95}
    found = client.post("/slicer/defaults", json=order() | {"filament": own}).json()
    assert (found["settings"]["nozzle_c"], found["settings"]["bed_c"], found["filament_g_cm3"], found["max_flow_mm3_s"]) == (210, 50, 1.3, 8)
    assert found["more"]["retraction_mm"]["value"] == 2 and found["more"]["flow_percent"]["value"] == 95
    finish(start(order() | {"filament": own}))
    filament = orca.seen["filament"]
    assert filament["nozzle_temperature"] == ["210"] and filament["nozzle_temperature_initial_layer"] == ["215"]
    assert filament["hot_plate_temp"] == ["50"] and filament["hot_plate_temp_initial_layer"] == ["55"]
    assert filament["filament_retraction_length"] == "2" and filament["filament_flow_ratio"] == "0.95"
    assert not [k for k, v in filament.items() if v == ""]


def test_a_filament_that_is_not_as_agreed(orca):
    base = order()["filament"]
    for own in ({"nozzle_c": 210}, {"base": "nonsense"}, {"base": {"base": base}}):
        assert refused(client.post("/slicer/jobs", json=order() | {"filament": own}))[0] == "unknown_filament"
    for extra in ("filament_start_gcode", "name", "type", "confirmed"):
        assert refused(client.post("/slicer/jobs", json=order() | {"filament": {"base": base, extra: "M104 S400"}})) == ("bad_request", "filament")
    assert refused(client.post("/slicer/jobs", json=order() | {"filament": {"base": base, "nozzle_low_c": 240, "nozzle_high_c": 200}}))[0] == "out_of_range"


def test_the_makers_code_can_be_read(orca):
    found = client.get(f"/slicer/printers/{base_id()}/code").json()
    assert "G28" in found["start"] and "M104 S0" in found["end"]
    assert client.get("/slicer/printers/nonsense/code").status_code == 404


def test_bad_requests(orca):
    for address in ("/slicer/printer", "/slicer/filaments", "/slicer/defaults"):
        for text in ("[]", "1", "{", '{"printer": 5}', "{}"):
            assert client.post(address, content=text).status_code in (404, 422)
    assert {"slicer.settings", "slicer.custom"} <= set(client.get("/health").json()["api_features"])


# --- the file check ---

SQUARE = [[0, 0], [100, 0], [100, 100], [0, 100]]
START = "G28\nM190 S60\nM109 S200\nG90\nM83"
END = "M104 S0\nM140 S0"
GOOD = "G1 X50 Y50 Z0.2 F3000\nG1 X60 Y50 E1"


def check(body: str = GOOD, start: str = START, end: str = END, **options):
    text = f"{START_MARK}\n{start}\n{BODY_MARK}\n{body}\n{END_MARK}\n{end}\n"
    return gcode_check.check(text.splitlines(True), SQUARE, 100, 260, 100, **options)


@pytest.mark.parametrize(
    "start, end, what",
    [
        (START + "\nM568 P0 S400 R400 A2", END, "M568"),
        (START + "\nM303 E0 S240 C8", END, "M303"),
        (START + "\nM141 S90", END + "\nM141 S0", "chamber to 90 C"),
        (START + "\nM191 S90", END + "\nM141 S0", "chamber to 90 C"),
        (START + "\nM141 S50", END, "heater on"),
        (START + "\nSET_HEATER_TEMPERATURE HEATER=chamber TARGET=90", END + "\nTURN_OFF_HEATERS", "chamber to 90 C"),
        (START + "\nSTART_PRINT CHAMBER_TEMP=90", END, "chamber to 90 C"),
    ],
)
def test_other_heaters(start, end, what):
    report = check(start=start, end=end)
    assert report.verdict == "failed" and any(what in p for p in report.problems), report.problems


def test_a_chamber_that_is_looked_after_passes():
    assert check(start=START + "\nM141 S50\nM191 S50", end=END + "\nM141 S0").verdict == "passed"
    assert check(start=START + "\nSET_HEATER_TEMPERATURE HEATER=chamber TARGET=50", end=END + "\nTURN_OFF_HEATERS").verdict == "passed"


def test_speed():
    assert check(fastest=50).verdict == "passed"  # F3000 is 50 mm/s
    report = check(GOOD + "\nG1 F3600\nG1 X50", fastest=50)
    assert any("60 mm/s, faster than the 50" in p for p in report.problems)
    assert check(GOOD + "\nG1 E-1 F3600", fastest=50).verdict == "passed"  # only the filament moves
    assert check(start=START + "\nG1 X10 Y10 Z5 F9000", fastest=50).verdict == "passed"  # the maker's


def test_code_written_for_another_plate():
    beyond = START + "\nG1 X10 Y145 Z0.3 F1500 E5"
    assert check(start=beyond).verdict == "partial"  # a maker's own printer: a waste chute, perhaps
    report = check(start=beyond, strict=True)
    assert report.verdict == "failed" and "based on" in gcode_check.explain(report.problems)
    lift = "G91\nG1 Z10 F600\nG90\n" + END
    top = GOOD + "\nG1 Z98"
    assert check(top, end=lift, strict=True).verdict == "partial"
    assert check(top, end=lift.replace("Z10", "Z30"), strict=True).verdict == "failed"
    assert check(top, end="G1 X50 Y-5\n" + END, strict=True).verdict == "failed"


@pytest.fixture(autouse=True, scope="module")
def tidy():
    yield
    router.reset()
