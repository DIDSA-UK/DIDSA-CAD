"""The `/slicer` API with a stand-in for OrcaSlicer (`slicer_support.FakeOrca`): lists, checks, every error code, the queue and clearing up."""

import json
import os
import threading

import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.slicer import jobs, limits, router
from tests.slicer_support import KEY, FakeOrca, alive, at, box, stl, wait_for

client = TestClient(app, headers=KEY)


@pytest.fixture
def orca(tmp_path, monkeypatch):
    fake = FakeOrca(tmp_path / "orca")
    monkeypatch.setenv("ORCA_SLICER_DIR", str(fake.folder))
    router.reset()
    yield fake
    router.reset()


def by_name(address: str, name: str) -> dict:
    return next(item for item in client.get(address).json() if item["name"] == name)


def upload(data: bytes | None = None) -> str:
    answer = client.post("/slicer/models", content=data or stl(box()))
    assert answer.status_code == 200, answer.text
    return answer.json()["model_id"]


def order(printer: str = "Square 0.4", **changes) -> dict:
    p = by_name("/slicer/printers", printer)["id"]
    filament = "Plastic" if printer.startswith("Square") else "General PETG"
    return {
        "printer": p,
        "filament": by_name(f"/slicer/printers/{p}/filaments", filament)["id"],
        "quality": client.get(f"/slicer/printers/{p}").json()["default_quality"],
        "settings": {},
        "items": [{"model_id": upload(), "matrix": at(50, 50) if printer.startswith("Square") else at(0, 0)}],
        **changes,
    }


def start(request: dict) -> str:
    answer = client.post("/slicer/jobs", json=request)
    assert answer.status_code == 200, answer.text
    return answer.json()["job_id"]


def state(job: str) -> str:
    return client.get(f"/slicer/jobs/{job}").json()["state"]


def finish(job: str) -> dict:
    wait_for(lambda: state(job) not in ("queued", "running"))
    return client.get(f"/slicer/jobs/{job}").json()


def refused(request, code: str, status: int = 422) -> dict:
    answer = client.post("/slicer/jobs", json=request)
    detail = answer.json()["detail"]
    assert (answer.status_code, detail["code"]) == (status, code), answer.text
    assert set(detail) == {"code", "message", "field"} and detail["message"].endswith(".")
    return detail


def refused_later(request, code: str) -> dict:
    """What only the job finds out: the order itself is answered at once."""
    done = finish(start(request))
    assert (done["state"], done["result"], done["error"]["code"]) == ("failed", None, code), done
    assert set(done["error"]) == {"code", "message", "field"} and done["error"]["message"].endswith(".")
    return done["error"]


# --- with and without a slicer ---


def test_without_orca(monkeypatch, tmp_path):
    for folder in ("", str(tmp_path)):
        monkeypatch.setenv("ORCA_SLICER_DIR", folder)
        assert "slicer" not in client.get("/health").json()["api_features"]
        info = client.get("/slicer/info").json()
        assert info["available"] is False and info["engine"] == "OrcaSlicer"
        for method, address in [("GET", "printers"), ("GET", "printers/x"), ("GET", "printers/x/filaments"), ("GET", "defaults"), ("POST", "models"),
                                ("POST", "jobs"), ("POST", "arrange"), ("POST", "orient"), ("GET", "jobs/x"), ("GET", "jobs/x/gcode"), ("DELETE", "jobs/x"),
                                ("POST", "jobs/x/hurry")]:  # fmt: skip
            answer = client.request(method, f"/slicer/{address}", **({"json": {}} if method == "POST" else {}))
            assert answer.status_code == 503 and answer.json()["detail"]["code"] == "not_installed", address


def test_with_orca(orca):
    assert {"slicer", "slicer.send", "slicer.background", "slicer.model_files"} <= set(client.get("/health").json()["api_features"])
    assert client.get("/slicer/info").json() == {
        "available": True,
        "engine": "OrcaSlicer",
        "version": "9.9.9",
        "licence": "AGPL-3.0",
        "source_url": "https://github.com/OrcaSlicer/OrcaSlicer/tree/v9.9.9",
    }


def test_no_key_is_refused(orca):
    with TestClient(app) as nobody:
        for method, address in [("GET", "info"), ("GET", "printers"), ("POST", "models"), ("POST", "jobs"), ("POST", "arrange"), ("POST", "orient"),
                                ("GET", "jobs/x/gcode"), ("DELETE", "jobs/x"), ("POST", "jobs/x/hurry")]:  # fmt: skip
            assert nobody.request(method, f"/slicer/{address}").status_code == 401, address


# --- lists ---


def test_printers(orca):
    found = {p["name"]: p for p in client.get("/slicer/printers").json()}
    assert set(found) == {"Square 0.4", "Macro 0.4", "Mixed 0.4"}  # not one with no size, nor one whose parent is missing
    assert found["Square 0.4"]["maker"] == "Test Maker" and found["Square 0.4"]["nozzle_mm"] == 0.4
    assert found["Square 0.4"]["checked"] is True and found["Macro 0.4"]["checked"] is False
    assert found["Mixed 0.4"]["checked"] is False  # homes and heats by itself, and calls a macro as well
    one = client.get(f"/slicer/printers/{found['Square 0.4']['id']}").json()
    assert one["outline"] == [[0, 0], [100, 0], [100, 100], [0, 100]]  # the empty point is left out
    assert one["excluded"] == [[[0, 0], [10, 0], [10, 10], [0, 10]]]
    assert (one["height_mm"], one["max_nozzle_c"], one["max_bed_c"], one["limits_confirmed"]) == (100, 260, 110, False)
    assert [(q["name"], q["layer_height_mm"]) for q in one["qualities"]] == [("0.1 Fine", 0.1), ("0.2 Usual", 0.2)]
    assert one["default_quality"] == one["qualities"][1]["id"]
    middle = client.get(f"/slicer/printers/{found['Macro 0.4']['id']}").json()
    assert middle["outline"][0] == [-50, -50] and [q["name"] for q in middle["qualities"]] == ["0.2 Usual"]


def test_ids_survive_a_restart_and_an_address(orca):
    before = client.get("/slicer/printers").json()
    router.reset()
    assert client.get("/slicer/printers").json() == before
    assert all(set(p["id"]) <= set("abcdefghijklmnopqrstuvwxyz0123456789-") for p in before)


def test_only_filaments_within_the_limits(orca):
    p = by_name("/slicer/printers", "Square 0.4")["id"]
    found = client.get(f"/slicer/printers/{p}/filaments").json()
    # Too hot, a too hot first layer and a too hot bed are left out, and the maker's own "Plastic" replaces the general one.
    assert [(f["name"], f["type"], f["nozzle_low_c"], f["nozzle_high_c"]) for f in found] == [("Plastic", "PLA", 190, 230), ("General PETG", "PETG", 240, 240)]


def test_defaults(orca):
    o = order()
    found = client.get("/slicer/defaults", params={k: o[k] for k in ("printer", "filament", "quality")}).json()
    assert found.pop("more")  # in test_slicer_custom
    assert found == {
        "settings": {"layer_height_mm": 0.2, "speed_mm_s": 50, "walls": 3, "infill_percent": 15, "nozzle_c": 200, "bed_c": 60, "supports": "off", "bed_grip": "auto"},
        "wall_line_mm": 0.42,
        "filament_g_cm3": 1.25,
        "max_flow_mm3_s": 12,
        "max_speed_mm_s": 200,
    }
    p = o["printer"]
    general = next(f["id"] for f in client.get(f"/slicer/printers/{p}/filaments").json() if f["name"] == "General PETG")
    found = client.get("/slicer/defaults", params={"printer": p, "filament": general, "quality": o["quality"]}).json()
    assert found["max_flow_mm3_s"] is None  # its profile does not say
    assert client.get("/slicer/defaults", params={"printer": o["printer"]}).json()["detail"]["code"] == "unknown_filament"


# --- a slice ---


def test_a_slice_from_start_to_finish(orca):
    job = start(order())
    done = finish(job)
    assert done == {
        "state": "done",
        "error": None,
        "result": {"seconds": 93784, "grams": 3.7, "filament_mm": 1234.5, "layers": 7, "gcode_bytes": done["result"]["gcode_bytes"], "supports_needed": True, "check": "passed"},
    }
    file = client.get(f"/slicer/jobs/{job}/gcode")
    assert len(file.content) == done["result"]["gcode_bytes"] and b"M109 S205" in file.content
    assert client.delete(f"/slicer/jobs/{job}").status_code == 204
    for address in (f"/slicer/jobs/{job}", f"/slicer/jobs/{job}/gcode"):
        assert client.get(address).json()["detail"]["code"] == "unknown_job"


def test_a_printer_that_keeps_steps_to_itself_is_partial(orca):
    assert finish(start(order("Macro 0.4")))["result"]["check"] == "partial"


def test_what_orca_is_given(orca, monkeypatch):
    monkeypatch.setitem(limits.PROFILE_CHANGES, ("process", "0.2 Usual @Square"), {"support_speed": "50"})
    chosen = {"layer_height_mm": 0.16, "speed_mm_s": 100, "walls": 5, "infill_percent": 40, "nozzle_c": 210, "bed_c": 50, "supports": "on", "bed_grip": "on"}
    assert finish(start(order(settings=chosen)))["state"] == "done"
    process, filament = orca.seen["process"], orca.seen["filament"]
    assert (process["layer_height"], process["wall_loops"], process["sparse_infill_density"]) == ("0.16", "5", "40%")
    assert (process["enable_support"], process["support_type"], process["brim_type"]) == ("1", "tree(auto)", "outer_only")
    # The printing speeds go up together; the first layer stays, and supports have our own change.
    assert [process[k] for k in ("sparse_infill_speed", "outer_wall_speed", "inner_wall_speed", "initial_layer_speed", "support_speed")] == ["100", "50", ["80"], "15", "50"]
    assert (filament["nozzle_temperature"], filament["nozzle_temperature_initial_layer"]) == (["210"], ["215"])
    # The same bed temperature whichever plate Orca thinks it has.
    for plate in ("hot", "cool", "eng", "textured"):
        assert first(filament[f"{plate}_plate_temp"]) == "50" and first(filament[f"{plate}_plate_temp_initial_layer"]) == "55"
    assert "post_process" not in process and all("inherits" not in orca.seen[k] for k in ("machine", "process", "filament"))
    assert orca.seen["process"].get("skirt_loops") is None


def first(value):
    return value[0] if isinstance(value, list) else value


def test_orca_gets_nothing_of_ours(orca, monkeypatch):
    monkeypatch.setenv("SECRET_THING", "x")
    finish(start(order()))
    environment = orca.seen["environment"]
    assert not {"CAD_API_KEY", "SECRET_THING"} & set(environment)
    assert environment["HOME"] != os.environ.get("HOME")


def test_the_first_outline_is_left_out_beside_the_edge(orca):
    request = order()
    request["items"][0]["matrix"] = at(10, 50)
    assert finish(start(request))["state"] == "done"
    assert orca.seen["process"]["skirt_loops"] == "0"


def test_the_first_outline_goes_round_all_the_parts(orca):
    """Each part has room for it, but the line round both would cross the corner this printer keeps clear."""
    request = order()
    model = request["items"][0]["model_id"]
    small = [0.2, 0, 0, 8, 0, 0.2, 0, 40, 0, 0, 1, 0]
    for places, left_out in (([small], False), ([small, [*small[:3], 40, *small[4:7], 8, *small[8:]]], True)):
        request["items"] = [{"model_id": model, "matrix": m} for m in places]
        request["settings"] = {"bed_grip": "off"}
        assert finish(start(request))["state"] == "done"
        assert (orca.seen["process"].get("skirt_loops") == "0") is left_out


def test_room_is_kept_for_the_brim_orca_chooses(orca):
    """Orca's own choice of brim can be 17 mm wide, also where the profile says 0."""
    request = order()
    request["items"][0]["matrix"] = [0.2, 0, 0, 15, 0, 0.2, 0, 50, 0, 0, 1, 0]
    for grip, left_out in (("off", False), ("auto", True)):
        request["settings"] = {"bed_grip": grip}
        assert finish(start(request))["state"] == "done"
        assert (orca.seen["process"].get("skirt_loops") == "0") is left_out


def test_a_brim_is_never_nothing(orca):
    finish(start(order(settings={"bed_grip": "on"})))
    assert orca.seen["process"]["brim_width"] == "5"  # the profile does not say


def test_a_filaments_own_temperatures_do_not_win(orca):
    request = order()
    p = request["printer"]
    request["filament"] = by_name(f"/slicer/printers/{p}/filaments", "General PETG")["id"]
    request["settings"] = {"nozzle_c": 230}
    finish(start(request))
    code = orca.seen["filament"]["filament_start_gcode"][0]
    assert code.splitlines() == ["{if hot}", "M190 S80{endif}", "M109S230 T0 ; not S185", "{if x}M109 T1 S220{endif}", "M104 S[nozzle]", "M106 S0"]


def test_two_parts(orca):
    request = order()
    request["items"].append({"model_id": request["items"][0]["model_id"], "matrix": at(20, 20)})
    assert finish(start(request))["state"] == "done"
    assert len(orca.seen["args"]) - orca.seen["args"].index("--outputdir") - 2 == 2
    request["items"][1]["matrix"] = at(-20, 20)  # Orca would print the first and say nothing
    assert refused_later(request, "off_plate")["field"] == "items[1]"


# --- refused before slicing ---


@pytest.mark.parametrize(
    "settings, code, field",
    [
        ({"infill_pattern": 1}, "unknown_setting", "infill_pattern"),
        ({"sparse_infill_density": "15%"}, "unknown_setting", "sparse_infill_density"),
        ({"nozzle_c": 400}, "over_temperature", "nozzle_c"),
        ({"bed_c": 111}, "over_temperature", "bed_c"),
        ({"nozzle_c": 20}, "out_of_range", "nozzle_c"),
        ({"nozzle_c": "200"}, "out_of_range", "nozzle_c"),
        ({"bed_c": True}, "out_of_range", "bed_c"),
        ({"layer_height_mm": 0.33}, "out_of_range", "layer_height_mm"),
        ({"layer_height_mm": 0}, "out_of_range", "layer_height_mm"),
        ({"speed_mm_s": 201}, "out_of_range", "speed_mm_s"),
        ({"walls": 0}, "out_of_range", "walls"),
        ({"walls": 2.5}, "out_of_range", "walls"),
        ({"infill_percent": 101}, "out_of_range", "infill_percent"),
        ({"supports": "tree"}, "out_of_range", "supports"),
        ({"supports": ["on"]}, "out_of_range", "supports"),
        ({"bed_grip": "yes\nM104 S400"}, "out_of_range", "bed_grip"),
        ([1], "out_of_range", "settings"),
    ],
)
def test_settings_that_are_refused(orca, settings, code, field):
    assert refused(order(settings=settings), code)["field"] == field
    assert orca.runs == 0


def test_numbers_that_are_not_numbers(orca):
    text = json.dumps(order(settings={"walls": "HERE"}))
    for bad in ("NaN", "Infinity", "1e999", "1" + "0" * 400):
        answer = client.post("/slicer/jobs", content=text.replace('"HERE"', bad))
        assert answer.status_code == 422 and answer.json()["detail"]["code"] == "out_of_range", bad


def test_things_it_does_not_know(orca):
    good = order()
    refused({**good, "printer": "nope"}, "unknown_printer", 404)
    refused({**good, "printer": ["x"]}, "unknown_printer", 404)
    refused({**good, "filament": "nope"}, "unknown_filament", 404)
    refused({**good, "quality": None}, "unknown_quality", 404)
    fine = next(q for q in client.get(f"/slicer/printers/{good['printer']}").json()["qualities"] if q["name"] == "0.1 Fine")
    refused({**order("Macro 0.4"), "quality": fine["id"]}, "unknown_quality", 404)  # another printer's
    refused({**good, "items": [{"model_id": "../../etc/passwd", "matrix": at(0, 0)}]}, "model_expired", 404)
    refused({**good, "items": [{"matrix": at(0, 0)}]}, "model_expired", 404)
    for items in (None, [], ["x"]):
        refused({**good, "items": items}, "bad_request")
    refused([], "bad_request")
    refused({**good, "background": "yes"}, "bad_request")
    refused({**good, "items": good["items"] * 51}, "too_large", 413)
    assert client.post("/slicer/jobs", content=b"{not json").json()["detail"]["code"] == "bad_request"
    assert client.post("/slicer/jobs", content=b"[" * 100_000).json()["detail"]["code"] == "bad_request"


def test_places_that_are_refused(orca):
    request = order()
    request["items"][0]["matrix"] = at(5, 50)
    refused_later(request, "off_plate")
    request["items"][0]["matrix"] = at(15, 15)  # the corner this printer keeps clear
    refused_later(request, "off_plate")
    request["items"][0] = {"model_id": upload(stl(box(z=101))), "matrix": at(50, 50)}
    refused_later(request, "too_tall")
    assert orca.runs == 0
    opened = client.post("/slicer/models", content=stl(box()[1:])).json()
    assert opened["closed"] is False
    request["items"][0] = {"model_id": opened["model_id"], "matrix": at(50, 50)}
    refused(request, "mesh_open")


def test_models_that_are_refused(orca, monkeypatch):
    answer = client.post("/slicer/models", content=b"hello")
    assert answer.status_code == 422 and answer.json()["detail"]["code"] == "bad_model"
    monkeypatch.setattr(jobs, "MAX_MODEL_BYTES", 600)
    answer = client.post("/slicer/models", content=stl(box()))
    assert answer.status_code == 413 and answer.json()["detail"]["code"] == "too_large"
    assert not list(router.get_slicer().root.iterdir())


def test_a_model_can_be_fetched_again(orca):
    now = [1000.0]
    router.get_slicer().clock = lambda: now[0]
    sent = stl(box())
    model_id = client.post("/slicer/models", content=sent).json()["model_id"]
    now[0] += 3500
    answer = client.get(f"/slicer/models/{model_id}")
    assert answer.status_code == 200 and len(answer.content) == len(sent) and answer.content[84:] == sent[84:]
    now[0] += 3500  # asking for it counted as using it
    assert client.get(f"/slicer/models/{model_id}").status_code == 200
    now[0] += 3700
    gone = client.get(f"/slicer/models/{model_id}")
    assert gone.status_code == 404 and gone.json()["detail"]["code"] == "model_expired"
    assert client.get("/slicer/models/no-such").json()["detail"]["code"] == "model_expired"
    assert TestClient(app).get(f"/slicer/models/{model_id}").status_code == 401


# --- when slicing goes wrong ---


@pytest.mark.parametrize(
    "mode, code, says",
    [
        ("off", "off_plate", "plate"),
        ("empty", "empty_layer", "between 0.2 and 6.2 mm"),
        ("crash", "slicer_failed", "crashed"),
        ("nothing", "slicer_failed", "could not slice"),
        ("conflict", "slicer_failed", "further apart"),
        ("hot", "unsafe_gcode", "400 C"),
    ],
)
def test_a_failure_is_reported_and_the_next_job_still_runs(orca, mode, code, says):
    orca.mode(mode)
    request = order()
    job = start(request)
    failed = finish(job)
    assert failed["state"] == "failed" and failed["result"] is None
    assert failed["error"]["code"] == code and says in failed["error"]["message"]
    assert client.get(f"/slicer/jobs/{job}/gcode").json()["detail"]["code"] == "not_ready"
    assert not list(router.get_slicer().root.glob("job-*"))
    orca.mode("ok")
    assert finish(start(request))["state"] == "done"


def test_orca_is_asked_once_more_only_when_it_gives_no_reason(orca):
    request = order()
    again = {"crash once": "done", "crash": "failed", "no reason": "failed"}
    once = ("off", "empty", "conflict", "hot", "refused", "nothing", "killed")
    for mode, runs, state in [(m, 2, s) for m, s in again.items()] + [(m, 1, "failed") for m in once]:
        (orca.folder / "bin" / "runs").unlink(missing_ok=True)
        orca.mode(mode)
        job = start(request)
        assert (finish(job)["state"], orca.runs) == (state, runs), mode
        if state == "done":
            assert "half a file" not in client.get(f"/slicer/jobs/{job}/gcode").text


def test_a_crash_is_still_a_crash_when_there_is_no_time_for_a_second_try(orca, monkeypatch):
    monkeypatch.setenv("SLICER_TIME_LIMIT_S", "1.5")
    orca.mode("crash, then hang")
    assert "crashed" in finish(start(order()))["error"]["message"]
    assert orca.runs == 2


def test_out_of_memory_is_not_tried_twice(orca):
    orca.mode("killed")
    error = finish(start(order()))["error"]
    assert (error["code"], orca.runs) == ("too_large", 1) and "memory" in error["message"]


def test_a_time_out_leaves_no_process_behind(orca, monkeypatch):
    monkeypatch.setenv("SLICER_TIME_LIMIT_S", "1.5")
    orca.mode("hang")
    job = start(order())
    pids = orca.pids()
    assert finish(job)["error"]["code"] == "timed_out"
    wait_for(lambda: not any(alive(p) for p in pids))


def test_too_much_memory(orca, monkeypatch):
    monkeypatch.setenv("SLICER_MEMORY_LIMIT_MB", "200")
    orca.mode("hog")
    job = start(order())
    pids = orca.pids()
    assert finish(job)["error"]["code"] == "too_large"
    wait_for(lambda: not any(alive(p) for p in pids))


def test_the_queue_and_cancelling(orca):
    orca.mode("hang")
    request = order()
    running = start(request)
    wait_for(lambda: state(running) == "running")
    waiting = [start(request) for _ in range(10)]
    assert {state(j) for j in waiting} == {"queued"}
    refused(request, "queue_full", 503)

    # A waiting one: gone from the queue at once, never run.
    assert client.delete(f"/slicer/jobs/{waiting[0]}").status_code == 204
    assert state(waiting[0]) == "cancelled"
    # The running one: stopped, with what it started, and the next takes its place.
    pids = orca.pids()
    orca.mode("ok")
    assert client.delete(f"/slicer/jobs/{running}").status_code == 204
    assert client.get(f"/slicer/jobs/{running}").json() == {"state": "cancelled", "error": None, "result": None}
    wait_for(lambda: not any(alive(p) for p in pids))
    assert all(finish(j)["state"] == "done" for j in waiting[1:])
    assert orca.runs == 10
    assert not (router.get_slicer().root / f"job-{running}").exists()


def test_an_order_is_answered_before_its_model_is_looked_at(orca, monkeypatch):
    """Looking takes ten seconds for a large one, and an app that never hears the job's name cannot stop it."""
    look, looking, go_on = jobs.models.check_place, threading.Event(), threading.Event()

    def slowly(*args):
        looking.set()
        assert go_on.wait(20)
        return look(*args)

    monkeypatch.setattr(jobs.models, "check_place", slowly)
    job = start(order())
    assert looking.wait(20) and state(job) == "running"
    assert client.delete(f"/slicer/jobs/{job}").status_code == 204
    go_on.set()
    wait_for(lambda: router.get_slicer()._running is None)
    assert state(job) == "cancelled" and orca.runs == 0


# --- jobs in the background ---


def test_a_background_job_gives_way_and_runs_again(orca):
    orca.mode("hang")
    request = order()
    behind = [start({**request, "background": True}) for _ in range(2)]
    pids = orca.pids()
    assert [state(j) for j in behind] == ["running", "queued"]
    asked = start(request)
    wait_for(lambda: state(asked) == "running")
    wait_for(lambda: not any(alive(p) for p in pids))
    assert [state(j) for j in behind] == ["queued", "queued"]
    wait_for(lambda: orca.runs == 2)  # a job is running a moment before Orca is
    orca.mode("ok")
    second = start(request)  # waits, and still goes before both
    client.delete(f"/slicer/jobs/{asked}")
    ended = [router.get_slicer().job(j) for j in (second, *behind)]
    assert all(finish(j.id)["state"] == "done" for j in ended)
    assert ended[0].used <= ended[1].used <= ended[2].used  # the one that gave way before the one that had not begun
    assert orca.runs == 5


def test_a_job_somebody_waits_for_does_not_give_way(orca):
    orca.mode("hang")
    request = order()
    running = start(request)
    wait_for(lambda: state(running) == "running")
    start(request)
    start({**request, "background": True})
    assert not router.get_slicer().job(running).give_way.is_set() and state(running) == "running"


def test_only_so_many_wait_in_the_background_and_none_in_anybodys_way(orca):
    orca.mode("hang")
    request = order()
    running = start(request)
    wait_for(lambda: state(running) == "running")
    behind = [start({**request, "background": True}) for _ in range(8)]
    refused({**request, "background": True}, "queue_full", 503)
    waiting = [start(request) for _ in range(10)]
    assert client.post(f"/slicer/jobs/{behind[0]}/hurry").json()["detail"]["code"] == "queue_full"
    assert client.delete(f"/slicer/jobs/{behind[0]}").status_code == 204
    assert state(behind[0]) == "cancelled"
    start({**request, "background": True})
    assert {state(j) for j in waiting + behind[1:]} == {"queued"}


def test_hurry(orca):
    orca.mode("hang")
    request = order()
    behind = [start({**request, "background": True}) for _ in range(3)]
    wait_for(lambda: state(behind[0]) == "running")

    def hurry(job: str) -> None:
        assert client.post(f"/slicer/jobs/{job}/hurry").status_code == 204

    # A waiting one takes the place of one nobody waits for.
    hurry(behind[2])
    wait_for(lambda: state(behind[2]) == "running")
    assert [state(j) for j in behind[:2]] == ["queued", "queued"]
    # A running one stays, whoever comes after.
    after = start(request)
    assert not router.get_slicer().job(behind[2]).give_way.is_set()
    # One that has just been told to give way comes back among those somebody waits for.
    client.delete(f"/slicer/jobs/{behind[2]}")
    client.delete(f"/slicer/jobs/{after}")
    wait_for(lambda: state(behind[0]) == "running")
    slicer = router.get_slicer()
    with slicer._lock:
        first = slicer.submit(slicer.prepare(request))
        slicer.hurry(behind[0])
    wait_for(lambda: first.state == "running" and state(behind[0]) == "queued")
    assert [j.id for j in slicer._waiting] == [behind[0]]
    orca.mode("ok")
    client.delete(f"/slicer/jobs/{first.id}")
    assert finish(behind[0])["state"] == "done"
    hurry(behind[0])  # done already: nothing to do
    assert client.post("/slicer/jobs/nope/hurry").status_code == 404


def test_a_background_job_that_gives_way_can_be_cancelled_and_keeps_its_model(orca):
    orca.mode("hang")
    request = order()
    job = start({**request, "background": True})
    wait_for(lambda: state(job) == "running")
    asked = start(request)
    wait_for(lambda: state(asked) == "running")
    slicer = router.get_slicer()
    model = slicer._models[request["items"][0]["model_id"]]
    assert model.jobs == 2 and state(job) == "queued"
    assert client.delete(f"/slicer/jobs/{job}").status_code == 204
    assert state(job) == "cancelled" and model.jobs == 1 and not (slicer.root / f"job-{job}").exists()


def test_stopping_the_server_stops_orca_and_deletes_everything(orca):
    orca.mode("hang")
    start(order())
    pids = orca.pids()
    root = router.get_slicer().root
    router.reset()
    assert not root.exists()
    wait_for(lambda: not any(alive(p) for p in pids))  # killed already, but the child it started may take a moment to go


# --- clearing up ---


def test_everything_is_gone_after_an_hour(orca):
    now = [1000.0]
    slicer = router.get_slicer()
    slicer.clock = lambda: now[0]
    request = order()
    job = start(request)
    finish(job)
    now[0] += 3500
    slicer.sweep()
    assert state(job) == "done"  # asking for it counts as using it
    now[0] += 3500
    slicer.sweep()
    assert state(job) == "done"
    refused(request, "model_expired", 404)
    now[0] += 3700
    slicer.sweep()
    assert client.get(f"/slicer/jobs/{job}").status_code == 404
    assert not list(slicer.root.iterdir())


def test_the_longest_unused_go_when_the_disk_fills(orca):
    slicer = router.get_slicer()
    models = [upload() for _ in range(3)]
    slicer.disk_limit = 2 * len(stl(box()))
    slicer.sweep()
    assert [m in slicer._models for m in models] == [False, True, True]


def test_folders_left_by_a_killed_backend_are_cleared(orca, tmp_path, monkeypatch):
    monkeypatch.setattr(jobs.tempfile, "tempdir", str(tmp_path))
    dead, live, ours = (tmp_path / f"didsa-slicer-{pid}-x" for pid in (2**22 + 5, os.getppid(), os.getpid()))
    for folder in (dead, live, ours):
        folder.mkdir()
    router.get_slicer().root  # noqa: B018 - made when first asked for
    assert not dead.exists() and live.exists() and not ours.exists()
