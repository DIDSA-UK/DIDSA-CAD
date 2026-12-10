"""What the freedom analysis costs on top of a plain solve (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 6).

Not collected by pytest (no `test_` prefix). Run from `backend/`, in the backend's env, on the same machine for every comparison:

    CAD_API_KEY=x python tests/bench_freedom_cost.py

For each sketch: the median of `_RUNS` plain solves (`solve_sketch(freedom=False)`), of solves with the analysis answered by the probes
(`freedom._SOLVER_FLAGS` False), and of solves with the analysis answered by py-slvs's own count and free flags (True, the default since part 6;
the probes then run only where the flags decline); the number of probe systems each built, py-slvs's result code and the DOF.

Then 4a's check through the create route (`POST /sketch/sketches/{id}/constraints`) on the 25 rectangles, each way: a Parallel between one
rectangle's horizontal sides (implied: refused, 422) and a Horizontal on a new Line that is horizontal by chance (created, 201; it holds where
the sketch is, so the check analyses "before" and "after"). Each post is made on a fresh copy of the sketch, so every run starts the same.
"unchecked" is the Horizontal posted with a `number` (an undo's re-create, which the route does not check): what the route costs without 4a.
"""

import copy
import os
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from fastapi.testclient import TestClient

import app.sketch.freedom as freedom_module
from app.main import app
from app.sketch.solver import solve_sketch
from app.sketch.store import add_sketch, delete_sketch
from tests.test_sketch_freedom import (
    _grid_of_rectangles,
    _hexagon_on_origin,
    _slot_on_origin,
)

_RUNS = 9


def _cases() -> dict:
    return {
        "slot on the origin": _slot_on_origin()[0],
        "hexagon, across flats": _hexagon_on_origin()[0],
        "25 rectangles": _grid_of_rectangles(),
    }


def _ms(samples: list[float]) -> str:
    return f"{statistics.median(samples) * 1000:7.1f} ms"


def _with_freedom(base, flags: bool, builds: list) -> tuple[list[float], object]:
    freedom_module._SOLVER_FLAGS = flags
    times, result = [], None
    try:
        for _ in range(_RUNS):
            sketch = copy.deepcopy(base)
            builds.clear()
            started = time.perf_counter()
            result = solve_sketch(sketch)
            times.append(time.perf_counter() - started)
    finally:
        freedom_module._SOLVER_FLAGS = True
    return times, result


def _solves() -> None:
    builds: list[int] = []
    real_build = freedom_module._build_system
    freedom_module._build_system = lambda *args, **kwargs: builds.append(1) or real_build(*args, **kwargs)
    try:
        for name, base in _cases().items():
            solve_sketch(copy.deepcopy(base))  # warm up
            plain = []
            for _ in range(_RUNS):
                sketch = copy.deepcopy(base)
                started = time.perf_counter()
                solve_sketch(sketch, freedom=False)
                plain.append(time.perf_counter() - started)
            probes, probe_result = _with_freedom(base, False, builds)
            probe_builds = len(builds)
            flags, flag_result = _with_freedom(base, True, builds)
            flag_builds = len(builds)
            assert (probe_result.dof, probe_result.free_point_ids) == (flag_result.dof, flag_result.free_point_ids), name
            print(
                f"{name:24s} code {probe_result.result_code}  solve {_ms(plain)}  probes {_ms(probes)} ({probe_builds} systems)  "
                f"flags {_ms(flags)} ({flag_builds} system{'s' if flag_builds != 1 else ''})  dof {flag_result.dof}"
            )
    finally:
        freedom_module._build_system = real_build


def _route() -> None:
    client = TestClient(app)
    client.headers.update({"X-API-Key": os.environ["CAD_API_KEY"]})
    base = _grid_of_rectangles()
    rectangle_lines = [line_id for line_id in base.entities][:4]  # the first rectangle's bottom, right, top, left
    chance = copy.deepcopy(base)
    start, end = chance.add_point(400.0, 300.0), chance.add_point(450.0, 300.0)  # a new Line, horizontal by chance
    chance_line = chance.add_line(start.id, end.id).id
    posts = {
        "implied Parallel (refused)": (base, {"type": "parallel", "line1_id": rectangle_lines[0], "line2_id": rectangle_lines[2]}, 422),
        "chance-held Horizontal (created)": (chance, {"type": "horizontal", "line_id": chance_line}, 201),
    }
    posts["unchecked Horizontal (created)"] = (chance, {"type": "horizontal", "line_id": chance_line, "number": 999}, 201)
    for name, (sketch, body, status) in posts.items():
        timings = {}
        for flags in (False, True):
            freedom_module._SOLVER_FLAGS = flags
            samples = []
            try:
                for run in range(_RUNS + 1):
                    work = copy.deepcopy(sketch)
                    add_sketch(work)
                    started = time.perf_counter()
                    response = client.post(f"/sketch/sketches/{work.id}/constraints", json=body)
                    elapsed = time.perf_counter() - started
                    delete_sketch(work.id)
                    assert response.status_code == status, response.text
                    if run:  # the first is a warm-up
                        samples.append(elapsed)
            finally:
                freedom_module._SOLVER_FLAGS = True
            timings[flags] = samples
        print(f"4a, 25 rectangles, {name:34s} probes {_ms(timings[False])}  flags {_ms(timings[True])}")


def main() -> None:
    _solves()
    _route()


if __name__ == "__main__":
    main()
