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
"""

from __future__ import annotations

import copy
from dataclasses import dataclass

from app.sketch.models import Sketch
from app.sketch.solver import SolveResult, solve_sketch


@dataclass(frozen=True)
class RedundancyCheck:
    """The two solves the decision was made from (scratch copies; the sketch itself is never touched)."""

    before: SolveResult
    after: SolveResult

    @property
    def redundant(self) -> bool:
        """True only on an exact answer: both converged, neither count a lower bound, and the new constraint did not lower the DOF."""
        before, after = self.before, self.after
        if not (before.converged and after.converged):
            return False
        if before.dof_is_lower_bound or after.dof_is_lower_bound:
            return False
        return after.dof >= before.dof


def check_redundancy(before: Sketch, after: Sketch) -> RedundancyCheck:
    """Solves deep copies of `before` (the sketch as it is) and `after` (the same sketch with the new constraint added) with the freedom
    analysis on, and returns both answers. Neither argument is changed."""
    return RedundancyCheck(before=solve_sketch(copy.deepcopy(before)), after=solve_sketch(copy.deepcopy(after)))
