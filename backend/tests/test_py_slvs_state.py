"""py-slvs keeps no state between solves (section S of docs/bug-report-2026-12-03-sketch-dof-plan.md).

py-slvs 1.0.6 keeps one static `System` for the process, and `System::SolveLinearSystem` left `X[i]` (`SYS.mat.Z`) as the previous solve left it
for a singular row, so a redundant system's Newton step used a value an earlier, unrelated solve had written. The backend installs py-slvs
built with the patch in `backend/third_party/py-slvs/` (zero `X` on entry, so a skipped row gives 0).

`data/py_slvs_state/poisoning_sketch.json` is the sketch that showed it: the "before" solve of one merge in
`test_sketch_point_merge.py::test_no_absorbed_id_is_left_anywhere_in_sketch_to_dict` (73 Points, 81 constraints; it does not converge, code 1).
With py-slvs 1.0.6 as published, after that one solve the circle report's circle failed from any nudge for the rest of the process (the main
solve and the freedom probes alike), and which xdist worker ran which test decided whether its freedom test saw it. These tests make the
poisoning solve themselves, so they do not depend on what else ran in the process.
"""

import copy
import importlib.metadata
import json
from pathlib import Path

from app.document.native_format import sketch_from_dict
from app.py_slvs_check import PATCHED_VERSION
from app.sketch.models import Sketch
from app.sketch.solver import solve_sketch

_DATA = Path(__file__).parent / "data"


def _poisoning_sketch() -> Sketch:
    with open(_DATA / "py_slvs_state" / "poisoning_sketch.json") as f:
        return sketch_from_dict(json.load(f))


def _circle_report() -> Sketch:
    with open(_DATA / "bug_report_2026_12_03" / "Sketch_incorrectly_shows_fully_constrained_circle.didsa") as f:
        (data,) = json.load(f)["sketches"]
    return sketch_from_dict(data)


def _redundant_circle_report() -> Sketch:
    """The circle report as it was attached, with the user's Horizontal across two cardinal Points that the regenerated file no longer has
    (plan part 4: it restates two cardinal ties). A redundant system: the case where the stale value used to enter the Newton step."""
    sketch = _circle_report()
    sketch.add_horizontal_constraint("a98f58b1-ab5d-489b-87a5-6d50161bd792")
    return sketch


def _nudged(sketch: Sketch) -> Sketch:
    nudged = copy.deepcopy(sketch)
    for point in nudged.points.values():
        if point.id != nudged.origin_point_id:
            point.x += 0.03
            point.y -= 0.02
    return nudged


def test_the_installed_py_slvs_is_the_patched_build():
    version = importlib.metadata.version("py_slvs")
    assert version == PATCHED_VERSION, (
        f"py-slvs {version} is installed; the backend needs {PATCHED_VERSION}, from the release wheels backend/environment.yml lists "
        "(backend/third_party/py-slvs/README.md says why, docs/backend-setup.md how to update)"
    )


def test_a_failed_solve_leaves_nothing_behind_for_the_next_one():
    """In one process: the redundant circle report from a nudge, then the poisoning sketch, then the circle report from the same nudge again.
    The second circle solve must answer what the first did and land exactly where it did (bit for bit: a solve depends only on its own
    system). Since the plan's part 4 a redundant system is not converged, so the answer compared is py-slvs's code and the positions."""
    circle = _redundant_circle_report()
    first_sketch = _nudged(circle)
    first = solve_sketch(first_sketch, freedom=False)
    assert first.result_code in (4, 5)  # a redundant system that solved: the case where the stale value used to enter the step

    poison = solve_sketch(_poisoning_sketch(), freedom=False)
    # Still the failing solve that used to leave its values behind (code 1 on amd64; only "not converged" is asserted, since py-slvs's
    # codes on redundant systems have differed between amd64 and arm64).
    assert not poison.converged

    again_sketch = _nudged(circle)
    again = solve_sketch(again_sketch, freedom=False)
    assert again.result_code == first.result_code, "py-slvs carried state from the previous solve into this one"
    assert {pid: (p.x, p.y) for pid, p in again_sketch.points.items()} == {pid: (p.x, p.y) for pid, p in first_sketch.points.items()}


def test_the_circle_reports_freedom_is_exact_after_the_poisoning_solve():
    """The freedom analysis on the circle report after the poisoning solve: exact (DOF 1, the radius), as in a clean process, never doubt."""
    solve_sketch(_poisoning_sketch(), freedom=False)
    circle = _circle_report()
    result = solve_sketch(circle)
    assert result.converged
    assert (result.dof, result.dof_is_lower_bound) == (1, False)
    (entity,) = circle.circles()
    assert entity.center_point_id not in result.free_point_ids
