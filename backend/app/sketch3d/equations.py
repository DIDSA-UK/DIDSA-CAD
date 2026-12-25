"""What each relation and size says, as equations with their exact derivatives.

These are the module's own, separate from the ones py-slvs solves (`slvs_system`): they decide whether an answer is right, count the
freedoms, find what is implied, and name what is to blame. "Over-defined" from py-slvs is therefore never taken at its word, and
neither is "solved" (docs/fabrications-investigation.md, 3.2).

Positions and lengths are in units of the sketch's own size (`Scale`), so one tolerance is right from 10 mm to 40 m. Every row is a
residual (0 when it holds) and the derivative by each point it names. Lengths come out in those units, directions and angles in
radians. `parallel`, `on_line`, `on_edge` and `square_to` have three rows of which two are independent: that keeps them free of an
arbitrary choice of two directions, and the ranks are counted, never assumed."""

from __future__ import annotations

import math
from collections.abc import Callable

from app.sketch3d.models import (
    AXES,
    ORIGIN,
    EdgeAt,
    Item,
    Line3D,
    PlaneAt,
    PointAt,
    Relation3D,
    Resolved,
    Size3D,
    Vec,
    add,
    cross,
    dot,
    norm,
    sub,
    times,
)
from app.sketch3d.validate import SLOPE_PLANES

Positions = dict[str, Vec]
Row = tuple[float, dict[str, Vec]]
Rows = Callable[[Positions], list[Row]]
Side = float | tuple[float, float]
UNIT: tuple[Vec, Vec, Vec] = ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
# A component of a plane's normal or an edge's direction below this is 0: a face square to an axis is exactly that.
_SQUARE_TO_AXIS = 1e-10


class Collapsed(Exception):
    """A line has no length, so it has no direction either."""


def axes_of(item: Relation3D) -> list[int]:
    """The coordinates a `same` shares, or the two a `mirror` does."""
    named = {AXES.index(letter) for letter in item.axes}
    return sorted(named if item.kind == "same" else {0, 1, 2} - named)


def unit(v: Vec) -> Vec:
    length = norm(v)
    if length < 1e-12:
        raise Collapsed
    return times(v, 1 / length)


def tidy_direction(v: Vec) -> Vec:
    u = unit(v)
    return unit(tuple(0.0 if abs(c) < _SQUARE_TO_AXIS else c for c in u))


def outward(line1: Line3D, line2: Line3D) -> tuple[tuple[str, str], tuple[str, str]]:
    """Both lines as (from, to), for the angle between them: away from their shared corner, or each from `a` to `b`."""
    for corner in (line1.a, line1.b):
        if corner in (line2.a, line2.b):
            return (corner, line1.b if corner == line1.a else line1.a), (corner, line2.b if corner == line2.a else line2.a)
    return (line1.a, line1.b), (line2.a, line2.b)


def _across(c: Vec, u: Vec, length: float) -> Vec:
    """The derivative of dot(unit(w), c) by w, where w = length * u."""
    return times(sub(c, times(u, dot(c, u))), 1 / length)


def _put(grad: dict[str, Vec], point_id: str, g: Vec) -> None:
    grad[point_id] = add(grad[point_id], g) if point_id in grad else g


def _line_row(value: float, *parts: tuple[str, str, Vec]) -> Row:
    """A row whose derivative by each line's vector (from, to, derivative) is given."""
    grad: dict[str, Vec] = {}
    for start, end, g in parts:
        _put(grad, end, g)
        _put(grad, start, times(g, -1))
    return value, grad


def _parallel(at: Positions, s1: str, e1: str, s2: str | None, e2: str | None, fixed: Vec | None = None) -> list[Row]:
    w1 = sub(at[e1], at[s1])
    u, lu = unit(w1), norm(w1)
    if fixed is None:
        w2 = sub(at[e2], at[s2])
        v, lv = unit(w2), norm(w2)
    else:
        v, lv = fixed, 1.0
    value = cross(u, v)
    rows = []
    for k in range(3):
        parts = [(s1, e1, _across(cross(v, UNIT[k]), u, lu))]
        if fixed is None:
            parts.append((s2, e2, _across(cross(UNIT[k], u), v, lv)))
        rows.append(_line_row(value[k], *parts))
    return rows


def _off_line(at: Positions, p: str, a: str, b: str) -> list[Row]:
    """The part of p - a square to the line a b."""
    w, l_vec = sub(at[p], at[a]), sub(at[b], at[a])
    u, length = unit(l_vec), norm(l_vec)
    along = dot(w, u)
    rows = []
    for k in range(3):
        by_p = sub(UNIT[k], times(u, u[k]))
        by_line = times(_across(add(times(w, u[k]), times(UNIT[k], along)), u, length), -1)
        grad: dict[str, Vec] = {}
        _put(grad, p, by_p)
        _put(grad, a, times(add(by_p, by_line), -1))
        _put(grad, b, by_line)
        rows.append((w[k] - along * u[k], grad))
    return rows


def _length_of(rows: list[Row], wanted: float) -> list[Row]:
    """The length of the vector whose components are `rows`, less `wanted`."""
    r = tuple(row[0] for row in rows)
    length = norm(r)
    if length < 1e-12:
        raise Collapsed
    grad: dict[str, Vec] = {}
    for k, (_, by) in enumerate(rows):
        for point_id, g in by.items():
            _put(grad, point_id, times(g, r[k] / length))
    return [(length - wanted, grad)]


def side_of(size: Size3D, at: Positions, lines: dict[str, Line3D], resolved: Resolved) -> Side:
    """The side or quarter a size is on now; level (or on the plane) is the positive one."""

    def sign(value: float) -> float:
        return -1.0 if value < -1e-9 else 1.0

    if size.kind == "along":
        k = AXES.index(size.axis)
        return sign(at[size.points[1]][k] - at[size.points[0]][k])
    if size.kind == "slope":
        line, (h, v) = lines[size.lines[0]], SLOPE_PLANES[size.plane]
        w = sub(at[line.b], at[line.a])
        return sign(w[h]), sign(w[v])
    if size.kind == "to_plane" and isinstance(where := resolved.get(size.id), PlaneAt):
        return sign(dot(sub(at[size.points[0]], where.point), tidy_direction(where.normal)))
    return 1.0


def measure(size: Size3D, at: Positions, lines: dict[str, Line3D], resolved: Resolved) -> float:
    """What the size is now, in the units of `at` (angles in degrees)."""
    if size.kind == "along":
        k = AXES.index(size.axis)
        return abs(at[size.points[1]][k] - at[size.points[0]][k])
    if size.kind == "to_plane":
        where = resolved[size.id]
        return abs(dot(sub(at[size.points[0]], where.point), tidy_direction(where.normal)))
    line = lines[size.lines[0]]
    if size.kind == "length":
        return norm(sub(at[line.b], at[line.a]))
    if size.kind == "slope":
        h, v = SLOPE_PLANES[size.plane]
        w = sub(at[line.b], at[line.a])
        return math.degrees(math.atan2(abs(w[v]), abs(w[h])))
    if size.kind == "angle":
        (a, b), (c, d) = outward(line, lines[size.lines[1]])
        p, q = sub(at[b], at[a]), sub(at[d], at[c])
        return math.degrees(math.atan2(norm(cross(p, q)), dot(p, q)))
    return norm(tuple(row[0] for row in _off_line(at, size.points[0], line.a, line.b)))


def rows_of(item: Item, lines: dict[str, Line3D], where: PlaneAt | EdgeAt | PointAt | None, side: Side, scale: float) -> Rows:
    """The item's equations; `where` already in the sketch's units, `item.value` (mm) divided by `scale` here."""
    kind = item.kind
    if isinstance(item, Size3D):
        return _size_rows(item, lines, where, side, scale)
    ends = [(lines[line_id].a, lines[line_id].b) for line_id in item.lines]
    if kind in ("same", "mirror"):
        p, q = item.points[:2]
        shared = axes_of(item)

        def same(at: Positions) -> list[Row]:
            rows = [(at[p][k] - at[q][k], {p: UNIT[k], q: times(UNIT[k], -1)}) for k in shared]
            if kind == "mirror":
                m, k = item.points[2], AXES.index(item.axes)
                rows.append(((at[p][k] + at[q][k]) / 2 - at[m][k], {p: times(UNIT[k], 0.5), q: times(UNIT[k], 0.5), m: times(UNIT[k], -1)}))
            return rows

        return same
    if kind in ("follow", "pinned"):
        p, target = item.points[0], where.point
        return lambda at: [(at[p][k] - target[k], {p: UNIT[k]}) for k in range(3)]
    if kind == "on_line":
        return lambda at: _off_line(at, item.points[0], *ends[0])
    if kind == "middle":
        p, a, b = (item.points[0], *(ends[0] if ends else item.points[1:]))
        half = [times(UNIT[k], -0.5) for k in range(3)]
        return lambda at: [(at[p][k] - (at[a][k] + at[b][k]) / 2, {p: UNIT[k], a: half[k], b: half[k]}) for k in range(3)]
    if kind == "parallel":
        return lambda at: _parallel(at, *ends[0], *ends[1])
    if kind == "in_line":
        (a, b), others = ends[0], [p for p in ends[1] if p not in ends[0]]
        return lambda at: [row for p in others for row in _off_line(at, p, a, b)]
    if kind == "square":
        (a, b), (c, d) = ends

        def square(at: Positions) -> list[Row]:
            w1, w2 = sub(at[b], at[a]), sub(at[d], at[c])
            u, v = unit(w1), unit(w2)
            return [_line_row(dot(u, v), (a, b, _across(v, u, norm(w1))), (c, d, _across(u, v, norm(w2))))]

        return square
    if kind == "equal":

        def equal(at: Positions) -> list[Row]:
            rows = []
            for (a, b), (c, d) in zip(ends, ends[1:]):
                w1, w2 = sub(at[b], at[a]), sub(at[d], at[c])
                rows.append(_line_row(norm(w1) - norm(w2), (a, b, unit(w1)), (c, d, times(unit(w2), -1))))
            return rows

        return equal
    if kind == "in_plane":
        n = tidy_direction(where.normal)
        return lambda at: [(dot(sub(at[p], where.point), n), {p: n}) for p in item.points]
    if kind == "beside":
        n, (a, b) = tidy_direction(where.normal), ends[0]

        def beside(at: Positions) -> list[Row]:
            w = sub(at[b], at[a])
            u = unit(w)
            return [_line_row(dot(u, n), (a, b, _across(n, u, norm(w))))]

        return beside
    if kind == "square_to":
        n, (a, b) = tidy_direction(where.normal), ends[0]
        return lambda at: _parallel(at, a, b, None, None, n)
    if kind == "on_edge":
        d, p = tidy_direction(where.direction), item.points[0]

        def on_edge(at: Positions) -> list[Row]:
            w = sub(at[p], where.point)
            off = sub(w, times(d, dot(w, d)))
            return [(off[k], {p: sub(UNIT[k], times(d, d[k]))}) for k in range(3)]

        return on_edge
    raise ValueError(kind)


def _size_rows(size: Size3D, lines: dict[str, Line3D], where, side: Side, scale: float) -> Rows:
    kind = size.kind
    ends = [(lines[line_id].a, lines[line_id].b) for line_id in size.lines]
    if kind == "length":
        (a, b), wanted = ends[0], size.value / scale

        def length(at: Positions) -> list[Row]:
            w = sub(at[b], at[a])
            return [_line_row(norm(w) - wanted, (a, b, unit(w)))]

        return length
    if kind == "along":
        (p, q), k, wanted = size.points, AXES.index(size.axis), side * size.value / scale
        return lambda at: [(at[q][k] - at[p][k] - wanted, {q: UNIT[k], p: times(UNIT[k], -1)})]
    if kind == "slope":
        (a, b), (h, v), (sh, sv), wanted = ends[0], SLOPE_PLANES[size.plane], side, math.radians(size.value)

        def slope(at: Positions) -> list[Row]:
            w = sub(at[b], at[a])
            x, y = sh * w[h], sv * w[v]
            square = x * x + y * y
            if square < 1e-24:
                raise Collapsed
            by = add(times(UNIT[v], sv * x / square), times(UNIT[h], -sh * y / square))
            off = math.atan2(y, x) - wanted
            return [_line_row(math.remainder(off, 2 * math.pi), (a, b, by))]

        return slope
    if kind == "angle":
        ((a, b), (c, d)), wanted = outward(lines[size.lines[0]], lines[size.lines[1]]), math.radians(size.value)

        def angle(at: Positions) -> list[Row]:
            w1, w2 = sub(at[b], at[a]), sub(at[d], at[c])
            u, v = unit(w1), unit(w2)
            sine = norm(cross(u, v))
            if sine < 1e-9:
                raise Collapsed  # the lines are in one direction: which way to open is not known
            by1, by2 = times(_across(v, u, norm(w1)), -1 / sine), times(_across(u, v, norm(w2)), -1 / sine)
            return [_line_row(math.atan2(sine, dot(u, v)) - wanted, (a, b, by1), (c, d, by2))]

        return angle
    if kind == "to_line":
        p, wanted = size.points[0], size.value / scale
        return lambda at: _length_of(_off_line(at, p, *ends[0]), wanted)
    if kind == "to_plane":
        p, n, wanted = size.points[0], tidy_direction(where.normal), side * size.value / scale
        return lambda at: [(dot(sub(at[p], where.point), n) - wanted, {p: n})]
    raise ValueError(kind)


def positions(sketch) -> Positions:
    return {ORIGIN: (0.0, 0.0, 0.0), **{point.id: point.at for point in sketch.points}}
