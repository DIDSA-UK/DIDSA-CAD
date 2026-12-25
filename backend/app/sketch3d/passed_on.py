"""What a deleted point passed on. If a, which goes, was level with b and with c, then b and c were level with each other, and they
stay so: a deleted line must not set free what is left (docs/3d-sketch-worker-briefs.md, brief S).

Three things keep it. A relation of the point that goes moves to one that stays and is level with it in all that the relation is about:
the first corner of a rectangle drawn on a face has the `in_plane`, the others are level with it. An inferred `same` goes between points
that were level only by way of what is gone, and an inferred `parallel`, `in_line` or `equal` between lines that were so only by way of
a line that is gone.

What no relation can say is not kept (the scope, section 4, "As built", has the list). Nor is what only a size said."""

from __future__ import annotations

import dataclasses
from collections.abc import Callable, Iterable
from typing import TYPE_CHECKING

import numpy as np

from app.sketch3d.equations import tidy_direction
from app.sketch3d.models import AXES, ORIGIN, Relation3D, Sketch3D
from app.sketch3d.shared import Shared
from app.sketch3d.solver import INDEPENDENT, is_lost

if TYPE_CHECKING:
    from app.sketch3d.steps import Work

Link = tuple[str, str, int]  # two points and the axis they are level on


class _Levels:
    """Points in groups that links join, for each axis. (`_alike` has lines in it, on axis 0.)"""

    def __init__(self, links: Iterable[Link] = ()):
        self._parent: dict[tuple[str, int], tuple[str, int]] = {}
        for link in links:
            self.join(*link)

    def root(self, c: tuple[str, int]) -> tuple[str, int]:
        while (up := self._parent.get(c, c)) != c:
            self._parent[c] = self._parent.get(up, up)
            c = up
        return c

    def join(self, p: str, q: str, axis: int) -> bool:
        one, other = self.root((p, axis)), self.root((q, axis))
        self._parent[one] = other
        return one != other

    def together(self, p: str, q: str, axis: int) -> bool:
        return self.root((p, axis)) == self.root((q, axis))


def keep(work: Work, before: Sketch3D, asked: set[str]) -> None:
    """Makes up in `work`, from which things were just deleted, for what went with them. `before` is the sketch as it was. `asked`: the
    ids that the user deleted; what those relations said goes."""
    relations = [r for r in before.relations if r.id not in asked and (r.kind == "follow" or not is_lost(r, work.resolved))]
    lost = [r for r in relations if (left := work.relations.get(r.id)) is None or len(left.points) < len(r.points)]
    if not lost:
        return
    was = Shared(before.points, {line.id: line for line in before.lines}, relations, work.resolved)
    stay = [ORIGIN, *work.points]
    links = {link for r in lost for link in was.links.get(r.id, ())}
    links |= _by_halves(relations, {r.id for r in lost}, was, stay)
    levels = _Levels(links)
    alike = {kind: _alike(relations, kind) for kind in ("in_line", "parallel", "equal")}
    for relation in lost:
        _hand_over(work, relation, levels, stay, was, alike)

    now, axes = work.shared(), {}
    for k in range(3):
        for p, q in _in_a_row(stay, lambda p: levels.root((p, k))):
            if now.join((p, k), (q, k)):
                axes.setdefault((p, q), []).append(k)
    for (p, q), which in axes.items():
        work.put_inferred("same", points=[p, q], axes="".join(AXES[k] for k in which))
    for kind, groups in alike.items():
        said = _alike(work.relations.values(), kind)
        for one, other in _in_a_row([i for i in was.lines if i in work.lines], lambda line_id: groups.root((line_id, 0))):
            if said.join(one, other, 0):
                work.put_inferred(kind, lines=[one, other])


def _alike(relations: Iterable[Relation3D], kind: str) -> _Levels:
    """The lines that relations of a kind say are parallel to each other, and so on. Lines in one row are parallel too."""
    kinds = (kind, "in_line") if kind == "parallel" else (kind,)
    return _Levels((r.lines[0], other, 0) for r in relations if r.kind in kinds for other in r.lines[1:])


def _in_a_row(points: list[str], group_of: Callable[[str], object]) -> list[tuple[str, str]]:
    """The first point of each group with every other one of it."""
    first: dict[object, str] = {}
    return [(there, p) for p in points if (there := first.setdefault(group_of(p), p)) != p]


def _halves(relation: Relation3D, was: Shared) -> list[tuple[str, str, str, int]]:
    """Where a relation says that a point is half way between two: (one, other, the point, axis)."""
    if relation.kind == "mirror":
        return [(*relation.points, AXES.index(relation.axes))]
    if relation.kind == "middle":
        line = was.lines[relation.lines[0]] if relation.lines else None
        one, other = (line.a, line.b) if line else relation.points[1:]
        return [(one, other, relation.points[0], k) for k in range(3)]
    return []


def _by_halves(relations: list[Relation3D], lost: set[str], was: Shared, stay: list[str]) -> set[Link]:
    """The points that stay and were level by way of points half way between others. The foot and the top of a mirrored post are above
    each other only because those of the first post are, and a joist between two beams is square to them only because it is a third of the
    way along both. No `same` says so, so one that is lost leaves nothing to follow. On each axis it is a set of linear equations."""
    level = _Levels(link for links in was.links.values() for link in links)
    halves = [(relation.id in lost, half) for relation in relations for half in _halves(relation, was)]
    found: set[Link] = set()
    for k in {k for gone, (_, _, _, k) in halves if gone}:
        equations = [[level.root((p, k)) for p in half[:3]] for _, half in halves if half[3] == k]
        columns = {root: n for n, root in enumerate(dict.fromkeys(root for roots in equations for root in roots))}
        origin = level.root((ORIGIN, k))
        columns.setdefault(origin, len(columns))
        one_of = {root: p for p in reversed(stay) if (root := level.root((p, k))) in columns}
        if len(one_of) < 2:
            continue
        matrix = np.zeros((len(equations) + 1, len(columns)))
        matrix[-1, columns[origin]] = 1.0  # it is at 0
        for row, (a, b, middle) in zip(matrix, equations):
            row[columns[a]] += 0.5
            row[columns[b]] += 0.5
            row[columns[middle]] -= 1.0
        _, size, ways = np.linalg.svd(matrix)
        free = ways[int((size > INDEPENDENT * size[0]).sum()) :].T  # how each can move: those that always move alike are level
        while one_of:
            root, p = one_of.popitem()
            alike = [r for r in one_of if np.abs(free[columns[r]] - free[columns[root]]).max(initial=0.0) < INDEPENDENT]
            found |= {(p, one_of.pop(r), k) for r in alike}
    return found


def _about(relation: Relation3D, place: int, was: Shared) -> list[int] | None:
    """The axes on which the point at `place` in a relation's list matters to it; None when it is not one to hand over."""
    where = was.resolved.get(relation.id)
    if relation.kind == "in_plane":
        return [k for k, part in enumerate(tidy_direction(where.normal)) if part]
    if relation.kind == "on_edge":
        along = [k for k, part in enumerate(tidy_direction(where.direction)) if part]
        return [k for k in range(3) if len(along) > 1 or k not in along]
    if relation.kind == "mirror" and place == 2:
        return [AXES.index(relation.axes)]
    if relation.kind in ("mirror", "on_line", "middle"):
        return [0, 1, 2]
    return None


# What a line that goes had, a line that was so to it can have: a line parallel to it, or in one row with it.
_GOES_TO = {"square": "parallel", "beside": "parallel", "square_to": "parallel", "on_line": "in_line"}


def _hand_over(work: Work, lost: Relation3D, levels: _Levels, stay: list[str], was: Shared, alike: dict[str, _Levels]) -> None:
    """Gives a relation's points and lines that are gone to ones that stay, if there is one for each."""
    lines = []
    for line_id in lost.lines:
        if line_id not in work.lines:
            groups = alike.get(_GOES_TO.get(lost.kind, ""))
            line_id = groups and next((i for i in was.lines if i in work.lines and groups.together(i, line_id, 0)), None)
            if line_id is None:
                return
        lines.append(line_id)
    points = []
    for place, p in enumerate(lost.points):
        if p != ORIGIN and p not in work.points:
            axes = _about(lost, place, was)
            other = None if axes is None else next((q for q in stay if all(levels.together(p, q, k) for k in axes)), None)
            if other is None or (other == ORIGIN and lost.kind in ("in_plane", "on_edge")):
                if lost.kind == "in_plane":
                    continue
                return
            p = other
        points.append(p)
    ends = {end for i in lines for end in (work.lines[i].a, work.lines[i].b)}
    points, lines = list(dict.fromkeys(points)), list(dict.fromkeys(lines))
    if len(lines) < len(lost.lines) or not (points or lines) or ends & set(points):
        return
    if len(points) == len(lost.points) or (points and lost.kind == "in_plane"):
        work.relations[lost.id] = dataclasses.replace(lost, points=points, lines=lines)
