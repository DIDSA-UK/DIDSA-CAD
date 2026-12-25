"""The steps that make several things at once: `pull`, `mirror`, `split` and `box`. They keep what they made related to what it was
made from (docs/fabrications-investigation.md, 3.2), so that a table is three sizes and a mirrored half follows the other.

No line is ever laid over another, whole or in part: that part of a step does nothing. A new point that would lie on one there is, is
that one. What a step adds that the sketch already says is left out again by `Work.finish`."""

from __future__ import annotations

import math
import uuid
from collections.abc import Iterable
from typing import TYPE_CHECKING

import numpy as np

from app.sketch3d.models import (
    AXES,
    MAX_LINES,
    ORIGIN,
    SAME_PLACE,
    Line3D,
    Point3D,
    Relation3D,
    Size3D,
    Sketch3DError,
    Vec,
    norm,
    sub,
)
from app.sketch3d.validate import SMALLEST, check_number, check_point, refuse

if TYPE_CHECKING:
    from app.sketch3d.steps import Work

_UP_TO = 1000


class _Maker:
    """Adds things to the sketch for one step, and notes their ids."""

    def __init__(self, work: Work):
        self.work = work
        self.ids = work.made.setdefault(work.index, [])
        self.is_tie = False  # whether what is added now only ties a point that was there already

    def _id(self, letter: str) -> str:
        new_id = letter + uuid.uuid4().hex[:12]
        self.ids.append(new_id)
        return new_id

    def there(self, place: Vec) -> str | None:
        """The point at a place, the origin included."""

        ids = [ORIGIN, *self.work.points]
        away = np.linalg.norm(np.array([self.work.place(i) for i in ids]) - np.array(place), axis=1)
        nearest = int(away.argmin())
        return ids[nearest] if away[nearest] < SAME_PLACE else None

    def point(self, place: Vec) -> str:
        """The point at a place, a new one if there is none."""
        if (there := self.there(place)) is not None:
            return there
        point = Point3D(self._id("p"), *place)
        check_point(point)
        self.work.points[point.id] = point
        return point.id

    def line(self, a: str, b: str, construction: bool) -> None:
        if a != b and self.work.line_between(a, b) is None and not self.work.lies_over(a, b):
            self.work.put_line(Line3D(self._id("l"), a, b, construction))
            if len(self.work.lines) > MAX_LINES:
                raise Sketch3DError("sketch_too_large")

    def relation(self, kind: str, points: Iterable[str] = (), lines: Iterable[str] = (), axes: Iterable[int] = ()) -> None:
        points = list(points)
        if len(set(points)) < len(points):
            return  # two points that lie on each other have one copy
        relation = Relation3D(self._id("r"), kind, points, list(lines), "".join(AXES[k] for k in sorted(axes)))
        self.work.relations[relation.id] = relation
        if self.is_tie:
            self.work.ties.add(relation.id)
        self.work.step_of[relation.id] = self.work.index

    def along(self, a: str, b: str, k: int, value: float) -> None:
        size = Size3D(self._id("s"), "along", [a, b], axis=AXES[k], value=value)
        if self.is_tie:
            self.work.ties.add(size.id)
        self.work.step_of[size.id] = self.work.index
        self.work.put_size(size)


def _axis(step: dict) -> int:
    if step["axis"] not in ("x", "y", "z"):
        raise refuse("wrong_axes")
    return AXES.index(step["axis"])


def _lines(work: Work, step: dict) -> list[Line3D]:
    lines = list({line.id: line for line in map(work.line, step["line_ids"])}.values())
    if not lines:
        raise refuse("wrong_shape")
    return lines


def _count(value: object) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not 1 <= value <= _UP_TO:
        raise refuse("out_of_range")
    return value


def _pieces(points: list[str], pairs: list[tuple[str, str]]) -> list[list[tuple[str | None, str]]]:
    """Points in the pieces that `pairs` connect, each as (the point it is reached from, the point), nearest first."""
    beside: dict[str, list[str]] = {p: [] for p in points}
    for a, b in pairs:
        beside[a].append(b)
        beside[b].append(a)
    pieces, seen = [], set()
    for start in points:
        if start in seen:
            continue
        seen.add(start)
        piece = [(None, start)]
        for _, here in piece:
            for other in beside[here]:
                if other not in seen:
                    seen.add(other)
                    piece.append((here, other))
        pieces.append(piece)
    return pieces


def pull(work: Work, step: dict) -> None:
    """Copies lines along an axis, `copies` times, each `distance` from the last, and with `join` joins their corners.

    A copy's point keeps the original's other two coordinates. Along the axis the copy is as deep as the original: level points stay
    level, and a line that is not keeps its copy parallel (or as long, when it runs along the axis). One size places the first copy;
    each later one keeps the one before it in the middle, so that the one size spaces them all."""
    lines, k, distance = _lines(work, step), _axis(step), check_number(step["distance"])
    copies = _count(step.get("copies", 1))
    if abs(distance) < SMALLEST:
        raise refuse("out_of_range")
    if len(lines) * copies > MAX_LINES * 2:
        raise Sketch3DError("sketch_too_large")
    make, shared = _Maker(work), work.shared()
    others = {0, 1, 2} - {k}
    originals = list(dict.fromkeys(end for line in lines for end in (line.a, line.b)))
    corners = [p for p in originals if sum(p in (line.a, line.b) for line in lines) > 1] if step.get("join", False) else []
    copy_of: list[dict[str, str]] = [{p: p for p in originals}]

    for n in range(1, copies + 1):
        before, now, used = copy_of[-1], {}, set()
        copy_of.append(now)

        def copy(p: str) -> str:
            if p not in now:
                place = list(work.place(p))
                place[k] += n * distance
                now[p] = make.point(tuple(place))
                used.add(p)
            return now[p]

        def free(a: Vec, b: Vec) -> bool:
            """No line there yet, asked before any point is made for it."""
            return not _covered(work, a, b)

        def moved(p: str, by: int) -> Vec:
            place = list(work.place(p))
            place[k] += by * distance
            return tuple(place)

        pairs = []
        for line in lines:
            if free(moved(line.a, n), moved(line.b, n)):
                make.line(copy(line.a), copy(line.b), line.construction)
                pairs.append((line.a, line.b))
        for p in corners:
            if p in before and free(moved(p, n - 1), moved(p, n)):
                make.line(before[p], copy(p), False)

        for p in originals:  # where a copy is there already, the next one is spaced from it
            if p not in now and (there := make.there(moved(p, n))) is not None:
                now[p] = there

        # Points that were there already are tied to the original like the new ones. `Work.finish` takes out what that says twice, and
        # what cannot hold.
        base: str | None = None  # the point whose depth the rest of this copy goes by
        for piece in _pieces(sorted(now, key=lambda p: p in used), pairs):
            for reached_from, p in piece:
                if p not in used:
                    base = base or p
                    continue
                make.is_tie = now[p] not in make.ids
                if reached_from is not None:
                    make.relation("same", [p, now[p]], axes=others)
                    _as_deep(work, make, shared.level_axes(reached_from, p), k, (reached_from, p), now)
                elif base is not None and shared.together(k, base, p):
                    make.relation("same", [p, now[p]], axes=others)
                    make.relation("same", [now[base], now[p]], axes=[k])
                elif n > 1 and p in copy_of[n - 1] and p in copy_of[n - 2]:
                    make.relation("mirror", [copy_of[n - 2][p], now[p], copy_of[n - 1][p]], axes=[k])
                    base = base or p
                else:
                    make.relation("same", [p, now[p]], axes=others)
                    make.along(p, now[p], k, abs(n * distance))
                    base = base or p


def _covered(work: Work, a: Vec, b: Vec) -> bool:
    """`Work.lies_over` for two places."""
    names = ("", " ")  # no id is either
    work.points[names[0]], work.points[names[1]] = Point3D("", *a), Point3D(" ", *b)
    try:
        return work.lies_over(*names)
    finally:
        for name in names:
            del work.points[name]


def _as_deep(work: Work, make: _Maker, level: list[int], k: int, pair: tuple[str, str], now: dict[str, str]) -> None:
    """Holds a copied point as far along the axis from the copy it is reached from as the original is from its own."""
    here, p = pair
    if k in level:
        make.relation("same", [now[here], now[p]], axes=[k])
        return
    original, copied = work.line_between(here, p), work.line_between(now[here], now[p])
    if original is not None and copied is not None:
        # Across the axis the copy has the same two coordinates already, so "parallel" says as deep; but nothing of a line that runs
        # along the axis. That one is kept as long.
        runs = sub(work.place(p), work.place(here))
        make.relation("equal" if abs(runs[k]) > 0.99 * norm(runs) else "parallel", lines=[original.id, copied.id])


def mirror(work: Work, step: dict) -> None:
    """Copies lines to the other side of a point, or of the middle of a line, along an axis. A point on the mirror plane is its own
    copy and is kept there. The middle of a line becomes a point that stays the middle."""
    lines, k = _lines(work, step), _axis(step)
    if (step.get("point_id") is None) == (step.get("line_id") is None):
        raise refuse("wrong_shape")
    make, shared = _Maker(work), work.shared()
    about_line = None
    if step.get("point_id") is not None:
        middle: str | None = work.known_point(step["point_id"])
        centre = work.place(middle)
    else:
        about_line = work.line(step["line_id"])
        a, b = work.place(about_line.a), work.place(about_line.b)
        centre = tuple((p + q) / 2 for p, q in zip(a, b))
        middle = next((r.points[0] for r in work.relations.values() if r.kind == "middle" and r.lines == [about_line.id]), None)

    def across(p: str) -> Vec:
        place = list(work.place(p))
        place[k] = 2 * centre[k] - place[k]
        return tuple(place)

    copy: dict[str, str] = {}

    for line in lines:
        if norm(sub(across(line.a), work.place(line.a))) < SAME_PLACE and norm(sub(across(line.b), work.place(line.b))) < SAME_PLACE:
            continue  # it lies in the mirror plane
        if _covered(work, across(line.a), across(line.b)):
            continue
        if middle is None:
            middle = make.point(centre)
            make.relation("middle", [middle], [about_line.id])
        for p in (line.a, line.b):
            if p in copy:
                continue
            if norm(sub(across(p), work.place(p))) < SAME_PLACE:
                copy[p] = p
                if p != middle and not shared.together(k, p, middle):
                    make.relation("same", [p, middle], axes=[k])
                continue
            copy[p] = make.point(across(p))
            make.is_tie = copy[p] not in make.ids
            make.relation("mirror", [p, copy[p], middle], axes=[k])
            make.is_tie = False
        make.line(copy[line.a], copy[line.b], line.construction)


def split(work: Work, step: dict) -> None:
    """Puts evenly spaced points on a line: `parts` bays, or as many as it takes for none to be wider than `spacing`. The line stays
    whole, with its sizes and relations. One point is its `middle`; more are each on it and in the middle of the two beside it."""
    line = work.line(step["line_id"])
    a, b = work.place(line.a), work.place(line.b)
    if (step.get("parts") is None) == (step.get("spacing") is None):
        raise refuse("wrong_shape")
    if step.get("parts") is not None:
        parts = _count(step["parts"])
    else:
        spacing = check_number(step["spacing"])
        if spacing < SMALLEST:
            raise refuse("out_of_range")
        parts = _count(max(1, math.ceil(norm(sub(b, a)) / spacing - 1e-6)))
    make = _Maker(work)
    row = [line.a]
    for n in range(1, parts):
        row.append(make.point(tuple(p + (q - p) * n / parts for p, q in zip(a, b))))
    row.append(line.b)
    for relation in work.relations.values():
        if relation.lines == [line.id] and relation.kind in ("on_line", "middle") and relation.points[0] in row:
            relation.inferred = False  # a point that a cursor caught there is now the user's, like the new ones
            work.added.discard(relation.id)  # but not something they asked for, to be refused when the split says it too
    for n in range(1, parts):
        if parts == 2:
            make.relation("middle", [row[n]], [line.id])
        else:
            make.relation("on_line", [row[n]], [line.id])
            make.relation("middle", [row[n], row[n - 1], row[n + 1]])


def box(work: Work, step: dict) -> None:
    """A box frame from one of its bottom corners: `width` along X, `depth` along Z, `height` along Y, a negative one the other way.
    Three sizes, and every corner takes its coordinates from the three next to the first."""
    at = work.known_point(step["at"])
    reach = [check_number(step[name]) for name in ("width", "height", "depth")]
    if min(abs(r) for r in reach) < SMALLEST:
        raise refuse("out_of_range")
    make, start = _Maker(work), work.place(at)
    corner = {(0, 0, 0): at}
    for where in ((1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (1, 0, 1), (0, 1, 1), (1, 1, 1)):
        corner[where] = make.point(tuple(s + r * w for s, r, w in zip(start, reach, where)))
    for where in corner:
        for k in range(3):
            other = tuple(1 if n == k else w for n, w in enumerate(where))
            on_the_floor = k != 1 and where[1] == 0
            if not where[k] and (step.get("feet", True) or not on_the_floor):
                make.line(corner[where], corner[other], False)
    first = {k: corner[tuple(int(n == k) for n in range(3))] for k in range(3)}
    for k, point_id in first.items():
        make.relation("same", [at, point_id], axes={0, 1, 2} - {k})
    for where, point_id in corner.items():
        if sum(where) > 1:
            taken: dict[str, list[int]] = {}
            for k in range(3):
                # From the corner that is out along this axis; a coordinate at the start's comes with the first of those.
                source = first[k] if where[k] else first[where.index(1)]
                taken.setdefault(source, []).append(k)
            for source, axes in taken.items():
                make.relation("same", [source, point_id], axes=axes)
    for k, point_id in first.items():
        make.along(at, point_id, k, abs(reach[k]))
