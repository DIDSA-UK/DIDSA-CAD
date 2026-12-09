"""What the freedom analysis costs on top of a plain solve (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 6).

Not collected by pytest (no `test_` prefix). Run from `backend/`, in the backend's env, on the same machine for every comparison:

    CAD_API_KEY=x python tests/bench_freedom_cost.py

For each sketch: the median of 5 plain solves (`solve_sketch(freedom=False)`), of 5 solves with the analysis, the number of probe systems the
analysis built, py-slvs's result code and the DOF. Part 6 compares any replacement for the probes against these numbers.
"""

import copy
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import app.sketch.freedom as freedom_module
from app.sketch.solver import solve_sketch
from tests.test_sketch_freedom import (
    _grid_of_rectangles,
    _hexagon_on_origin,
    _slot_on_origin,
)

_RUNS = 5


def _cases() -> dict:
    return {
        "slot on the origin": _slot_on_origin()[0],
        "hexagon, across flats": _hexagon_on_origin()[0],
        "25 rectangles": _grid_of_rectangles(),
    }


def main() -> None:
    builds: list[int] = []
    real_build = freedom_module._build_system
    freedom_module._build_system = lambda *args, **kwargs: (
        builds.append(1) or real_build(*args, **kwargs)
    )
    for name, base in _cases().items():
        solve_sketch(copy.deepcopy(base))  # warm up
        plain, full = [], []
        for _ in range(_RUNS):
            sketch = copy.deepcopy(base)
            started = time.perf_counter()
            solve_sketch(sketch, freedom=False)
            plain.append(time.perf_counter() - started)
            sketch = copy.deepcopy(base)
            builds.clear()
            started = time.perf_counter()
            result = solve_sketch(sketch)
            full.append(time.perf_counter() - started)
        print(
            f"{name:24s} code {result.result_code}  solve {statistics.median(plain) * 1000:7.1f} ms  "
            f"with freedom {statistics.median(full) * 1000:7.1f} ms  probe systems {len(builds)}  dof {result.dof}"
        )


if __name__ == "__main__":
    main()
