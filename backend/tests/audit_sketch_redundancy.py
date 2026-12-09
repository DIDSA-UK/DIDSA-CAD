"""Which constraints py-slvs names as redundant in saved sketches (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, parts 4 and 6).

Not collected by pytest (no `test_` prefix). Run from `backend/`, in the backend's env (with the patched py-slvs):

    CAD_API_KEY=x python tests/audit_sketch_redundancy.py [FILE ...]

With no FILE it reads every native document under `tests/data/` (`.didsa`, `.DIDSAprt`, `.didsa.json`). Each sketch with constraints is solved
as the app solves it (`solve_sketch`, no freedom analysis); for each one py-slvs answers redundant (result code 4 / 5), the same system is solved
again with `reportFailed=True` and the constraints SolveSpace's "which to remove" search names are listed with their type and whether the app
made them for an entity (a Circle's cardinal ties, a radius) or they are the user's / another tool's. An empty list on a redundant sketch means
that search named nothing (it looks for one constraint to remove, so a redundancy spread over a shape may not show).
"""

import collections
import copy
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.document.native_format import import_native
from app.sketch import solver

_DATA = Path(__file__).resolve().parent / "data"


def _owners(sketch) -> dict[str, str]:
    """Constraint id -> "Entity.role" for the constraints the app makes for an entity."""
    owned = {}
    for entity in sketch.entities.values():
        kind = type(entity).__name__
        for attr in ("radius_constraint_id", "end_radius_constraint_id"):
            if getattr(entity, attr, None):
                owned[getattr(entity, attr)] = (
                    f"{kind}.{attr.removesuffix('_constraint_id')}"
                )
        for cid in getattr(entity, "cardinal_constraint_ids", None) or []:
            owned[cid] = f"{kind}.cardinal"
    return owned


def audit(paths: list[str]) -> None:
    totals = collections.Counter()
    named = collections.Counter()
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
            totals["sketches with constraints"] += 1
            work = copy.deepcopy(sketch)
            result = solver.solve_sketch(work, freedom=False)
            totals[
                f"result code {result.result_code}, converged {result.converged}"
            ] += 1
            if result.result_code not in (4, 5):
                continue
            points = {pid: copy.copy(p) for pid, p in work.points.items()}
            system, _, ids_by_handle, _ = solver._build_system(
                work, points, frozenset(work.external_references)
            )
            system.solve(group=solver._SOLVE_GROUP, reportFailed=True)
            failed = [ids_by_handle[h] for h in system.Failed if h in ids_by_handle]
            owners = _owners(work)
            print(
                f"{Path(path).name} sketch {sketch_id[:8]}: code {result.result_code}, {len(sketch.constraints)} constraints, "
                f"{len(failed)} named redundant"
            )
            for cid in failed:
                constraint = work.constraints.get(cid)
                kind = type(constraint).__name__ if constraint is not None else cid
                named[kind] += 1
                print(
                    f"    {kind:28s} {owners.get(cid, 'user / other tool'):22s} provisional={getattr(constraint, 'provisional', None)}"
                )
    print(dict(totals))
    print("named redundant, by type:", dict(named.most_common()))


if __name__ == "__main__":
    files = sys.argv[1:] or sorted(
        {
            str(p)
            for pattern in ("**/*.didsa", "**/*.DIDSAprt", "**/*.didsa.json")
            for p in _DATA.glob(pattern)
        }
    )
    audit(files)
