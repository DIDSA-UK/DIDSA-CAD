"""Solving a 3D sketch: the shared coordinates of `shared`, py-slvs for the rest, and this module's own judgement of the answer.

How an answer is accepted (the gate of brief A; docs/fabrications-investigation.md, 3.2):
- py-slvs is tried first. Its result code is not used: 5 ("over-defined") comes with right answers, and 0 says nothing about sides.
- Its answer, or the starting positions if it has none or the group is large, goes through a few Newton steps on `equations`, and is
  accepted only when every equation holds to `HOLDS` and no line has lost its length.
- It must also be the answer the sketch *moves to* from where it is, not another one that fits: the points must land near where the
  first Newton step pointed, and no corner may turn over on the way (`_same_way_up`). Otherwise the change is made in stages, each
  under the same test. When no stage is small enough, the change is refused.

Each group of points that share no equation with the others is solved by itself, so a loose frame cannot disturb another."""

from __future__ import annotations

from collections.abc import Iterable

import numpy as np

from app.sketch3d import equations
from app.sketch3d.equations import Collapsed, Positions, Rows, Side
from app.sketch3d.models import (
    ORIGIN,
    SAME_PLACE,
    EdgeAt,
    Item,
    PlaneAt,
    PointAt,
    Relation3D,
    Resolved,
    Size3D,
    Sketch3D,
    Vec,
    cross,
    norm,
    sub,
    times,
)
from app.sketch3d.shared import Coordinate, Shared
from app.sketch3d.slvs_system import SlvsSystem

# In units of the sketch's size, and in radians. 1e-9 of a 40 m frame is 0.00004 mm.
HOLDS = 1e-9
_NEWTON_STOP = 1e-13
_SMALLEST_STAGE = 1 / 256
# py-slvs's time grows with the cube of the equations (4 s at 1,000, where a Newton step takes 0.06 s), so a larger group goes without.
_PY_SLVS_UP_TO = 200
# A row of the (normalised) equations this near the span of the others adds nothing.
INDEPENDENT = 1e-6


def is_lost(item: Item, resolved: Resolved) -> bool:
    """Names something of the part that could not be found."""
    return item.part is not None and item.id not in resolved


def least_change(matrix: np.ndarray, wanted: np.ndarray) -> np.ndarray:
    """The smallest x with matrix @ x = wanted, as near as can be when the rows repeat each other (so not np.linalg.solve alone)."""
    size = np.linalg.norm(matrix, axis=1)
    size[size < 1e-12] = 1.0
    a, b = matrix / size[:, None], (wanted.T / size).T
    rows, columns = a.shape
    if rows <= columns:
        return a.T @ np.linalg.solve(a @ a.T + 1e-12 * np.eye(rows), b)
    return np.linalg.solve(a.T @ a + 1e-12 * np.eye(columns), a.T @ b)


class Span:
    """The space spanned by the rows added so far (Gram-Schmidt, twice for accuracy), to ask whether a row adds to it."""

    def __init__(self, columns: int):
        self._basis = np.zeros((columns, columns))
        self.rank = 0

    @property
    def basis(self) -> np.ndarray:
        return self._basis[: self.rank]

    def add(self, row: np.ndarray) -> bool:
        length = float(np.linalg.norm(row))
        if length < 1e-9 or self.rank == len(self._basis):
            return False
        rest = row / length
        for _ in range(2):
            rest = rest - self.basis.T @ (self.basis @ rest)
        left = float(np.linalg.norm(rest))
        if left < INDEPENDENT:
            return False
        rest = rest / left
        self._basis[self.rank] = rest - self.basis.T @ (self.basis @ rest)
        self._basis[self.rank] /= np.linalg.norm(self._basis[self.rank])
        self.rank += 1
        return True


class Equation:
    """One item's rows, and which columns (free coordinates) they can touch."""

    def __init__(self, item: Item, rows: Rows, where, side: Side, direction):
        self.item, self.rows, self.where, self.side, self._direction = item, rows, where, side, direction
        self.columns: set[int] = set()

    def independent_rows(self, matrix: np.ndarray, at: Positions) -> np.ndarray:
        """`matrix` (this item's rows) with each three-row form brought down to its two independent rows."""
        if self._direction is None:
            return matrix
        u = self._direction(at)
        k = min(range(3), key=lambda axis: abs(u[axis]))
        first = equations.unit(cross(u, equations.UNIT[k]))
        across = np.array([first, cross(u, first)])
        return np.vstack([across @ matrix[i : i + 3] for i in range(0, len(matrix), 3)])


class Group:
    """Equations and columns that touch no other group's."""

    def __init__(self, equations_: list[Equation], columns: list[int]):
        self.equations, self.columns = equations_, columns


class Problem:
    """A sketch ready to solve. `sides`: the side or quarter each size keeps (`equations.side_of`)."""

    def __init__(self, sketch: Sketch3D, resolved: Resolved, sides: dict[str, Side]):
        self.sketch, self.resolved = sketch, resolved
        self.lines = {line.id: line for line in sketch.lines}
        self.ids = [ORIGIN, *(point.id for point in sketch.points)]
        stored = np.array([(0.0, 0.0, 0.0), *(point.at for point in sketch.points)])
        self.scale = _scale(stored, sketch)
        self.items: list[Item] = [i for i in (*sketch.sizes, *sketch.relations) if i.kind == "follow" or not is_lost(i, resolved)]
        self.lost = [i.id for i in (*sketch.sizes, *sketch.relations) if is_lost(i, resolved)]

        self.shared = Shared(sketch.points, self.lines, [i for i in self.items if isinstance(i, Relation3D)], resolved)

        # One number for each group of shared coordinates: the free ones first, then the fixed ones.
        self.roots: list[Coordinate] = []
        fixed: list[Coordinate] = []
        first: dict[Coordinate, float] = {}
        coordinate = [[self.shared.root(point_id, k) for k in range(3)] for point_id in self.ids]
        for row, roots in enumerate(coordinate):
            for k, root in enumerate(roots):
                if root not in first:
                    first[root] = stored[row, k]  # the point drawn first says where the others go
                    (fixed if root in self.shared.fixed else self.roots).append(root)
        number = {root: n for n, root in enumerate((*self.roots, *fixed))}
        columns = [[number[root] for root in roots] for roots in coordinate]
        self.index = np.array(columns)
        self.columns_of = dict(zip(self.ids, columns))
        self.free = len(self.roots)
        self._stored = np.array([first[root] for root in (*self.roots, *fixed)])
        self._fixed_mm = np.array([self.shared.fixed[root] for root in fixed])
        self.start = self._stored / self.scale
        self.x = self.start[: self.free].copy()
        self._fixed_from = self.start[self.free :]
        self._fixed_to = self._fixed_mm / self.scale
        self.position_of = {point_id: n for n, point_id in enumerate(self.ids)}

        self.sides = sides
        self.equations = [self.equation(item) for item in self.items if item.kind != "same"]
        self.equations = [e for e in self.equations if e.item.kind not in ("pinned", "follow")]
        for e in self.equations:
            e.columns = {c for p in self.points_of(e.item) for c in self.columns_of[p] if c < self.free}
        self._corners()

    # Building.

    def points_of(self, item: Item) -> list[str]:
        ends = [end for line_id in item.lines for end in (self.lines[line_id].a, self.lines[line_id].b)]
        return [*item.points, *ends]

    def equation(self, item: Item) -> Equation:
        where = self.resolved.get(item.id)
        if item.kind == "pinned" or (item.kind == "follow" and where is None):
            where = PointAt(tuple(self.shared.points[item.points[0]]))
        if where is not None:
            point = times(self.shared.snapped(where.point), 1 / self.scale)
            if isinstance(where, PlaneAt):
                where = PlaneAt(point, where.normal)
            elif isinstance(where, EdgeAt):
                where = EdgeAt(point, where.direction)
            else:
                where = PointAt(point)
        side = self.sides.get(item.id, (1.0, 1.0) if item.kind == "slope" else 1.0)
        rows = equations.rows_of(item, self.lines, where, side, self.scale)
        direction = None
        if item.kind in ("on_line", "in_line", "parallel"):
            line = self.lines[item.lines[0]]
            direction = lambda at: equations.unit(sub(at[line.b], at[line.a]))  # noqa: E731
        elif item.kind == "square_to":
            direction = lambda at: equations.tidy_direction(where.normal)  # noqa: E731
        elif item.kind == "on_edge":
            direction = lambda at: equations.tidy_direction(where.direction)  # noqa: E731
        return Equation(item, rows, where, side, direction)

    def _corners(self) -> None:
        """Every corner's lines, two and three at a time, for `_same_way_up`, and each line's ends."""
        n = self.position_of
        self.line_ends = np.array([(n[line.a], n[line.b]) for line in self.sketch.lines], dtype=int).reshape(-1, 2)
        meeting: dict[int, list[int]] = {}
        for a, b in self.line_ends.tolist():
            meeting.setdefault(a, []).append(b)
            meeting.setdefault(b, []).append(a)
        pairs, triples = [], []
        for corner, others in meeting.items():
            count = len(others)
            for i in range(count if count > 2 else count - 1):
                pairs.append((corner, others[i], others[(i + 1) % count]))
            for i in range(count if count > 3 else count - 2):
                triples.append((corner, others[i], others[(i + 1) % count], others[(i + 2) % count]))
        self._pairs = np.array(pairs, dtype=int).reshape(-1, 3)
        self._triples = np.array(triples, dtype=int).reshape(-1, 4)

    def groups(self) -> list[Group]:
        parent = list(range(self.free))

        def find(c: int) -> int:
            while parent[c] != c:
                parent[c] = parent[parent[c]]
                c = parent[c]
            return c

        for e in self.equations:
            first, *rest = e.columns or [None]
            for c in rest:
                parent[find(c)] = find(first)
        members: dict[int, Group] = {}
        for c in range(self.free):
            members.setdefault(find(c), Group([], [])).columns.append(c)
        for e in self.equations:
            if e.columns:
                members[find(next(iter(e.columns)))].equations.append(e)
        return [group for group in members.values() if group.equations]

    # Positions and residuals.

    def places(self, x: np.ndarray, t: float = 1.0) -> np.ndarray:
        """Every point's position (one row each) with the free coordinates at `x` and the fixed ones `t` of the way to where they go."""
        fixed = self._fixed_from + t * (self._fixed_to - self._fixed_from) if t != 1.0 else self._fixed_to
        return np.concatenate((x, fixed))[self.index]

    def at(self, places: np.ndarray) -> Positions:
        return dict(zip(self.ids, map(tuple, places.tolist())))

    def residuals(self, eqs: Iterable[Equation], at: Positions) -> np.ndarray:
        return np.array([row[0] for e in eqs for row in e.rows(at)])

    def _assemble(self, eqs: list[Equation], columns: list[int], at: Positions) -> tuple[np.ndarray, np.ndarray, list[slice]]:
        """Residuals, derivatives by `columns`, and each equation's rows."""
        place = {c: n for n, c in enumerate(columns)}
        residuals: list[float] = []
        rows_, columns_, values, slices = [], [], [], []
        for e in eqs:
            begin = len(residuals)
            for residual, grad in e.rows(at):
                for point_id, g in grad.items():
                    for k, c in enumerate(self.columns_of[point_id]):
                        if g[k] and c in place:
                            rows_.append(len(residuals))
                            columns_.append(place[c])
                            values.append(g[k])
                residuals.append(residual)
            slices.append(slice(begin, len(residuals)))
        matrix = np.zeros((len(residuals), len(columns)))
        np.add.at(matrix, (rows_, columns_), values)
        return np.array(residuals), matrix, slices

    # Solving.

    def solve(self) -> list[Equation] | None:
        """Moves `x` to the solution. None when solved; otherwise the equations of the groups that could not be (all, on a clash)."""
        if self.shared.clash:
            return self.equations
        try:
            at = self.at(self.places(self.x))
            failed = [e for e in self.equations if not e.columns and np.abs(self.residuals([e], at)).max() > HOLDS]
        except Collapsed:
            return self.equations
        for group in self.groups():
            if not self._solve_group(group):
                failed.extend(group.equations)
        return failed or None

    def _solve_group(self, group: Group) -> bool:
        found, came = self._go(group, self.x)
        if found is None and (stuck := self._stuck(group, self.places(came))):
            found = self._from_aside(group, stuck)
        if found is None:
            return False
        self.x = found
        return True

    def _stuck(self, group: Group, came: np.ndarray) -> list[Equation]:
        """What is at a dead point: it does not hold and no small movement changes that, or on the way to `came`, where the group got to
        and no further, one of its lines was turning round through nothing."""
        start = self.places(self.x)
        one, other = (np.linalg.norm(at[self.line_ends[:, 0]] - at[self.line_ends[:, 1]], axis=1) for at in (start, came))
        shrunk = {line.id for line, gone in zip(self.sketch.lines, other < 0.1 * one) if gone}
        at, stuck = self.at(start), []
        for equation in group.equations:
            try:
                off = [grad for residual, grad in equation.rows(at) if abs(residual) > HOLDS]
            except Collapsed:
                stuck.append(equation)
                continue
            if any(max(map(norm, grad.values()), default=0.0) < 1e-6 for grad in off) or (off and shrunk & set(equation.item.lines)):
                stuck.append(equation)
        return [e for e in stuck if all(norm(sub(at[self.lines[i].b], at[self.lines[i].a])) > 0 for i in e.item.lines)]

    def _from_aside(self, group: Group, stuck: list[Equation]) -> np.ndarray | None:
        """The solution of a group at a dead point: two lines in one direction do not say which way an angle opens. With the points of
        what is `stuck` a little to one side they do: up if that helps, else along X, along Z, or all three, always across the
        line. Always the same, so the same steps give the same sketch."""
        at, places, room = self.at(self.places(self.x)), self.places(self.x), self._shortest_at(self.places(self.x))
        for towards in ((0.0, 1.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, 1.0), (1.0, 1.0, 1.0)):
            x = self.x.copy()
            for equation in stuck:
                across = np.array(towards)
                if equation.item.lines:
                    line = self.lines[equation.item.lines[0]]
                    along = np.array(sub(at[line.b], at[line.a])) / norm(sub(at[line.b], at[line.a]))
                    across -= (across @ along) * along
                if (size := np.linalg.norm(across)) < 1e-3:
                    continue
                for point_id, way in self._bent(equation.item).items():
                    n = self.ids.index(point_id)
                    aside = places[n] + across / size * 0.07 * room[n] * way
                    for column, value in zip(self.index[n], aside):
                        if column < self.free:
                            x[column] = value
            if np.array_equal(x, self.x):
                continue
            found, _ = self._go(group, x)
            if found is not None and not self._turned_over(self.places(self.x, 0.0), self.places(found)):
                return found
        return None

    def _bent(self, item: Item) -> dict[str, int]:
        """The way (1 or -1) to take an item's points, so that they are no longer in a row: a point one way and its lines the other,
        the corner of two lines one way and their far ends the other, or else the two ends of a line."""
        ends = [(self.lines[i].a, self.lines[i].b) for i in item.lines]
        one_way = set(item.points) or set.intersection(set(ends[0]), *map(set, ends[1:])) or {ends[0][0]}
        return {p: 1 if p in one_way else -1 for p in (*item.points, *(p for pair in ends for p in pair))}

    def _go(self, group: Group, x: np.ndarray) -> tuple[np.ndarray | None, np.ndarray]:
        """`x` with the group solved, reached from `x` in as many stages as it takes, or None; and how far it came."""
        try:
            before = self.residuals(group.equations, self.at(self.places(x, 0.0)))
            now = self.residuals(group.equations, self.at(self.places(x)))
        except Collapsed:
            return None, x
        if np.abs(now).max() <= HOLDS:
            return x, x  # a sketch that is solved does not move, not even by rounding
        done, stage = 0.0, 1.0
        while done < 1.0:
            t = min(1.0, done + stage)
            found = self._advance(group, x, done, t, before)
            if found is None:
                stage /= 2
                if stage < _SMALLEST_STAGE:
                    return None, x
                continue
            x, done, stage = found, t, stage * 2
        return x, x

    def _advance(self, group: Group, x: np.ndarray, done: float, t: float, before: np.ndarray) -> np.ndarray | None:
        """The solution of the stage `t` that is reached from `x` (the solution of the stage `done`), or None."""
        goal = (1.0 - t) * before
        pointed = self._newton(group, x, t, goal, steps=1)
        if pointed is None:
            return None
        here = self.places(x, done)
        begins = [x]
        if done == 0.0 and t == 1.0 and len(goal) <= _PY_SLVS_UP_TO:
            begins.insert(0, self._py_slvs(group, x))
        for begin in begins:
            found = self._newton(group, begin, t, goal, steps=30 if t == 1.0 else 12) if begin is not None else None
            if found is not None and self._same_way_up(here, self.places(pointed, t), self.places(found, t)):
                return found
        return None

    def _py_slvs(self, group: Group, x: np.ndarray) -> np.ndarray | None:
        system = self.slvs_system(group, x)
        if system is None:
            return None
        system.solve()
        values = system.values()
        found = x.copy()
        for c in group.columns:
            found[c] = values.get(self.roots[c], x[c])
        return found if np.isfinite(found).all() else None

    def slvs_system(self, group: Group, x: np.ndarray) -> SlvsSystem | None:
        """The group for py-slvs, without what the shared coordinates say in full: an equation with nothing in it is "over-defined"."""
        at = self.at(self.places(x))
        try:
            _, matrix, slices = self._assemble(group.equations, group.columns, at)
        except Collapsed:
            return None
        system = SlvsSystem(self.shared, at)
        for e, rows in zip(group.equations, slices):
            if np.abs(matrix[rows]).max() > 1e-9:
                system.add_item(e.item, self.lines, e.where, e.side, self.scale)
        return system

    def _newton(self, group: Group, x: np.ndarray, t: float, goal: np.ndarray, steps: int) -> np.ndarray | None:
        """Newton steps from `x` towards residuals of `goal`; None unless it gets there. With `steps` 1, just that step."""
        x = x.copy()
        try:
            residual, matrix, _ = self._assemble(group.equations, group.columns, self.at(self.places(x, t)))
            off = residual - goal
            for _ in range(steps):
                worst = np.abs(off).max()
                if worst <= _NEWTON_STOP:
                    break
                change = least_change(matrix, off)
                if steps == 1:
                    x[group.columns] -= change
                    return x if np.isfinite(x).all() else None
                if np.linalg.norm(matrix @ change - off) > 0.5 * np.linalg.norm(off):
                    return None  # the equations contradict each other here: no change comes near
                part = 1.0
                while True:
                    tried = x.copy()
                    tried[group.columns] -= part * change
                    try:
                        residual, matrix, _ = self._assemble(group.equations, group.columns, self.at(self.places(tried, t)))
                        better = np.linalg.norm(residual - goal) < np.linalg.norm(off)
                    except Collapsed:
                        better = False
                    if better:
                        break
                    part /= 2
                    if part < 0.1:
                        return x if worst <= HOLDS / 10 else None
                x, off = tried, residual - goal
        except (Collapsed, np.linalg.LinAlgError):
            return None
        return x if np.abs(off).max() <= HOLDS / 10 else None

    def _same_way_up(self, here: np.ndarray, pointed: np.ndarray, found: np.ndarray) -> bool:
        """Whether `found` is the answer the sketch moves to from `here`, and not a mirror image of it.

        `pointed` is where the first Newton step went. A corner that folds over lands on the far side of the flat position, while that
        step never crosses it; a corner that really does pass through flat (one end moves past the others) is taken across by the step
        as well. So corners are compared with `pointed`, and every point must land near it: within half of the way it moved, and a
        tenth of its shortest line."""
        lengths = np.linalg.norm(found[self.line_ends[:, 0]] - found[self.line_ends[:, 1]], axis=1)
        if len(lengths) and lengths.min() < SAME_PLACE / self.scale:
            return False
        shortest = np.minimum(self._shortest_at(here), self._shortest_at(found))
        missed = np.linalg.norm(found - pointed, axis=1)
        if (missed > 0.5 * np.linalg.norm(pointed - here, axis=1) + 0.1 * shortest).any():
            return False
        return not self._turned_over(pointed, found)

    def _shortest_at(self, places: np.ndarray) -> np.ndarray:
        """The length of the shortest line at each point, 1 where there is none."""
        shortest = np.ones(len(places))
        size = np.linalg.norm(places[self.line_ends[:, 0]] - places[self.line_ends[:, 1]], axis=1)
        for end in (0, 1):
            np.minimum.at(shortest, self.line_ends[:, end], size)
        return shortest

    def _turned_over(self, one: np.ndarray, other: np.ndarray) -> bool:
        """Whether two lines or three at some corner are the other way round. A corner that is flat in either is not."""

        def arms(places: np.ndarray, corners: np.ndarray) -> list[np.ndarray]:
            vectors = [places[corners[:, n]] - places[corners[:, 0]] for n in range(1, corners.shape[1])]
            return [v / np.maximum(np.linalg.norm(v, axis=1), 1e-300)[:, None] for v in vectors]

        turned = [np.cross(*arms(places, self._pairs)) for places in (one, other)]
        if (np.einsum("ij,ij->i", *turned) < -1e-12).any():
            return True
        volumes = []
        for places in (one, other):
            u, v, w = arms(places, self._triples)
            volumes.append(np.einsum("ij,ij->i", np.cross(u, v), w))
        return bool((volumes[0] * volumes[1] < -1e-14).any())

    def drag(self, targets: dict[str, Vec]) -> None:
        """From a solved sketch, brings these points as near to `targets` (mm) as what holds them allows. Always leaves it solved."""
        wanted = self.x.copy()
        moved = np.zeros(self.free, dtype=bool)
        for point_id, target in targets.items():
            for k, c in enumerate(self.columns_of[point_id]):
                if c < self.free:
                    wanted[c], moved[c] = target[k] / self.scale, True
        for group in self.groups():
            self._drag_group(group, wanted, moved)
        touched = {c for e in self.equations for c in e.columns}
        before = self.x.copy()
        loose = {c for c in range(self.free) if moved[c] and c not in touched}
        for c in loose:
            self.x[c] = wanted[c]
        while (short := self.shortest_line())[1] < SAME_PLACE:  # a point taken onto the other end of its own line stays where it was
            line = self.lines[short[0]]
            back = loose & {*self.columns_of[line.a], *self.columns_of[line.b]}
            if not back:
                self.x = before
                break
            for c in back:
                self.x[c] = before[c]
            loose -= back

    def _drag_group(self, group: Group, wanted: np.ndarray, moved: np.ndarray) -> None:
        columns = np.array(group.columns)
        chosen = np.flatnonzero(moved[columns])
        if not len(chosen):
            return
        part, x = 1.0, self.x
        zero = np.zeros(len(self.residuals(group.equations, self.at(self.places(x)))))
        for _ in range(60):
            _, matrix, _ = self._assemble(group.equations, group.columns, self.at(self.places(x)))
            # The least movement that keeps the equations and takes the dragged coordinates nearest to where they are wanted.
            allowed = np.eye(len(columns))[:, chosen] - least_change(matrix, matrix[:, chosen])
            # `u`, `share`: the ways the dragged coordinates can go, and how freely (0 to 1; what cannot move at all is rounding noise).
            u, share, v = np.linalg.svd(allowed[chosen])
            free = share > 1e-6
            change = allowed @ (v[free].T / share[free]) @ (u[:, free].T @ (wanted - x)[columns[chosen]])
            if np.abs(change).max() < 1e-13:
                break
            pointed = x.copy()
            pointed[columns] += part * change
            found = self._newton(group, pointed, 1.0, zero, steps=12)
            nearer = found is not None and np.linalg.norm((wanted - found)[moved]) < np.linalg.norm((wanted - x)[moved])
            if nearer and self._same_way_up(self.places(x), self.places(pointed), self.places(found)):
                x, part = found, min(1.0, part * 2)
            else:
                part /= 2
                if part < 1 / 64:
                    break
        self.x = x

    # Reading the answer.

    def solved_places(self) -> dict[str, Vec]:
        """Every point in mm, to 14 figures (900, not 900.0000000000001). A coordinate that did not move keeps its number exactly."""
        moved = self.x != self.start[: self.free]
        free = [float(f"{x * self.scale:.14g}") if new else old for new, x, old in zip(moved, self.x, self._stored)]
        places = np.concatenate((free, self._fixed_mm))[self.index]
        return {point_id: tuple(row) for point_id, row in zip(self.ids, places.tolist())}

    def shortest_line(self) -> tuple[str, float]:
        """Its id and length, mm."""
        at = self.solved_places()
        lengths = [(norm(sub(at[line.b], at[line.a])), line.id) for line in self.sketch.lines]
        length, line_id = min(lengths, default=(np.inf, ""))
        return line_id, length

    def holds(self) -> bool:
        """The last word: every relation and size, shared coordinates included, at the positions the sketch is given, and no line
        without a length."""
        if self.shortest_line()[1] < SAME_PLACE:
            return False
        at = {point_id: times(p, 1 / self.scale) for point_id, p in self.solved_places().items()}
        try:
            residuals = self.residuals([self.equation(item) for item in self.items], at)
        except Collapsed:
            return False
        return bool(np.isfinite(residuals).all()) and not (np.abs(residuals) > HOLDS).any()

    def freedom(self) -> tuple[int, set[int], bool]:
        """(freedoms left, the free columns that can move, whether every equation adds something), counted from the equations: the
        rank of their derivatives where the sketch is now. Exact but for a sketch caught at a dead point, as in 2D."""
        at = self.at(self.places(self.x))
        count, can_move, all_add = self.free, set(range(self.free)), True
        for group in self.groups():
            _, matrix, slices = self._assemble(group.equations, group.columns, at)
            blocks = []
            for e, rows in zip(group.equations, slices):
                block = e.independent_rows(matrix[rows], at)
                size = np.linalg.norm(block, axis=1)
                all_add &= bool((size > 1e-9).any()) or e.item.id in self.shared.did_something
                blocks.append(block[size > 1e-9] / size[size > 1e-9][:, None])
            rows = np.vstack(blocks)
            basis = None
            if len(rows) <= len(group.columns):
                q, r = np.linalg.qr(rows.T)
                if not len(rows) or np.abs(np.diag(r)).min() > INDEPENDENT:
                    basis = q.T
            if basis is None:
                all_add = False
                span = Span(len(group.columns))
                for row in rows:
                    span.add(row)
                basis = span.basis
            count -= len(basis)
            held = 1.0 - (basis**2).sum(axis=0) < 1e-10
            can_move -= {c for c, still in zip(group.columns, held) if still}
        relations = [i for i in self.items if isinstance(i, Relation3D)]
        with_rows = {e.item.id for e in self.equations if e.columns}
        all_add &= all(i.id in self.shared.did_something or i.id in with_rows for i in relations)
        all_add &= all(i.id in with_rows for i in self.items if isinstance(i, Size3D))
        return count, can_move, all_add


def _scale(stored: np.ndarray, sketch: Sketch3D) -> float:
    """The sketch's own size, in mm: what its points span, or the largest length asked for."""
    places = stored[1:] if len(stored) > 1 else stored  # the origin counts only through the points it holds
    spans = float(np.linalg.norm(places.max(axis=0) - places.min(axis=0)))
    longest = max((size.value for size in sketch.sizes if size.kind not in ("slope", "angle")), default=0.0)
    size = max(spans, longest)
    return size if size > 1e-3 else max(float(np.abs(stored).max()), 1.0)
