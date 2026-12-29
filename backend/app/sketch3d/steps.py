"""Changing a 3D sketch: a list of steps, done in order on a copy, then one solve. All of it or nothing.

The steps and the refusals are the ones in docs/3d-sketch-worker-briefs.md, "Agreed between sessions"; `shapes` has the four that make
frames. Entry points: `edit` (the steps), `solve` (the part changed under the sketch) and `read` (nothing changed)."""

from __future__ import annotations

import dataclasses
import uuid
from collections.abc import Iterable
from dataclasses import dataclass, field
from functools import cached_property

import numpy as np

from app.sketch3d import equations, passed_on
from app.sketch3d.equations import Side
from app.sketch3d.implied import blamed, find_implied
from app.sketch3d.models import (
    MAX_LINES,
    ORIGIN,
    SAME_PLACE,
    Bend3D,
    Item,
    Line3D,
    Point3D,
    Relation3D,
    Resolved,
    Size3D,
    Sketch3D,
    Sketch3DError,
    Vec,
    norm,
    sub,
)
from app.sketch3d.shared import Shared
from app.sketch3d.solver import HOLDS, Equation, Problem, is_lost
from app.sketch3d.validate import (
    bends_left_out,
    check_id,
    check_item,
    check_line,
    check_number,
    check_point,
    check_radius,
    check_size_value,
    lines_at,
    refuse,
)


@dataclass
class Answer:
    """What every call answers with (`id` and `type` are the feature's)."""

    state: Sketch3D
    solved: bool
    freedoms: int
    free_point_ids: list[str]
    shared: dict[str, list[int]]
    dropped: list[str] = field(default_factory=list)
    made: dict[int, list[str]] = field(default_factory=dict)
    warnings: list[dict] = field(default_factory=list)


class _Step(dict):
    """A step's fields; one that is needed and not there refuses the step."""

    def __missing__(self, name: str):
        raise refuse("missing_field", field=name)


def edit(sketch: Sketch3D, steps: list[dict], resolved: Resolved | None = None, before: Resolved | None = None) -> Answer:
    """The sketch after `steps`; `sketch` itself is not changed. Raises `Sketch3DError`, and then nothing is.

    A step is its JSON, but that `part` is a `Sketch3DPartRef`. `resolved` has what every `part` in the sketch and in the steps is now,
    by relation or size id, and `sketch` is solved against it (after a change of the part, `solve` comes first). `before`, as in `solve`,
    is only for a sketch that `solve` could not solve."""
    work = Work(sketch, resolved or {}, before)
    for index, step in enumerate(steps):
        work.do(index, step)
    return work.finish()


def solve(sketch: Sketch3D, resolved: Resolved | None = None, before: Resolved | None = None) -> Answer:
    """The sketch solved again after something it follows has moved, from where it was. Never raises for that: a sketch that cannot be
    solved keeps its positions, with `solved` False and a `cannot_solve` warning.

    `before`: what the parts were when the sketch was last solved. Only a `to_plane` size needs it: a face that has moved past the
    point would else look like one the point was always on the other side of."""
    resolved = resolved or {}
    copy = _copy(sketch)
    problem = Problem(copy, resolved, _sides(copy, {**resolved, **(before or {})}))
    collapsed = problem.shared.collapsed_line()
    failed = problem.solve() if collapsed is None else problem.equations
    if failed is not None or not problem.holds():
        answer = read(sketch, resolved)
        answer.solved = False
        if collapsed is None and failed is None and problem.shortest_line()[1] < SAME_PLACE:
            collapsed = problem.shortest_line()[0]
        if collapsed is None:
            warning = {"type": "cannot_solve", "blamed": blamed(problem, failed or problem.equations)}
        else:
            warning = {"type": "cannot_solve", "blamed": _collapsing(problem, collapsed), "line_id": collapsed}
        answer.warnings.append(warning)
        return answer
    _put(copy, problem.solved_places())
    return _answer(copy, problem)


def _collapsing(problem: Problem, line_id: str) -> list[str]:
    """The relations that bring a line's ends together: those without any one of which they would not be; else all that hold them."""
    relations = [i for i in problem.items if isinstance(i, Relation3D)]
    points = problem.sketch.points
    needed = []
    for one in relations:
        without = Shared(points, problem.lines, [r for r in relations if r is not one], problem.resolved)
        line = problem.lines[line_id]
        if len(problem.shared.level_axes(line.a, line.b)) == 3 and len(without.level_axes(line.a, line.b)) < 3:
            needed.append(one.id)
    ends = {problem.lines[line_id].a, problem.lines[line_id].b}
    return needed or [r.id for r in relations if ends & set(problem.points_of(r))]


def read(sketch: Sketch3D, resolved: Resolved | None = None) -> Answer:
    """The answer for a sketch as it is, not solved again."""
    copy = _copy(sketch)
    problem = Problem(copy, resolved or {}, _sides(copy, resolved or {}))
    # `holds` is of the places the solver would start from, where what follows the part has moved with it already.
    there = problem.solved_places()
    moved = max((norm(sub(there[point.id], point.at)) for point in copy.points), default=0.0) > HOLDS * problem.scale
    return _answer(copy, problem, solved=not problem.shared.clash and not moved and problem.holds())


def _copy(sketch: Sketch3D) -> Sketch3D:
    def items(things):
        return [dataclasses.replace(i, points=list(i.points), lines=list(i.lines)) for i in things]

    return Sketch3D(
        points=[dataclasses.replace(p) for p in sketch.points],
        lines=[dataclasses.replace(line) for line in sketch.lines],
        bends=[dataclasses.replace(b) for b in sketch.bends],
        relations=items(sketch.relations),
        sizes=items(sketch.sizes),
    )


def _put(sketch: Sketch3D, places: dict[str, Vec]) -> None:
    for point in sketch.points:
        point.x, point.y, point.z = places[point.id]


def _sides(sketch: Sketch3D, resolved: Resolved) -> dict[str, Side]:
    at, lines = equations.positions(sketch), {line.id: line for line in sketch.lines}
    return {size.id: equations.side_of(size, at, lines, resolved) for size in sketch.sizes}


def _answer(sketch: Sketch3D, problem: Problem, solved: bool = True) -> Answer:
    """`problem` at the positions of `sketch`."""
    try:
        freedoms, can_move, _ = problem.freedom()
    except equations.Collapsed:  # only for a state that was put here unsolved
        freedoms, can_move, solved = problem.free, set(range(problem.free)), False
    shared, numbers = {}, {}
    for point in sketch.points:
        columns = problem.columns_of[point.id]
        shared[point.id] = [numbers.setdefault(c, len(numbers) + 1) if c in can_move else 0 for c in columns]
    warnings: list[dict] = [{"type": "lost_reference", "id": item_id} for item_id in problem.lost]
    warnings += [{"type": why, "point_id": point_id} for point_id, why in bends_left_out(sketch).items()]
    return Answer(sketch, solved, freedoms, [p for p, groups in shared.items() if any(groups)], shared, warnings=warnings)


class Work:
    """A sketch while its steps are done."""

    def __init__(self, sketch: Sketch3D, resolved: Resolved, before: Resolved | None = None):
        copy = _copy(sketch)
        self.resolved = resolved
        self._hold(copy)
        self.sides = _sides(copy, {**resolved, **(before or {})})
        self.index = 0
        # The step that added a line, relation or size, or changed a size's value; and what a step made by itself.
        self.step_of: dict[str, int] = {}
        self.added: set[str] = set()
        self.made: dict[int, list[str]] = {}
        self.instead: dict[str, str] = {}  # a line asked for where there is one: its id, and the id of the one there is
        self.warnings: list[dict] = []
        self.moves: list[dict[str, Vec]] = []  # where points were dragged to, by step
        # What a step added that goes if it cannot hold: ties of a point that was there already, and what a deleted one passed on.
        self.ties: set[str] = set()
        self.measured: set[str] = set()  # points without a line that only a size keeps, for `delete`
        self._first = _copy(sketch)

    def _hold(self, sketch: Sketch3D) -> None:
        self.points = {p.id: p for p in sketch.points}
        self.lines = {line.id: line for line in sketch.lines}
        self.bends = {b.point_id: b for b in sketch.bends}
        self.relations = {r.id: r for r in sketch.relations}
        self.sizes = {s.id: s for s in sketch.sizes}

    # The steps.

    def do(self, index: int, step: dict) -> None:
        from app.sketch3d import shapes

        self.index = index
        steps = {
            "add_point": self._add_point,
            "add_line": self._add_line,
            "add_relation": self._add_relation,
            "add_size": self._add_size,
            "set_size": self._set_size,
            "set_line": self._set_line,
            "set_bend": self._set_bend,
            "move": self._move,
            "delete": self._delete,
            "split": lambda s: shapes.split(self, s),
            "pull": lambda s: shapes.pull(self, s),
            "mirror": lambda s: shapes.mirror(self, s),
            "box": lambda s: shapes.box(self, s),
        }
        try:
            action = steps.get(step.get("op"))
            if action is None:
                raise refuse("unknown_op")
            action(_Step(step))
        except Sketch3DError as error:
            if error.type == "invalid_step":
                error.detail["index"] = index
            raise
        if len(self.lines) > MAX_LINES:
            raise Sketch3DError("sketch_too_large")

    def _new_id(self, new_id: object) -> str:
        check_id(new_id)
        if any(new_id in things for things in (self.points, self.lines, self.relations, self.sizes, self.instead)):
            raise refuse("id_in_use")
        return new_id

    def _line_ids(self, ids: list[str]) -> list[str]:
        return [self.instead.get(line_id, line_id) for line_id in ids]

    def _add_point(self, step: dict) -> None:
        point = Point3D(self._new_id(step["id"]), step["x"], step["y"], step["z"])
        check_point(point)
        self.points[point.id] = point

    def _add_line(self, step: dict) -> None:
        line = Line3D(self._new_id(step["id"]), step["a"], step["b"], bool(step.get("construction", False)))
        check_line(line, self.points)
        there = self.line_between(line.a, line.b)
        if there is not None:
            self.instead[line.id] = there.id
            return
        if self.lies_over(line.a, line.b):
            raise refuse("line_over_line")
        self.put_line(line)

    def _add_relation(self, step: dict) -> None:
        relation = Relation3D(
            id=self._new_id(step["id"]),
            kind=step["kind"],
            points=list(step.get("points") or []),
            lines=self._line_ids(step.get("lines") or []),
            axes=step.get("axes") or "",
            part=step.get("part"),
            inferred=bool(step.get("inferred", False)),
        )
        self._check_new(relation)
        self.relations[relation.id] = relation

    def _add_size(self, step: dict) -> None:
        size = Size3D(
            id=self._new_id(step["id"]),
            kind=step["kind"],
            points=list(step.get("points") or []),
            lines=self._line_ids(step.get("lines") or []),
            axis=step.get("axis") or "",
            plane=step.get("plane") or "",
            part=step.get("part"),
            value=step["value"],
            label=step.get("label"),
        )
        self._check_new(size)
        self.put_size(size)

    def _check_new(self, item: Item) -> None:
        check_item(item, self.points, self.lines)
        if is_lost(item, self.resolved):
            raise refuse("lost_reference")
        self.step_of[item.id] = self.index
        self.added.add(item.id)

    def _set_size(self, step: dict) -> None:
        size = self.sizes.get(step["id"])
        if size is None:
            raise refuse("unknown_id", id=step["id"])
        if "value" not in step and "label" not in step:
            raise refuse("missing_field", field="value")
        if step.get("value") is not None:
            size.value = step["value"]
            check_size_value(size)
            self.step_of[size.id] = self.index
        if "label" in step:
            size.label = step["label"]

    def _set_line(self, step: dict) -> None:
        self.line(step["id"]).construction = bool(step["construction"])

    def _set_bend(self, step: dict) -> None:
        point_id = self.known_point(step["point_id"])
        if step["radius"] is None:
            self.bends.pop(point_id, None)
            return
        bend = Bend3D(point_id, step["radius"])
        check_radius(bend)
        if len(lines_at(point_id, list(self.lines.values()))) != 2:
            raise refuse("bend_corner", point_id=point_id)
        self.bends[point_id] = bend
        self.step_of["bend " + point_id] = self.index

    def _move(self, step: dict) -> None:
        targets = {}
        for point_id, place in step["points"].items():
            if point_id == ORIGIN:
                raise refuse("origin")
            self.known_point(point_id)
            if len(place) != 3:
                raise refuse("wrong_shape")
            targets[point_id] = tuple(check_number(v) for v in place)
        # What was there before this edit goes on holding while the points move; what this edit added or changed is solved at the end.
        sketch = self.state()
        at, lines = equations.positions(sketch), self.lines
        sketch.relations = [r for r in sketch.relations if r.id not in self.step_of]
        sketch.sizes = [
            dataclasses.replace(s, value=equations.measure(s, at, lines, self.resolved)) if s.id in self.step_of else s
            for s in sketch.sizes
            if s.id not in self.added and not is_lost(s, self.resolved)
        ]
        problem = Problem(sketch, self.resolved, self.sides)
        if problem.solve() is None:
            problem.drag(targets)
            if problem.holds():
                _put(sketch, problem.solved_places())
        self.moves.append(targets)

    def _delete(self, step: dict) -> None:
        ids = [self.instead.get(i, i) for i in step["ids"]]
        for thing in ids:
            if thing == ORIGIN:
                raise refuse("origin")
            if not any(thing in things for things in (self.points, self.lines, self.relations, self.sizes)):
                raise refuse("unknown_id", id=thing)
        self.delete(ids)

    def delete(self, ids: list[str]) -> None:
        """Deletes things, what is on them, and the points that were only there for them. A relation between many (`equal`, `in_plane`)
        only loses the one that goes, while enough are left.

        An end of a deleted line that no other line uses goes, with every relation and size on it; so does a point without a line that
        loses a relation or a size with what is deleted (those `split` put on the line). Those that are pinned, follow the part, or were
        put on a line (`_put_on_lines`) stay, and so do those whose sizes hold something else (`_take_away_unless_it_frees`). What the
        ones that go passed on between those that stay is kept (`passed_on`). A point that only loses a relation or size that was itself
        deleted goes when nothing at all is left on it."""
        self.measured = set()
        self._take_away(ids)
        tried: set[str] = set()
        while left := [p for p in self.points if p in self.measured - tried]:
            ways = self._ways()
            # All at once if that can be: a frame of which one end is deleted leaves many.
            if ways is None or len(left) == 1 or not self._take_away_unless_it_frees(left, ways):
                for point_id in left:
                    if point_id in self.points and self._take_away_unless_it_frees([point_id], ways) and ways is None:
                        ways = self._ways()
            tried |= set(left)

    def _take_away_unless_it_frees(self, point_ids: list[str], ways: int | None) -> bool:
        """Deletes points that only a size keeps, and says so; unless something that stays could then move more than it could (`ways`): a
        size that only says where such a point is, is not worth a loose point, but the width of a box is. In a sketch that cannot be
        solved (`ways` is None), they go if that is what it takes."""
        now, made, ties = _copy(self.state()), {i: list(ids) for i, ids in self.made.items()}, set(self.ties)
        self._take_away(point_ids)
        then = self._ways()
        if then is not None and (ways is None or then <= ways):
            return True
        self._hold(now)
        self.made, self.ties = made, ties
        return False

    def _ways(self) -> int | None:
        """In how many ways the points can move that stay whatever the sizes say (`_firm`); None when the sketch cannot be solved.
        Leaves it solved: what an earlier step of the edit asked for is done before anything that says it goes."""
        sketch = self.state()
        problem = Problem(sketch, self.resolved, self.sides)
        if problem.shared.collapsed_line() is not None or problem.solve() is not None or not problem.holds():
            return None
        _put(sketch, problem.solved_places())
        held, firm = self.state(), self._firm()
        held.relations += [Relation3D(f" {p}", "pinned", [p]) for p in self.points if p in firm]  # no id has a space
        try:
            free, alone = (Problem(s, self.resolved, self.sides).freedom()[0] for s in (sketch, held))
        except equations.Collapsed:
            return None
        return free - alone

    def _take_away(self, ids: list[str]) -> None:
        """`delete`, but that every size from a point to a line, or to a point that a line uses, keeps it. The points without a line that
        only a size kept are added to `measured`."""
        before = _copy(self.state())
        gone, may_go, ends, measured = set(ids), set(), set(), set()
        own_ends: set[str] = set()  # of the deleted lines
        while gone:
            for line in [line for line in self.lines.values() if line.id in gone or line.a in gone or line.b in gone]:
                del self.lines[line.id]
                gone.add(line.id)
                own_ends |= {line.a, line.b}
                for end in (line.a, line.b):
                    self.bends.pop(end, None)
            for things in (self.relations, self.sizes):
                for item in list(things.values()):
                    left_points = [p for p in item.points if p not in gone]
                    left_lines = [line_id for line_id in item.lines if line_id not in gone]
                    if item.id not in gone and len(left_points) == len(item.points) and len(left_lines) == len(item.lines):
                        continue
                    its_points = {*item.points, *(end for i in left_lines for end in (self.lines[i].a, self.lines[i].b))}
                    may_go |= its_points
                    if item.id not in ids:
                        ends |= its_points
                    enough = (item.kind == "equal" and len(left_lines) > 1) or (item.kind == "in_plane" and left_points)
                    if enough and item.id not in gone:
                        item.points, item.lines = left_points, left_lines
                    else:
                        del things[item.id]
            for point_id in gone & set(self.points):
                del self.points[point_id]
            used = {end for line in self.lines.values() for end in (line.a, line.b)}
            # A size that kept a point there may now lead to one that no line uses any more.
            unused = own_ends - used
            ends |= own_ends | {p for size in self.sizes.values() if unused & set(size.points) for p in size.points}
            loose = (ends & set(self.points)) - self._firm()
            measured = {p for p in loose if self._is_measured(p, used)}
            gone = loose - measured
            gone |= {p for p in (may_go - ends) & set(self.points) if p not in used and not self._is_held(p)}
        self.measured |= measured
        passed_on.keep(self, before, set(ids))

    def _firm(self) -> set[str]:
        """The points that stay when a line at them goes: another line uses them, they are pinned or follow the part, or were put on a
        line."""
        fixed = {p for r in self.relations.values() if r.kind in ("pinned", "follow") for p in r.points}
        return fixed | {end for line in self.lines.values() for end in (line.a, line.b)} | self._put_on_lines()

    def _put_on_lines(self) -> set[str]:
        """The points that the user put on a line that is there: by `split`, or by a relation that is not `inferred`. Of the points of a
        `split` in three or more only the first may be `on_line`: the others are on it because each is in the middle of its neighbours."""
        on: dict[str, set[str]] = {}  # the lines that a point is on
        relations = [r for r in self.relations.values() if not r.inferred]
        for relation in relations:
            for line_id in relation.lines if relation.points else ():
                for p in (*relation.points, self.lines[line_id].a, self.lines[line_id].b):
                    on.setdefault(p, set()).add(line_id)
        middles = [r.points for r in relations if r.kind == "middle" and not r.lines]
        more = True
        while more:
            more = False
            for trio in middles:
                p, q, r = (on.get(i, set()) for i in trio)
                for i in trio:
                    if new := (p & q | p & r | q & r) - on.get(i, set()):
                        on.setdefault(i, set()).update(new)
                        more = True
        return set(on)

    def _is_measured(self, point_id: str, used: set[str]) -> bool:
        """Whether a size measures from a point to a line, or to a point that a line uses (`used`)."""
        return any(point_id in s.points and (s.lines or used & set(s.points)) for s in self.sizes.values())

    def _is_held(self, point_id: str) -> bool:
        return any(point_id in item.points for item in (*self.relations.values(), *self.sizes.values()))

    # What the steps are made of; `shapes` uses these too.

    def place(self, point_id: str) -> Vec:
        return (0.0, 0.0, 0.0) if point_id == ORIGIN else self.points[point_id].at

    def known_point(self, point_id: str) -> str:
        if point_id != ORIGIN and point_id not in self.points:
            raise refuse("unknown_id", id=point_id)
        return point_id

    def line(self, line_id: str) -> Line3D:
        line = self.lines.get(self.instead.get(line_id, line_id))
        if line is None:
            raise refuse("unknown_id", id=line_id)
        return line

    def line_between(self, a: str, b: str) -> Line3D | None:
        return next((line for line in self.lines.values() if {line.a, line.b} == {a, b}), None)

    def lies_over(self, a: str, b: str) -> bool:
        """Whether a line from a to b would run along part of one there is."""
        if not self.lines:
            return False
        begin, end = np.array(self.place(a)), np.array(self.place(b))
        length = float(np.linalg.norm(end - begin))
        if length < SAME_PLACE:
            return False
        u = (end - begin) / length
        lines = list(self.lines.values())
        starts = np.array([self.place(line.a) for line in lines]) - begin
        ends = np.array([self.place(line.b) for line in lines]) - begin
        off = [np.linalg.norm(v - np.outer(v @ u, u), axis=1) for v in (starts, ends)]
        low, high = np.minimum(starts @ u, ends @ u), np.maximum(starts @ u, ends @ u)
        overlap = np.minimum(high, length) - np.maximum(low, 0.0)
        return bool(((off[0] < SAME_PLACE) & (off[1] < SAME_PLACE) & (overlap > SAME_PLACE)).any())

    def put_line(self, line: Line3D) -> None:
        for end in (line.a, line.b):
            if self.bends.pop(end, None):
                self.warnings.append({"type": "bend_removed", "point_id": end})
        self.lines[line.id] = line
        self.step_of[line.id] = self.index

    def put_size(self, size: Size3D) -> None:
        self.sizes[size.id] = size
        at = {p: self.place(p) for p in (ORIGIN, *self.points)}
        self.sides[size.id] = equations.side_of(size, at, self.lines, self.resolved)

    def put_inferred(self, kind: str, points: Iterable[str] = (), lines: Iterable[str] = (), axes: str = "") -> None:
        """Adds a relation as a cursor does. Like what `shapes` adds, it goes again if the sketch says it already. In a
        sketch that could not be solved before this edit it also goes if it cannot hold: lines must be there to delete."""
        relation = Relation3D("r" + uuid.uuid4().hex[:12], kind, list(points), list(lines), axes, inferred=True)
        self.relations[relation.id] = relation
        if self._came_unsolved:
            self.ties.add(relation.id)
        self.step_of[relation.id] = self.index
        self.made.setdefault(self.index, []).append(relation.id)

    @cached_property
    def _came_unsolved(self) -> bool:
        return Problem(self._first, self.resolved, self.sides).solve() is not None

    def state(self) -> Sketch3D:
        """The sketch now; it shares its parts with this one."""
        return Sketch3D(*(list(things.values()) for things in (self.points, self.lines, self.bends, self.relations, self.sizes)))

    def shared(self) -> Shared:
        relations = [r for r in self.relations.values() if r.kind == "follow" or not is_lost(r, self.resolved)]
        return Shared(self.points.values(), self.lines, relations, self.resolved)

    # The end.

    def finish(self) -> Answer:
        dropped: list[str] = []
        problem = self._solve_with_ties()
        if self.added or any(self.made.values()):
            dropped = self._leave_out_implied(problem)
        # A bend that was left out before this edit (the part has changed since it was made) stands in the way of nothing: it stays a warning, and
        # goes behind the others, so that it takes only the room they leave.
        before = {point_id for point_id in bends_left_out(self._first) if "bend " + point_id not in self.step_of}
        self.bends = dict(sorted(self.bends.items(), key=lambda bend: bend[0] in before))
        sketch = self.state()
        if left_out := bends_left_out(sketch):
            for point_id, why in left_out.items():
                index = self.step_of.get("bend " + point_id)
                if index is not None or point_id not in before:
                    raise Sketch3DError("invalid_step", index=self.index if index is None else index, reason=why, point_id=point_id)
        answer = _answer(sketch, Problem(sketch, self.resolved, self.sides))
        answer.dropped = dropped
        answer.made = {
            index: [i for i in ids if any(i in things for things in (self.points, self.lines, self.relations, self.sizes))]
            for index, ids in self.made.items()
        }
        answer.warnings = self.warnings + answer.warnings
        return answer

    def _solve_with_ties(self) -> Problem:
        """`_solve`; if it cannot be, without the ties that are to blame, and then without any."""
        for only_blamed in (True, False):
            ties = self.ties & {*self.relations, *self.sizes}
            if not ties:
                break
            try:
                return self._solve()
            except Sketch3DError as error:
                for tie in (only_blamed and ties & set(error.detail.get("blamed", ()))) or ties:
                    self.relations.pop(tie, None)
                    self.sizes.pop(tie, None)
        return self._solve()

    def _solve(self) -> Problem:
        sketch = self.state()
        problem = Problem(sketch, self.resolved, self.sides)
        if (line_id := problem.shared.collapsed_line()) is not None:
            raise self._collapse(line_id)
        for line in sketch.lines:
            if norm(sub(self.place(line.a), self.place(line.b))) < SAME_PLACE:
                raise self._no_length(line.id)
        failed = problem.solve()
        line_id, length = problem.shortest_line()
        if failed is None and length < SAME_PLACE:
            raise self._no_length(line_id)
        if failed is not None or not problem.holds():
            raise self._why_not(problem, failed or problem.equations)
        _put(sketch, problem.solved_places())
        if any(p in self.points and self.points[p].at != place for targets in self.moves for p, place in targets.items()):
            # The rest of this edit may have taken a dragged point along, or made room for it. In the order asked for, so that a later
            # move wins from an earlier one.
            for targets in self.moves:
                before = problem.x.copy()
                problem.drag({p: place for p, place in targets.items() if p in self.points})
                if not problem.holds():
                    problem.x = before
            _put(sketch, problem.solved_places())
        return problem

    def _collapse(self, line_id: str) -> Sketch3DError:
        """Which step was the first to bring a line's ends together."""
        for index in sorted(set(self.step_of.values())):
            relations = [r for r in self.relations.values() if self.step_of.get(r.id, -1) <= index]
            lines = {i: line for i, line in self.lines.items() if self.step_of.get(i, -1) <= index}
            known = [r for r in relations if (r.kind == "follow" or not is_lost(r, self.resolved)) and set(r.lines) <= set(lines)]
            if (first := Shared(self.points.values(), lines, known, self.resolved).collapsed_line()) is not None:
                return Sketch3DError("collapses_line", index=index, line_id=first)
        return Sketch3DError("collapses_line", index=self.index, line_id=line_id)

    def _no_length(self, line_id: str) -> Sketch3DError:
        """A line whose ends came to the same place, though nothing says they are one: "along X" on a line drawn along Y. The last step
        that has to do with its ends did it."""
        ends = {self.lines[line_id].a, self.lines[line_id].b}
        lines = {line.id for line in self.lines.values() if ends & {line.a, line.b}}
        items = [i for i in (*self.relations.values(), *self.sizes.values()) if ends & set(i.points) or lines & set(i.lines)]
        steps = [self.step_of[i] for i in (*(item.id for item in items), *lines) if i in self.step_of]
        return Sketch3DError("collapses_line", index=max(steps, default=self.index), line_id=line_id)

    def _why_not(self, problem: Problem, failed: list[Equation]) -> Sketch3DError:
        for size_id in [s for s in self.sizes if s in self.added][:20]:
            if (measured := self._fixed_at(size_id)) is not None:
                return Sketch3DError("already_implied", index=self.step_of[size_id], measured=measured)
        names = blamed(problem, failed)
        changed = [i for i in (*self.sizes, *self.relations) if i in self.step_of]
        if not any(name in self.step_of for name in names):
            names += [i for i in changed if i not in names]
        steps = {self.step_of[name] for name in names if name in self.step_of}
        more = {"index": steps.pop()} if len(steps) == 1 else {}
        return Sketch3DError("cannot_solve", **more, blamed=names)

    def _fixed_at(self, size_id: str) -> float | None:
        """What a size that cannot be had is held at by the user's own sizes and relations, or None when they do not fix it."""
        size = self.sizes[size_id]
        sketch = _copy(self.state())
        sketch.sizes = [s for s in sketch.sizes if s.id != size_id]
        problem = Problem(sketch, self.resolved, self.sides)
        if problem.solve() is not None:
            return None
        _put(sketch, problem.solved_places())
        try:
            measured = equations.measure(size, equations.positions(sketch), self.lines, self.resolved)
            as_it_is = dataclasses.replace(size, value=measured)
            sketch.sizes.append(as_it_is)
            sides = {**self.sides, size_id: _sides(sketch, self.resolved)[size_id]}
            problem = Problem(sketch, self.resolved, sides)
            others = [i for i in problem.items if i.id != size_id and not getattr(i, "inferred", False)]
            return measured if size_id in find_implied(problem, [*others, as_it_is], {size_id}).whole else None
        except equations.Collapsed:
            return None

    def _leave_out_implied(self, problem: Problem) -> list[str]:
        """Takes out what the solved sketch says already, and refuses what the user added that it says. In this order, each against
        the ones before it: the user's sizes, their relations, the relations a cursor added, and what this edit's own steps made. Of
        each, the older first. Returns the inferred ones that went."""
        if problem.freedom()[2]:
            return []
        by_step = {i for ids in self.made.values() for i in ids}

        def rank(item: Item) -> tuple[int, bool]:
            new = item.id in self.added
            if item.id in by_step:
                return (3, isinstance(item, Relation3D))
            if isinstance(item, Size3D):
                return (0, new)
            return (4 if new else 2, False) if item.inferred else (1, new)

        order = sorted(problem.items, key=rank)
        can_go = {i.id for i in order if i.id in by_step or getattr(i, "inferred", False)}
        found = find_implied(problem, order, can_go)
        dropped = [r.id for r in self.relations.values() if r.id in found.whole and r.id not in by_step]
        for item_id in found.whole:
            self.relations.pop(item_id, None)
            self.sizes.pop(item_id, None)
        for relation_id, axes in found.axes.items():
            self.relations[relation_id].axes = axes
            if relation_id not in by_step:
                self.warnings.append({"type": "relation_narrowed", "id": relation_id, "axes": axes})

        asked = [i for i in order if i.id in self.added and i.id not in can_go]
        if asked:
            sketch = self.state()
            problem = Problem(sketch, self.resolved, self.sides)
            others = [i for i in problem.items if all(i.id != a.id for a in asked)]
            whole = find_implied(problem, [*others, *asked], {i.id for i in asked}).whole
            if said := [item for item in asked if item.id in whole]:
                at = equations.positions(sketch)
                measured = {i.id: equations.measure(i, at, self.lines, self.resolved) for i in said if isinstance(i, Size3D)}
                more = {"measured": measured[said[0].id]} if said[0].id in measured else {}
                error = Sketch3DError("already_implied", index=self.step_of[said[0].id], **more)
                error.implied_sizes = measured
                raise error
        return dropped
