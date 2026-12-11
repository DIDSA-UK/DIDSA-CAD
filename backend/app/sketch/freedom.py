"""Exact degrees of freedom and per-Point freedom of a solved Sketch, with py-slvs as its own oracle.

Plan: docs/bug-report-2026-12-03-sketch-dof-plan.md, part 1b ("The DOF problem" says why `System.Dof` is not enough: it is exact only
for a system with no redundant equation, and this app's sketches carry redundant ones all the time).

From the solver (plan part 6, since py-slvs `1.0.6+didsa.2`): a code-0 solve is answered by SolveSpace's own count and free-parameter
test, and the probes below are the fallback. Since the plan's part 4 every converged solve is code 0 (no redundant equation), and then
`System::Solve` counts `Dof` = unknowns - equations exactly and, asked with `findFreeParams`, tests each unknown: drop its column from the
Jacobian at the solution and call it free if the rows stay independent, which for a full-rank Jacobian is exactly "its unit vector is not in
the row space", i.e. the solution set moves it to first order: what the probes measure. (The patch asks that of every column at once from
one orthonormalisation of the rows, rather than upstream's absolute rank cut per column: `backend/third_party/py-slvs/README.md`.) The base
solve below is asked for the flags, so the answer costs that one solve. Where they are not exact, `_from_solver_flags` declines and the probes answer, as before:
- a repeated "param = param" equation (a Vertical twice, a loop of Coincidents): substitution absorbs it with no redundancy flag, so `Dof` is
  one short and the parameter reads fixed (`test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not`); the patch counts such equations
  (`System.Absorbed`) and any of them sends the sketch to the probes;
- a free helper parameter (an ephemeral Point a constraint adds, `_PySlvsBuilder.ephemeral_point2d`): `Dof` counts it, so the count could
  hold a freedom no sketch Point shows; with every helper fixed the count is exactly the freedom of the sketch's own Points;
- a solve that is not code 0 (the base not accepted already answers "unknown" below, as before).
The patch also gives a parameter substitution removed the flag of the one it was replaced by (it read "not free" before). Measured side by
side with the probes on every analysis of the backend suite and on every saved sketch of both repos: see the plan's Progress row for part 6.

Method of the probes: tangent-space probing. Every free Point of the solved sketch is nudged by a small random vector and the system re-solved from
there. Newton's least-squares step brings the nudged state back onto the solution set along the shortest path, so the displacement
(re-solved minus solved) is, to first order, the nudge projected onto the tangent space of the solution set. Hence:

- the rank of k such displacements is min(k, DOF): adding probes until the rank stops growing gives the exact DOF;
- a Point that never moves in any probe is fixed; any other Point is free.

No Jacobian of our own is needed (the backend has residuals for only some constraint types; a hand-written Jacobian would be a second
set of equations that drifts from the solver's).

Pinned (never nudged, never free): the origin and the world axis Lines' tips (docs/origin-scope.md 5.3), `external_references`, every `FixedConstraint` Point (`Sketch.is_point_locked`). Never
drag anchors: freedom is a property of the sketch, not of the current drag. Provisional dimensions are left out exactly as the solve
leaves them out (`solver._solver_constraints`): a provisional radius that nothing else fixes is free, one an Equal Radius fixes is not.
A floating rigid shape (no tie to the origin) keeps its translation and rotation, so its Points come back free.

Details, each measured (see "Calibration" below):

- The nudge is `_NUDGE` x the sketch's bounding size, kept within [`_MIN_NUDGE`, `_MAX_NUDGE`] mm. Two errors pull opposite ways.
  py-slvs stops Newton at an absolute tolerance, which leaves about 2-4e-4 mm of noise in a displacement whatever the sketch's
  scale (measured on the slot scaled 0.1x to 100x), so in units of the nudge the noise is ~3e-4 / nudge: at 0.003 mm it reads
  0.1-0.15, at 0.03 mm 0.01. And a curved solution set (a point turning about a small centre) bends a displacement by about
  nudge / radius: a 1 mm nudge on a radius-5 feature of a 1,000 mm sketch read a false second DOF (0.19) under the plan's plain
  1e-3 x size. 0.02-0.05 mm keeps both small down to ~1 mm features.
- Only when there is real freedom can either error appear: a component with no freedom returns to the same place (its largest
  singular value measured <= 0.016), so "zero or not" (the padlock) is the robust part; the exact count above zero may read one
  high where features are well under 1 mm (curvature), which errs on the not-green side.
- On a redundant system (`result_code` 4/5) py-slvs's least-squares step is not always the shortest one: on the slot about 45% of
  probes slid far along the solution set (up to 70 x the nudge), which is no longer a first-order projection (a large rotation adds a
  scaling-like component, i.e. a false rank). A true projection is never longer than its nudge, so a displacement longer than
  `_PROJECTION_SLACK` x its nudge is dropped and another probe is made.
- Points split into independent components (Points tied by a constraint, transitively; pinned Points do not tie). A component's
  displacement block is its own projection, so each component gets its own rank and its own acceptance test, and probing stops when
  every component's rank has not grown for `_STABLE_PROBES` accepted probes in a row. Probes are shared: 25 separate rectangles
  need about as many probes as one.
- The rank counts singular values above `_SINGULAR_VALUE_THRESHOLD` (rows are in units of the nudge, which is a unit Gaussian per
  coordinate). Rows that are projections of Gaussians have singular values well above it once there are a few more rows than DOF.
  With 4 rows that did not grow the rank, a 1-DOF component reads as fixed with probability ~1e-5 (a chi-4 below 0.1), and four
  rows beyond the rank keep the chance of reading one too few below ~1e-3 for DOF up to 8 (simulated Gaussian rows).
- A Point is free when its share of the found tangent basis (the norm of its x, y block in the significant right singular vectors) is
  above `_POINT_SHARE_THRESHOLD`. That is scale-free: it does not depend on how large a random probe happened to be.
- The probes' count is the sum of the components' ranks, always. Part 1 did not take `System.Dof` at `result_code` 0, since it is not
  always exact there: SolveSpace solves "param = param" equations (Horizontal, Vertical, Coincident, zero distances) by substitution
  before its rank test, and a repeated one is absorbed there without a redundancy flag. A Line with Vertical twice solves with
  `result_code` 0 and `Dof` 2; it has 3. (Part 6 takes `Dof` only when the patched py-slvs reports nothing absorbed: "From the solver"
  above.) Capped at `_MAX_PROBES` probes (see the doubt rule below).
- "Solved" means exactly what it means for the main solve: `solver.solve_is_accepted` (code 0 with every measured dimension
  holding), on the probe's positions, which must also be finite. A looser rule (any code 4/5) would let a probe that broke a
  constraint add a false direction. (Until the plan's part 4 it also took the residual check and the Slot and Ellipse overrides.)
- Doubt is never reported as fixed. If the base system does not solve, the result is "unknown": every unpinned Point free, `dof`
  at least 1, `dof_is_lower_bound` True. A probe that does not solve gives no row and another is made. (The plan had it end the
  analysis. With py-slvs 1.0.6 as published, the answers depended on what the process had solved before: `SolveLinearSystem` left
  a singular row's value from the previous solve in the Newton step of any redundant system, so one failed solve of a particular
  sketch made the circle report fail from any nudge for the rest of the process. The backend now installs py-slvs built with a
  patch for that (`backend/third_party/py-slvs/`, plan section S), and the probes no longer fail on the backend's sketch tests (see
  "Calibration"); the rule stays, since one failed probe says little about the sketch.) A component that has not settled when the probes run out (still
  growing at the cap, or too few usable probes, e.g. every probe failing) reports its rank so far (at least 1) with
  `dof_is_lower_bound`, and all its Points free.
- A redundant sketch that no probe can solve reports doubt (a lower bound, every Point free): the doubt rule working, not a count
  it got wrong. Part 1 found one, a row of squares with shared edges and a height dimension on every square (the heights restate
  each other): it solved at its solution (code 5) but py-slvs 1.0.6 answered code 1 from any nudge, and so did the main solve. That
  was the state between solves above; with the patched build the row solves from a nudge and reads exact (tests:
  `test_sketch_freedom.py`, the rows of squares).
- The random nudges come from a fixed seed, so the same sketch always gets the same answer.

Calibration (2026-12-08, part 1, py-slvs 1.0.6 from PyPI as installed by DIDSA-VR `tools/setup_test_env.sh backend` then). Each
component's final singular values and point shares were logged across the backend's sketch tests (673 components, 86 of them in
redundant systems; `pytest -k` on sketch, solver, constraint, shape and pattern tests), plus the reports:

| | below the threshold (noise) | above it (signal) |
|---|---|---|
| singular values at the rank boundary | <= 0.064 (curvature, ~1 mm features) | >= 0.445 |
| largest singular value of a component | <= 0.016 (no freedom) | >= 0.65 (some freedom) |
| point shares | <= 3e-8 | >= 0.246 |

The reports alone: circle (DOF 1) signal 5.4-5.9, noise <= 1e-13; slot (DOF 3) signal >= 3.6, noise 4e-3 - 2.1e-2; lost-diameter
slot (DOF 3) signal >= 2.9, noise <= 6.6e-3; lost-diameter sketch 2 (DOF 0) every value <= 1e-31.

Re-measured 2026-12-08 for plan section S, before and after the patched py-slvs, with the logger kept as `tests/freedom_calibration.py`
(its docstring has the command: one process, `-k "sketch or solver or constraint or shape or pattern"`; 332 analyses, 502 components,
84 in redundant systems; part 1's own selection was not kept, hence the different count). "Before" is PyPI's 1.0.6, "after" the
patched `1.0.6+didsa.1`, same tests, same order:

| | before (1.0.6) | after (1.0.6+didsa.1) |
|---|---|---|
| probes on redundant systems: solved / not solved | 650 / 186 | 626 / 0 |
| probes elsewhere: solved / not solved | 2048 / 64 (all 64 in the test that makes every probe fail) | the same |
| sliding rate (rows dropped as slid), redundant / elsewhere | 37.4% / 4.3% (the slot report 11 of 18) | 34.7% / 4.3% (the slot report 9 of 16) |
| singular values at the rank boundary: noise / signal | <= 0.047 / >= 0.582 | <= 0.047 / >= 0.587 |
| largest singular value: no freedom / some | <= 0.0158 / >= 0.653 | the same |
| point shares: fixed / free | <= 2.7e-8 / >= 0.289 | the same |
| analyses that answered doubt, beyond the 4 tests that force it | 3: the redundant row of squares, two redundant-but-consistent answers in `test_sketch_solver_answers.py` | none |

The thresholds stand (the gaps barely moved). What the patch changed is that redundant systems now solve from a nudge: no probe fails,
and no analysis answers doubt for want of one. The sliding stays: it is how least squares steps on a redundant system, not the stale
state. And "before" is not one number: an earlier run of the same selection under 1.0.6, with a slightly different test file, had
62 failed probes on redundant systems instead of 186 and only the row of squares in doubt; the two "after" runs were identical.
"""

from __future__ import annotations

import copy
from dataclasses import dataclass, field

import numpy as np

from app.sketch.models import Point, Sketch
from app.sketch.solver import _SOLVE_GROUP, _build_system, read_solved_positions, solve_is_accepted

# Nudge: `_NUDGE` x the sketch's bounding size, kept within [`_MIN_NUDGE`, `_MAX_NUDGE`] mm (module docstring).
_NUDGE = 1e-3
_MIN_NUDGE = 0.02
_MAX_NUDGE = 0.05
# A projection is never longer than its nudge; a little slack for py-slvs's convergence noise.
_PROJECTION_SLACK = 1.05
# Singular value threshold, in units of a unit-Gaussian nudge. Observed gap (module docstring): noise <= 0.064, signal >= 0.445. The
# plan started from 0.2; 0.1 sits nearer the noise on purpose, since reading one DOF too many never shows green and one too few can.
_SINGULAR_VALUE_THRESHOLD = 0.1
# A Point's share of the tangent basis. Observed: fixed <= 3e-8, free >= 0.246 (a Point moving with ~100 others in one shared
# freedom, e.g. a large scaled shape, would read about 0.1). The plan's per-point tolerance, 0.05, carried over.
_POINT_SHARE_THRESHOLD = 0.05
# Accepted probes in a row with no rank growth before a component is done (3 measured fine; 4 for the 1e-5 above).
_STABLE_PROBES = 4
# Probe cap (plan: 64). A component still growing then reports a lower bound.
_MAX_PROBES = 64
# Fixed seed: same sketch, same answer.
_SEED = 20261203
# Answer from py-slvs's own count and free flags where they are exact (module docstring, "From the solver"); the probes otherwise.
# False only to measure or compare the probes (`tests/bench_freedom_cost.py`, `tests/freedom_side_by_side.py`).
_SOLVER_FLAGS = True

# Calibration hook, None in production: `tests/freedom_calibration.py` sets it to log what the thresholds above were chosen from.
# Called as `_observer(event, data)`: "probe" (whether a probe solved), "slid" (a component's row dropped as sliding), "component"
# (a component's final rows, whether it settled, the base solve's result code), "result" (the FreedomResult; the probes' answers only),
# "unknown" (the base did not solve), "solver_flags" (whether the flags answered, and if not why).
_observer = None


@dataclass(frozen=True)
class FreedomResult:
    """`dof`: the sketch's degrees of freedom with only its structural pins. `dof_is_lower_bound`: `dof` is not the exact count
    (the probe cap was reached, or the analysis could not decide): the truth is at least the rank found, and a part that could not
    be measured at all is counted as 1, so `dof` is never 0 on doubt. `free_point_ids`: every Point that can still move (on doubt,
    every Point that might); pinned Points are never in it. `answered_by`: "flags" (py-slvs's own count and free flags), "probes",
    "none" (no free Point: exact without a solve) or "unknown" (the base did not solve: doubt); not part of equality. Two counts are compared only when the same method gave both
    (`redundancy.check_redundancy`): the probes can be off by one where the flags are not."""

    dof: int
    dof_is_lower_bound: bool
    free_point_ids: frozenset[str]
    answered_by: str = field(default="probes", compare=False)


def pinned_point_ids(sketch: Sketch) -> frozenset[str]:
    """The Points the solver always holds: the origin and the world axis Lines' tips (`Sketch.origin_geometry_point_ids`), external references,
    `FixedConstraint` Points. Not drag anchors."""
    pinned = {point_id for point_id in sketch.points if sketch.is_point_locked(point_id)}
    pinned.update(sketch.origin_geometry_point_ids)
    return frozenset(pinned)


def unpinned_point_ids(sketch: Sketch) -> frozenset[str]:
    """Every Point that is not structurally pinned: what is reported free when nothing is known."""
    pinned = pinned_point_ids(sketch)
    return frozenset(point_id for point_id in sketch.points if point_id not in pinned)


def _components(free_ids: list[str], points_by_constraint: dict[str, set[str]]) -> list[list[int]]:
    """Indexes into `free_ids`, grouped into Points tied together by constraints (union-find). Pinned Points do not tie."""
    index = {point_id: i for i, point_id in enumerate(free_ids)}
    parent = list(range(len(free_ids)))

    def find(i: int) -> int:
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    for touched in points_by_constraint.values():
        members = [index[point_id] for point_id in touched if point_id in index]
        for other in members[1:]:
            parent[find(other)] = find(members[0])
    groups: dict[int, list[int]] = {}
    for i in range(len(free_ids)):
        groups.setdefault(find(i), []).append(i)
    return list(groups.values())


def _rank_and_basis(rows: list[np.ndarray]) -> tuple[int, np.ndarray]:
    """The number of singular values above the threshold, and the matching right singular vectors (rank x columns)."""
    if not rows:
        return 0, np.zeros((0, 0))
    _, singular_values, vt = np.linalg.svd(np.array(rows), full_matrices=False)
    rank = int((singular_values > _SINGULAR_VALUE_THRESHOLD).sum())
    return rank, vt[:rank]


def _unknown(sketch: Sketch, base_dof: int) -> FreedomResult:
    if _observer is not None:
        _observer("unknown", {})
    return FreedomResult(dof=max(base_dof, 1), dof_is_lower_bound=True, free_point_ids=unpinned_point_ids(sketch), answered_by="unknown")


def _from_solver_flags(system, builder, free_ids: list[str], base_code: int) -> FreedomResult | None:
    """The exact answer from py-slvs's own count and free flags (module docstring, "From the solver"), or None when they are not exact
    and the probes must answer: the solve was not code 0 (no rank test passed, so no count and no flags), substitution absorbed a
    repeated equation (`System.Absorbed`), or a helper parameter (an ephemeral Point some constraints add) is free, so the count may
    hold freedom no sketch Point shows. `system` has been solved with `findFreeParams=True` and accepted (`_solved`)."""
    reason = None
    if base_code != 0:
        reason = "not code 0"
    elif system.Absorbed != 0:
        reason = "absorbed"
    params_of = {
        point_id: (system.getEntityParam(builder.handle_for_point(point_id), 0), system.getEntityParam(builder.handle_for_point(point_id), 1))
        for point_id in builder.solved_point_ids()
    }
    if reason is None:
        own = {param for pair in params_of.values() for param in pair}
        # Handles are numbered from 1 in the order they were added (`addParamV`); the solve group holds the unknowns.
        if any(
            system.getParam(param).free
            for param in range(1, system.ParamHandle + 1)
            if param not in own and system.getParam(param).group == _SOLVE_GROUP
        ):
            reason = "a helper parameter is free"
    if _observer is not None:
        _observer("solver_flags", {"used": reason is None, "reason": reason, "base_code": base_code})
    if reason is not None:
        return None
    free = frozenset(point_id for point_id in free_ids if any(system.getParam(param).free for param in params_of[point_id]))
    return FreedomResult(dof=system.Dof, dof_is_lower_bound=False, free_point_ids=free, answered_by="flags")


def _solved(sketch: Sketch, code: int, positions: dict[str, tuple[float, float]]) -> bool:
    """Whether a solve landed on a solution, by exactly the main solve's rule (`solver.solve_is_accepted`: code 0 and the measured
    dimensions holding), checked on a scratch copy at `positions`. A position that is
    not finite never counts (`solve_is_accepted` refuses it)."""
    scratch = copy.copy(sketch)
    scratch.points = {point_id: Point(id=point_id, x=x, y=y) for point_id, (x, y) in positions.items()}
    return solve_is_accepted(scratch, code)


def analyse_freedom(sketch: Sketch, *, solver_flags: bool | None = None) -> FreedomResult:
    """The exact DOF and the free Points of `sketch`, whose Points must already sit on a solution (call it after a converged
    `solve_sketch`). Does not change `sketch`. See the module docstring for the method and its limits. `solver_flags` False: the
    probes answer even where the flags would (None: `_SOLVER_FLAGS`)."""
    use_flags = _SOLVER_FLAGS if solver_flags is None else solver_flags
    pinned = pinned_point_ids(sketch)
    free_ids = [point_id for point_id in sketch.points if point_id not in pinned]
    if not free_ids:
        # Exact without a solve: the DOF counts the free Points' parameters, and there are none. (Whether the pinned Points satisfy
        # their constraints is the main solve's question, not a freedom; this is only called after it converged.)
        return FreedomResult(dof=0, dof_is_lower_bound=False, free_point_ids=frozenset(), answered_by="none")

    # The base: the same system with structural pins only, solved from where the sketch is (already a solution, so this only
    # settles py-slvs's own tolerance). Displacements are measured from here, not from the stored positions.
    structural_pins = frozenset(sketch.external_references)
    scratch = {point_id: Point(id=point_id, x=point.x, y=point.y) for point_id, point in sketch.points.items()}
    system, builder, _, points_by_constraint = _build_system(sketch, scratch, structural_pins)
    # With `findFreeParams`, a code-0 solve also runs SolveSpace's free-parameter test (module docstring, "From the solver").
    base_code = system.solve(group=_SOLVE_GROUP, reportFailed=False, findFreeParams=use_flags)
    base_dof = system.Dof  # the count when `_from_solver_flags` answers; otherwise only for the fallback below
    base = read_solved_positions(system, builder)
    if not _solved(sketch, base_code, base):
        return _unknown(sketch, base_dof)
    if use_flags:
        from_flags = _from_solver_flags(system, builder, free_ids, base_code)
        if from_flags is not None:
            return from_flags

    xs = [x for x, _ in base.values()]
    ys = [y for _, y in base.values()]
    nudge = min(max(_NUDGE * max(max(xs) - min(xs), max(ys) - min(ys)), _MIN_NUDGE), _MAX_NUDGE)

    components = _components(free_ids, points_by_constraint)
    # Column indexes (x, y interleaved) of each component.
    columns = [np.array([2 * i + axis for i in members for axis in (0, 1)]) for members in components]
    rows: list[list[np.ndarray]] = [[] for _ in components]
    ranks = [0] * len(components)
    stable = [0] * len(components)
    base_vector = np.array([base[point_id][axis] for point_id in free_ids for axis in (0, 1)])
    rng = np.random.default_rng(_SEED)

    for _ in range(_MAX_PROBES):
        if all(count >= _STABLE_PROBES for count in stable):
            break
        direction = rng.standard_normal(2 * len(free_ids))
        probe_points = {point_id: Point(id=point_id, x=x, y=y) for point_id, (x, y) in base.items()}
        for i, point_id in enumerate(free_ids):
            probe_points[point_id] = Point(
                id=point_id, x=base_vector[2 * i] + nudge * direction[2 * i], y=base_vector[2 * i + 1] + nudge * direction[2 * i + 1]
            )
        probe, probe_builder, _, _ = _build_system(sketch, probe_points, structural_pins)
        probe_code = probe.solve(group=_SOLVE_GROUP, reportFailed=False)
        solved = read_solved_positions(probe, probe_builder)
        probe_solved = _solved(sketch, probe_code, solved)
        if _observer is not None:
            _observer("probe", {"solved": probe_solved, "base_code": base_code})
        if not probe_solved:
            # No row from it (module docstring: py-slvs 1.0.6 unpatched answered by the process's history, so one failed probe is not a
            # reason to drop the others). A component that never gets enough rows is reported unsettled below (all its Points free).
            continue
        displacement = (np.array([solved[point_id][axis] for point_id in free_ids for axis in (0, 1)]) - base_vector) / nudge

        for c, cols in enumerate(columns):
            if stable[c] >= _STABLE_PROBES:
                continue
            row = displacement[cols]
            if np.linalg.norm(row) > _PROJECTION_SLACK * np.linalg.norm(direction[cols]):
                if _observer is not None:
                    _observer("slid", {"base_code": base_code})
                continue  # slid along the solution set: not a projection (module docstring)
            rows[c].append(row)
            try:
                rank, _ = _rank_and_basis(rows[c])
            except np.linalg.LinAlgError:
                return _unknown(sketch, base_dof)  # the SVD did not converge: no count to trust
            stable[c] = stable[c] + 1 if rank == ranks[c] else 0
            ranks[c] = rank

    free: set[str] = set()
    dof = 0
    lower_bound = False
    for c, members in enumerate(components):
        if _observer is not None:
            _observer("component", {"rows": list(rows[c]), "settled": stable[c] >= _STABLE_PROBES, "base_code": base_code})
        if stable[c] < _STABLE_PROBES:
            # Still growing at the cap, or too few usable probes: the rank so far (at least 1) is a lower bound, and every Point of
            # the component is reported free, since a direction not found yet could move any of them. Never green on doubt.
            lower_bound = True
            dof += max(ranks[c], 1)
            free.update(free_ids[i] for i in members)
            continue
        try:
            rank, basis = _rank_and_basis(rows[c])
        except np.linalg.LinAlgError:
            return _unknown(sketch, base_dof)
        dof += rank
        if rank == 0:
            continue
        shares = np.sqrt((basis.reshape(rank, len(members), 2) ** 2).sum(axis=(0, 2)))
        free.update(free_ids[members[k]] for k in range(len(members)) if shares[k] > _POINT_SHARE_THRESHOLD)

    result = FreedomResult(dof=dof, dof_is_lower_bound=lower_bound, free_point_ids=frozenset(free))
    if _observer is not None:
        _observer("result", {"result": result, "base_code": base_code})
    return result

