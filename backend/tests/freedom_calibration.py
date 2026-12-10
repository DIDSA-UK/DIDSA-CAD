"""Calibration log for `app/sketch/freedom.py`: the numbers its thresholds were chosen from, re-measurable.

Not collected by pytest (no `test_` prefix). A pytest plugin: it sets `freedom._observer`, runs whatever tests are selected, and
prints (and writes as JSON) what every `analyse_freedom` call saw. Run from `backend/`, in ONE process (no xdist: py-slvs 1.0.6
unpatched answered by process history, which is part of what this measures):

    CAD_API_KEY=test-api-key python -m pytest -p tests.freedom_calibration -p no:xdist -q \\
        -k "sketch or solver or constraint or shape or pattern" tests/ [--freedom-calibration-out=calibration.json]

Since part 6 the probes answer only where py-slvs's own free flags decline (`freedom._SOLVER_FLAGS`, "From the solver" in freedom.py), so this
logs those analyses only. To measure the probes on every analysis, as the table below was, set `freedom._SOLVER_FLAGS = False` first (and
leave out `tests/test_sketch_freedom_from_solver.py`, which checks the flags).

Reported, as in freedom.py's "Calibration" table (part 1 of docs/bug-report-2026-12-03-sketch-dof-plan.md):
- probes: solved / failed, and the sliding rate (rows dropped because the displacement was longer than its nudge, over all rows
  considered), for redundant systems (the base solve's result code is not 0) and the rest;
- per settled component, at the threshold `freedom._SINGULAR_VALUE_THRESHOLD`: the singular values on each side of the rank boundary,
  the largest singular value of components with and without freedom, and the point shares on each side of
  `freedom._POINT_SHARE_THRESHOLD`;
- the analyses that answered doubt (lower bound or unknown), and the probes that did not solve, by test.
"""

from __future__ import annotations

import json
from collections import defaultdict

import numpy as np
import pytest

from app.sketch import freedom


class _Log:
    def __init__(self) -> None:
        self.test = ""
        self.probes = defaultdict(lambda: defaultdict(int))  # "redundant" | "clean" -> solved / failed / slid / rows
        self.components = []  # dicts
        self.doubt = defaultdict(int)  # test -> lower-bound or unknown analyses
        self.results = 0
        self.slid_by_test = defaultdict(lambda: [0, 0])  # test -> [slid, rows]
        self.failed_by_test = defaultdict(int)  # test -> probes that did not solve

    def __call__(self, event: str, data: dict) -> None:
        kind = "redundant" if data.get("base_code", 0) != 0 else "clean"
        if event == "probe":
            self.probes[kind]["solved" if data["solved"] else "failed"] += 1
            if not data["solved"]:
                self.failed_by_test[self.test] += 1
        elif event == "slid":
            self.probes[kind]["slid"] += 1
            self.slid_by_test[self.test][0] += 1
        elif event == "component":
            self.probes[kind]["rows"] += len(data["rows"])
            self.slid_by_test[self.test][1] += len(data["rows"])
            self.components.append({"test": self.test, "kind": kind, "settled": data["settled"], "rows": data["rows"]})
        elif event == "result":
            self.results += 1
            if data["result"].dof_is_lower_bound:
                self.doubt[self.test] += 1
        elif event == "unknown":
            self.results += 1
            self.doubt[self.test] += 1

    def summary(self) -> dict:
        sv_t, share_t = freedom._SINGULAR_VALUE_THRESHOLD, freedom._POINT_SHARE_THRESHOLD
        boundary_noise, boundary_signal, top_fixed, top_free, share_fixed, share_free = [], [], [], [], [], []
        settled = [c for c in self.components if c["settled"] and c["rows"]]
        for c in settled:
            _, sv, vt = np.linalg.svd(np.array(c["rows"]), full_matrices=False)
            rank = int((sv > sv_t).sum())
            if rank < len(sv):
                boundary_noise.append(float(sv[rank]))
            if rank > 0:
                boundary_signal.append(float(sv[rank - 1]))
                top_free.append(float(sv[0]))
                shares = np.sqrt((vt[:rank].reshape(rank, -1, 2) ** 2).sum(axis=(0, 2)))
                share_fixed += [float(s) for s in shares if s <= share_t]
                share_free += [float(s) for s in shares if s > share_t]
            else:
                top_fixed.append(float(sv[0]))

        def most(values):
            return max(values) if values else None

        def least(values):
            return min(values) if values else None

        probes = {}
        for kind, counts in self.probes.items():
            considered = counts["slid"] + counts["rows"]
            probes[kind] = dict(counts, sliding_rate=(counts["slid"] / considered) if considered else None)
        return {
            "analyses": self.results,
            "components": len(self.components),
            "components_in_redundant_systems": sum(c["kind"] == "redundant" for c in self.components),
            "components_unsettled": sum(not c["settled"] for c in self.components),
            "probes": probes,
            "boundary_noise_max": most(boundary_noise),
            "boundary_signal_min": least(boundary_signal),
            "largest_sv_no_freedom_max": most(top_fixed),
            "largest_sv_some_freedom_min": least(top_free),
            "point_share_fixed_max": most(share_fixed),
            "point_share_free_min": least(share_free),
            "doubt_by_test": dict(self.doubt),
            "failed_probes_by_test": dict(self.failed_by_test),
            "sliding_by_test": {t: {"slid": s, "rows": r} for t, (s, r) in self.slid_by_test.items() if s},
        }


_LOG = _Log()


def pytest_addoption(parser):
    parser.addoption("--freedom-calibration-out", default=None, help="write the calibration summary to this JSON file")


def pytest_configure(config):
    freedom._observer = _LOG


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_protocol(item, nextitem):
    # The whole protocol, so an analysis in a function-scoped fixture's setup or teardown is filed under its own test too. A module- or
    # session-scoped fixture's is filed under the test whose protocol runs it (the first or last that uses it).
    _LOG.test = item.nodeid
    yield
    _LOG.test = ""


def pytest_terminal_summary(terminalreporter, exitstatus, config):
    summary = _LOG.summary()
    terminalreporter.write_line("FREEDOM CALIBRATION " + json.dumps({k: v for k, v in summary.items() if k != "sliding_by_test"}, indent=1))
    out = config.getoption("--freedom-calibration-out")
    if out:
        with open(out, "w") as f:
            json.dump(summary, f, indent=1)
