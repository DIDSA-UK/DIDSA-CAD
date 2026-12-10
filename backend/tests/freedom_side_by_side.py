"""Side by side: the freedom analysis's probes against py-slvs's own count and free flags (plan docs/bug-report-2026-12-03-sketch-dof-plan.md,
part 6). Not collected by pytest (no `test_` prefix). Two uses, from `backend/`, in the backend's env (py-slvs `1.0.6+didsa.2` or later):

    # a pytest plugin: every analyse_freedom call any selected test makes is answered both ways (one log per xdist worker)
    CAD_API_KEY=test-api-key python -m pytest -p tests.freedom_side_by_side -n 8 -q tests/ [--side-by-side-out=PREFIX]
    # a script: every sketch of the native files given (default: every one under tests/data/, the files audit_sketch_redundancy.py reads),
    # solved as the app solves it, then answered both ways
    CAD_API_KEY=x python tests/freedom_side_by_side.py [FILE ...]

Each call: the probes (`analyse_freedom(solver_flags=False)`) and the flags (True; `_from_solver_flags` answers or falls back to the probes). Counted:
"same" (the flags answered, with the probes' DOF and free Points, the probes exact), "fallback" (the flags declined: the reason), "differ" (the
flags answered something else; printed). An answer the probes could only bound (`dof_is_lower_bound`) and the flags gave exactly is
"probes in doubt", listed apart: nothing to compare with. Each test sees the answer it would see without the plugin (the one
`_SOLVER_FLAGS` and its own `solver_flags` give), but the analysis now runs twice, so a test that counts the systems built or times the
analysis can fail under the plugin (`test_sketch_freedom_from_solver.py`'s one-system test does); the counts above do not depend on that.
"""

from __future__ import annotations

import collections
import copy
import json
import os
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.sketch import freedom

_real_analyse = freedom.analyse_freedom
_real_from_flags = freedom._from_solver_flags
_log: list[dict] = []
_current = {"test": ""}


def answer_both_ways(sketch) -> tuple[freedom.FreedomResult, freedom.FreedomResult, str | None, float, float]:
    """(probes, flags, why the flags declined or None, probe seconds, flag seconds)."""
    declined: list[str] = []

    def recording(system, builder, free_ids, base_code):
        answer = _real_from_flags(system, builder, free_ids, base_code)
        if answer is None:
            declined.append("not code 0" if base_code != 0 else ("absorbed" if system.Absorbed else "a helper parameter is free"))
        return answer

    started = time.perf_counter()
    probes = _real_analyse(sketch, solver_flags=False)
    probe_seconds = time.perf_counter() - started
    freedom._from_solver_flags = recording
    try:
        started = time.perf_counter()
        flags = _real_analyse(sketch, solver_flags=True)
        flag_seconds = time.perf_counter() - started
    finally:
        freedom._from_solver_flags = _real_from_flags
    return probes, flags, (declined[0] if declined else None), probe_seconds, flag_seconds


def verdict(probes, flags, declined: str | None) -> str:
    if declined is not None:
        return f"fallback ({declined})"
    if probes.dof_is_lower_bound:
        return "probes in doubt"
    same = (probes.dof, probes.free_point_ids) == (flags.dof, flags.free_point_ids) and not flags.dof_is_lower_bound
    return "same" if same else "differ"


def _side_by_side(sketch, *, solver_flags=None):
    probes, flags, declined, probe_seconds, flag_seconds = answer_both_ways(sketch)
    _log.append(
        {
            "test": _current["test"],
            "verdict": verdict(probes, flags, declined),
            "probes": [probes.dof, probes.dof_is_lower_bound, sorted(probes.free_point_ids)],
            "flags": [flags.dof, flags.dof_is_lower_bound, sorted(flags.free_point_ids)],
            "probe_ms": probe_seconds * 1000,
            "flag_ms": flag_seconds * 1000,
        }
    )
    return flags if (freedom._SOLVER_FLAGS if solver_flags is None else solver_flags) else probes


def pytest_addoption(parser):
    parser.addoption("--side-by-side-out", default="side_by_side", help="log prefix: PREFIX.<worker>.json")


def pytest_configure(config):
    freedom.analyse_freedom = _side_by_side


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_call(item):
    _current["test"] = item.nodeid
    yield


def pytest_sessionfinish(session):
    prefix = session.config.getoption("--side-by-side-out")
    with open(f"{prefix}.{os.environ.get('PYTEST_XDIST_WORKER', 'main')}.json", "w") as f:
        json.dump(_log, f)
    counts = collections.Counter(entry["verdict"] for entry in _log)
    print(f"\nside by side: {len(_log)} analyses, {dict(counts)}")
    for entry in _log:
        if entry["verdict"] == "differ":
            print("  differ:", entry["test"], "probes", entry["probes"][:2], "flags", entry["flags"][:2])


def _files(paths: list[str]) -> None:
    from app.document.native_format import import_native
    from app.sketch import solver

    counts = collections.Counter()
    for path in paths:
        try:
            with open(path) as f:
                _, sketches = import_native(json.load(f))
        except Exception as error:  # noqa: BLE001 - a file this build cannot read is reported, not fatal
            print(f"skip {path}: {type(error).__name__}: {str(error)[:100]}")
            continue
        for sketch_id, sketch in sketches.items():
            if not sketch.constraints:
                continue
            work = copy.deepcopy(sketch)
            if not solver.solve_sketch(work, freedom=False).converged:
                counts["not converged (no analysis)"] += 1
                continue
            probes, flags, declined, _, _ = answer_both_ways(work)
            result = verdict(probes, flags, declined)
            counts[result] += 1
            if result != "same":
                print(f"{Path(path).name} sketch {sketch_id[:8]}: {result}: probes {probes.dof} flags {flags.dof}")
    print(dict(counts))


if __name__ == "__main__":
    data = Path(__file__).resolve().parent / "data"
    _files(
        sys.argv[1:]
        or sorted({str(p) for pattern in ("**/*.didsa", "**/*.DIDSAprt", "**/*.didsa.json") for p in data.glob(pattern)})
    )
