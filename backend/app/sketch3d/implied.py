"""What a sketch already says, and what is to blame when it cannot be solved. Both look at every relation and size as equations on the
points' own coordinates (three for each point), shared coordinates included, so that a `same` is judged like anything else.

An item is implied when its equations add nothing to the ones before it: their derivatives lie in the span of the others', and it goes
on holding when the sketch is moved a little in every way the others allow. The second half is there because the first is only true to
first order: with three points in a row, "a to c is 200" looks implied by two lengths of 100, and is not."""

from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np

from app.sketch3d.equations import Collapsed, Positions, axes_of
from app.sketch3d.models import AXES, ORIGIN, Item
from app.sketch3d.solver import Equation, Problem, Span, least_change


@dataclass
class Implied:
    """`whole`: ids that add nothing. `axes`: for a `same` of which only a part adds something, the letters that do."""

    whole: set[str] = field(default_factory=set)
    axes: dict[str, str] = field(default_factory=dict)


class _Points:
    """Some points of a problem with three free numbers each (the origin has none), and equations on them."""

    def __init__(self, problem: Problem, eqs: list[Equation], at: Positions):
        self.problem, self.equations = problem, eqs
        self.ids = sorted({p for e in eqs for p in problem.points_of(e.item)} - {ORIGIN})
        self.column = {point_id: 3 * n for n, point_id in enumerate(self.ids)}
        self.x = np.array([at[point_id] for point_id in self.ids]).ravel()

    def assemble(self, x: np.ndarray, eqs: list[Equation] | None = None) -> tuple[np.ndarray, np.ndarray, list[slice], Positions]:
        at: Positions = {ORIGIN: (0.0, 0.0, 0.0)}
        for point_id, c in self.column.items():
            at[point_id] = (float(x[c]), float(x[c + 1]), float(x[c + 2]))
        rows = [e.rows(at) for e in (self.equations if eqs is None else eqs)]
        matrix = np.zeros((sum(map(len, rows)), len(x)))
        residuals, slices, n = np.zeros(len(matrix)), [], 0
        for item_rows in rows:
            slices.append(slice(n, n + len(item_rows)))
            for residual, grad in item_rows:
                residuals[n] = residual
                for point_id, g in grad.items():
                    if point_id != ORIGIN:
                        c = self.column[point_id]
                        matrix[n, c : c + 3] += g
                n += 1
        return residuals, matrix, slices, at


def _apart(problem: Problem, eqs: list[Equation]) -> list[list[Equation]]:
    """The equations in lists that share no point (but the origin), each in the order given."""
    parent: dict[str, str] = {}

    def find(p: str) -> str:
        while parent.setdefault(p, p) != p:
            parent[p] = parent[parent[p]]
            p = parent[p]
        return p

    owner = []
    for e in eqs:
        points = [p for p in problem.points_of(e.item) if p != ORIGIN]
        for p in points[1:]:
            parent[find(p)] = find(points[0])
        owner.append(points[0])
    lists: dict[str, list[Equation]] = {}
    for e, p in zip(eqs, owner):
        lists.setdefault(find(p), []).append(e)
    return list(lists.values())


def find_implied(problem: Problem, order: list[Item], only: set[str]) -> Implied:
    """What of `only` adds nothing to the items before it in `order` (all of them hold in `problem`). Only groups with one of `only`
    in them are looked at."""
    found = Implied()
    at = problem.at(problem.places(problem.x))
    for eqs in _apart(problem, [problem.equation(item) for item in order]):
        if any(e.item.id in only for e in eqs):
            _in_group(_Points(problem, eqs, at), only, found)
    return found


def _in_group(points: _Points, only: set[str], found: Implied) -> None:
    _, matrix, slices, at = points.assemble(points.x)
    span = Span(len(points.x))
    joined: dict[tuple[str, int], tuple[str, int]] = {}

    def root(c: tuple[str, int]) -> tuple[str, int]:
        while joined.get(c, c) != c:
            c = joined[c]
        return c

    whole: list[Equation] = []
    partly: list[tuple[Equation, list[int]]] = []  # the rows that add nothing
    for e, rows in zip(points.equations, slices):
        item = e.item
        adds = [span.add(row) for row in e.independent_rows(matrix[rows], at)]
        if item.kind == "same":
            spare = []
            for n, k in enumerate(axes_of(item)):
                one, other = root((item.points[0], k)), root((item.points[1], k))
                if not adds[n] and one != other:  # said by equations; what only repeats other `same`s does no harm
                    spare.append(n)
                joined[one] = other
            if any(adds) and spare and item.id in only:
                partly.append((e, spare))
        if not any(adds) and item.id in only:
            whole.append(e)
    if not whole and not partly:
        return
    out = {e.item.id for e in whole}
    left_out = np.zeros(len(matrix), dtype=bool)
    asked: list[tuple[Equation, list[int] | None, list[int]]] = []  # the item, the rows of a `same` to ask about, all as row numbers
    for e, rows in zip(points.equations, slices):
        spare = next((spare for one, spare in partly if one is e), None)
        if e.item.id in out or spare is not None:
            numbers = [rows.start + n for n in (range(rows.stop - rows.start) if spare is None else spare)]
            left_out[numbers] = True
            asked.append((e, spare, numbers))
    bends = _bends_away(points, matrix, left_out, span)
    for e, spare, numbers in asked:
        if bends[numbers].any():
            continue
        if spare is None:
            found.whole.add(e.item.id)
        else:
            found.axes[e.item.id] = "".join(AXES[k] for n, k in enumerate(axes_of(e.item)) if n not in spare)


def _bends_away(points: _Points, matrix: np.ndarray, asked: np.ndarray, span: Span) -> np.ndarray:
    """Which of the rows `asked` stop holding when the sketch moves as the other rows let it, though to first order they do not.

    Each is a sum of the others, to first order: g = l . F. Along a way z that the others leave free, what g is off by is then half of
    z . (g - l . F)'' . z, worked out from the exact derivatives a very little to either side. No step has to be solved, so a short
    line in a long frame does not hide it."""
    bends = np.zeros(len(matrix), dtype=bool)
    try:
        shares = least_change(matrix[~asked].T, matrix[asked].T) if (~asked).any() else np.zeros((0, int(asked.sum())))
        random = np.random.default_rng(1)
        step = 1e-4 * _shortest(points)
        for _ in range(3):
            way = random.normal(size=len(points.x))
            way -= span.basis.T @ (span.basis @ way)
            sides = [points.assemble(points.x + side * step * way)[1] @ way for side in (1, -1)]
            off = (sides[0] - sides[1]) / (2 * step)
            bends[asked] |= np.abs(off[asked] - shares.T @ off[~asked]) > 1e-3
    except (Collapsed, np.linalg.LinAlgError):
        bends[asked] = True  # in doubt it is kept
    return bends


def _shortest(points: _Points) -> float:
    lines = points.problem.lines.values()
    at = {p: points.x[c : c + 3] for p, c in points.column.items()}
    at[ORIGIN] = np.zeros(3)
    lengths = [float(np.linalg.norm(at[line.a] - at[line.b])) for line in lines if line.a in at and line.b in at]
    return min([1.0, *lengths])


def blamed(problem: Problem, failed: list[Equation]) -> list[str]:
    """The relations and sizes that contradict each other; none when a solution exists but could not be reached. All of them are given
    a little, so that together they are off by as little as can be: the ones that are then still off are the ones in the conflict."""
    ids = {item.id for item in problem.items} if problem.shared.clash else {e.item.id for e in failed}
    names: set[str] = set()
    at = {p: tuple(c / problem.scale for c in xyz) for p, xyz in problem.shared.points.items()}
    for eqs in _apart(problem, [problem.equation(item) for item in problem.items]):
        if not any(e.item.id in ids for e in eqs):
            continue
        points = _Points(problem, eqs, at)
        try:
            names |= _still_off(points)
        except (Collapsed, np.linalg.LinAlgError):
            names |= {e.item.id for e in eqs if e.item.id in ids}
    return [item.id for item in (*problem.sketch.sizes, *problem.sketch.relations) if item.id in names]


def _still_off(points: _Points) -> set[str]:
    x, damping = points.x, 1e-3
    residuals, matrix, slices, _ = points.assemble(x)
    for _ in range(60):
        slope = matrix.T @ residuals
        if np.linalg.norm(slope) < 1e-12:
            break
        step = np.linalg.solve(matrix.T @ matrix + damping * np.eye(len(x)), slope)
        try:
            new_residuals, new_matrix, _, _ = points.assemble(x - step)
        except Collapsed:
            damping *= 10
            continue
        now, then = float(new_residuals @ new_residuals), float(residuals @ residuals)
        if now < then:
            x, residuals, matrix, damping = x - step, new_residuals, new_matrix, max(damping / 5, 1e-10)
            if now > then * (1 - 1e-7):
                break
        else:
            damping *= 5
            if damping > 1e8:
                break
    worst = float(np.abs(residuals).max())
    if worst < 1e-7:
        return set()  # nothing contradicts: the way there is what failed
    off = (float(np.abs(residuals[rows]).max()) for rows in slices)
    return {e.item.id for e, size in zip(points.equations, off) if size > 0.01 * worst}
