"""Refusing a new constraint or dimension that repeats what the sketch already says (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 4a).

A constraint the sketch already implies adds an equation that does not lower its degrees of freedom. py-slvs then solves a redundant system:
`result_code` 4/5, `System.Dof` not set, and slower, less certain answers everywhere downstream (the plan's "The DOF problem"). So the create
path asks, before it adds anything: solve the sketch as it is and with the new constraint (each on a scratch copy, with the freedom analysis of
part 1); when both converge, both counts are exact and the count did not drop, the new constraint is redundant and is refused (owner decision,
2026-12-03: dimensions as well as relations; nothing is turned into a reference dimension).

What is not refused here:
- A conflicting constraint (the solve with it does not converge): it is created as before, and the clients' take-back flow removes it.
- Doubt: when either analysis is a lower bound (`dof_is_lower_bound`), the constraint is created as before. Refusing needs an exact answer.
- A sketch that does not converge before the new constraint: nothing to compare with, so it is created as before.
- A constraint the solve has to move geometry for (the review of PR #461, found by DIDSA-VR's e2e): a constraint the sketch already implies
  already holds where the sketch is (implied with another value would be a conflict), so solving with it moves nothing. When it moves a Point
  (by more than `_MOVED_MM`), it is not implied and is created; the two counts would also be read at two different configurations, which can
  differ (a sketch of two circles and a free point read 19 before a Circle-Circle distance and 20 after it, both "exact"). Only when nothing
  moved are both analyses run, at the same solution, and the count must be exactly the same to refuse (a count that rose is a counting error:
  doubt). This also keeps the common case cheap: a dimension typed with a new value costs two plain solves, not two analyses.

Since the plan's deletion step (part 4), a converged solve is `result_code` 0 and nothing else. A sketch that converges before the new
constraint and answers 4 / 5 (redundant) with it, solved from where "before" left the Points and with nothing moved, gains an equation that
holds and that py-slvs's rank test finds dependent: refused without the freedom analysis (`implied_by_rank`), for two plain solves. This is
also the restatement py-slvs cannot probe (a second Horizontal on a line-drawn rectangle with a line-to-line distance: code 5 where it is,
code 1 from any nudge), which part 4a had to create as doubt. "After" at code 0 still needs the counts: SolveSpace absorbs a repeated
substitution equation (Vertical twice) without a redundancy flag.
"""

from __future__ import annotations

import copy
import math
from dataclasses import dataclass

from app.sketch.models import Sketch
from app.sketch.solver import SolveResult, _measured_dimensions_hold, constraints_not_holding, solve_sketch


# How far a Point may move when the new constraint is solved in and still count as "nothing moved". py-slvs's noise is absolute (2-4e-4 mm,
# freedom.py's calibration); the bound only decides whether the analyses run, so either side of it is safe: a move above it creates the
# constraint as before, one below it is decided by the two counts at (almost) the same solution.
_MOVED_MM = 1e-3


@dataclass(frozen=True)
class RedundancyCheck:
    """The two solves the decision was made from (scratch copies; the sketch itself is never touched). `analysed`: whether the freedom analysis
    ran (both plain solves converged and nothing moved); without it `before` / `after` are plain solves (`freedom=False`) and nothing is refused.
    `moved`: the largest distance a Point moved between the two plain solves (mm). `implied_by_rank`: "before" converged and "after" answered
    4 / 5 with nothing moved (see the module docstring); the analyses are not run then. Neither solve carries a failed list (`find_failed`)."""

    before: SolveResult
    after: SolveResult
    analysed: bool
    moved: float
    implied_by_rank: bool = False

    @property
    def redundant(self) -> bool:
        """True on py-slvs's rank answer (`implied_by_rank`) or on an exact answer at one solution: analysed, both converged, neither count
        a lower bound, the same count."""
        if self.implied_by_rank:
            return True
        before, after = self.before, self.after
        if not self.analysed or not (before.converged and after.converged):
            return False
        if before.dof_is_lower_bound or after.dof_is_lower_bound:
            return False
        return after.dof == before.dof


def check_redundancy(before: Sketch, after: Sketch) -> RedundancyCheck:
    """Solves a deep copy of `before` (the sketch as it is), then a deep copy of `after` (the same sketch with the new constraint added) started
    from where that solve left the Points, both plainly; when both converge and no Point moved, reads the freedom analysis of each at exactly
    those solved positions. Neither argument is changed.

    Starting `after` from the solved `before` matters when the stored sketch is not at a solution (a Point edited with no solve since): an
    implied constraint still moves nothing from there, where two solves from the unsolved start could land apart."""
    plain_before = copy.deepcopy(before)
    # `find_failed=False`: only convergence is read here, never the failed list (its search was nearly all of a refusal's cost).
    before_result = solve_sketch(plain_before, freedom=False, find_failed=False)
    plain_after = copy.deepcopy(after)
    for point_id, point in plain_before.points.items():
        if point_id in plain_after.points:
            plain_after.points[point_id].x, plain_after.points[point_id].y = point.x, point.y
    after_result = solve_sketch(plain_after, freedom=False, find_failed=False)
    moved = max(
        (
            math.hypot(point.x - plain_before.points[point_id].x, point.y - plain_before.points[point_id].y)
            for point_id, point in plain_after.points.items()
            if point_id in plain_before.points
        ),
        default=0.0,
    )
    # The rank answer alone does not say the new constraint holds: py-slvs answers 4 / 5 for an inconsistent system too, and its
    # best-effort positions may barely move. So the new constraint must hold where the sketch is, checked alone and to its own size
    # (`constraints_not_holding`), and a side-specific measured dimension (a helper Point on the wrong side, not a sketch Point and
    # so not in `moved`) must hold too, as `solve_is_accepted` would have asked.
    new_constraint_ids = [constraint_id for constraint_id in plain_after.constraints if constraint_id not in plain_before.constraints]
    if (
        before_result.converged
        and after_result.result_code in (4, 5)
        and moved <= _MOVED_MM
        and _measured_dimensions_hold(plain_after)
        and not constraints_not_holding(plain_after, new_constraint_ids)
    ):
        return RedundancyCheck(before=before_result, after=after_result, analysed=False, moved=moved, implied_by_rank=True)
    if not (before_result.converged and after_result.converged) or not moved <= _MOVED_MM:
        return RedundancyCheck(before=before_result, after=after_result, analysed=False, moved=moved)
    # Imported here, as solve_sketch does (`freedom` builds its probe systems with the solver's own helpers).
    from app.sketch import freedom

    analyses = [freedom.analyse_freedom(plain_before), freedom.analyse_freedom(plain_after)]
    # The same method for both counts (plan part 6): the flags may answer one side and the probes the other (the new constraint adds a
    # helper Point, or absorbs an equation), and the probes can read one off where the flags do not, so a count that dropped could read
    # the same. Then both are the probes' (the old rule).
    # (A lower bound on either side is never refused, so there is nothing to re-answer then.)
    if {analysis.answered_by for analysis in analyses} == {"flags", "probes"} and not any(a.dof_is_lower_bound for a in analyses):
        analyses = [
            freedom.analyse_freedom(solved, solver_flags=False) if analysis.answered_by == "flags" else analysis
            for analysis, solved in zip(analyses, (plain_before, plain_after))
        ]
    for result, analysis in zip((before_result, after_result), analyses):
        result.dof = analysis.dof
        result.dof_is_lower_bound = analysis.dof_is_lower_bound
        result.free_point_ids = sorted(analysis.free_point_ids)
    return RedundancyCheck(before=before_result, after=after_result, analysed=True, moved=moved)
