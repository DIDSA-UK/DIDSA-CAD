"""The shape of a 3D sketch: ids, what each kind takes, the values allowed. Nothing here solves anything."""

from __future__ import annotations

import dataclasses
import math
import re

from app.sketch3d.models import (
    AXES,
    MAX_LINES,
    ORIGIN,
    SAME_PLACE,
    Bend3D,
    Item,
    Line3D,
    Point3D,
    Relation3D,
    Size3D,
    Sketch3D,
    Sketch3DError,
    dot,
    norm,
    sub,
)

_ID = re.compile(r"[A-Za-z0-9_-]{1,64}\Z")
LARGEST_MM = 1e7
# A size nearer than this to 0 (mm or degrees) is 0, and a slope or an angle this near its other end is there.
SMALLEST = 1e-6

# kind: points (fewest, most), lines (fewest, most), the part fields one of which must be set.
_ANY = 10**9
_RELATIONS: dict[str, tuple[tuple[int, int], tuple[int, int], tuple[str, ...]]] = {
    "same": ((2, 2), (0, 0), ()),
    "on_line": ((1, 1), (1, 1), ()),
    "middle": ((1, 1), (1, 1), ()),  # or three points: `_check_shape`
    "parallel": ((0, 0), (2, 2), ()),
    "square": ((0, 0), (2, 2), ()),
    "in_line": ((0, 0), (2, 2), ()),
    "equal": ((0, 0), (2, _ANY), ()),
    "in_plane": ((1, _ANY), (0, 0), ("plane",)),
    "beside": ((0, 0), (1, 1), ("plane",)),
    "square_to": ((0, 0), (1, 1), ("plane",)),
    "on_edge": ((1, 1), (0, 0), ("edge",)),
    "follow": ((1, 1), (0, 0), ("vertex", "circle_centre", "edge_middle")),
    "pinned": ((1, 1), (0, 0), ()),
    "mirror": ((3, 3), (0, 0), ()),
}
_SIZES: dict[str, tuple[tuple[int, int], tuple[int, int], tuple[str, ...]]] = {
    "length": ((0, 0), (1, 1), ()),
    "along": ((2, 2), (0, 0), ()),
    "slope": ((0, 0), (1, 1), ()),
    "angle": ((0, 0), (2, 2), ()),
    "to_line": ((1, 1), (1, 1), ()),
    "to_plane": ((1, 1), (0, 0), ("plane",)),
}
_PART_FIELDS = ("plane", "edge", "vertex", "circle_centre", "edge_middle")
# The origin is a point like any other, but holding it to something of the part, or pinning it, can never do anything.
_NOT_THE_ORIGIN = ("in_plane", "on_edge", "follow", "pinned", "to_plane")
SLOPE_PLANES = {"front": (0, 1), "right": (2, 1), "top": (0, 2)}  # plane: (the level axis, the other)


def refuse(reason: str, **more: object) -> Sketch3DError:
    """`invalid_step`; `steps` adds the step's `index`. Checking a whole state (PUT state) has no step, so there it stays None."""
    return Sketch3DError("invalid_step", index=None, reason=reason, **more)


def check_id(new_id: object) -> None:
    if not isinstance(new_id, str) or not _ID.match(new_id) or new_id == ORIGIN:
        raise refuse("bad_id")


def check_number(value: object) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise refuse("not_a_number")
    if abs(value) > LARGEST_MM:
        raise refuse("out_of_range")
    return float(value)


def check_point(point: Point3D) -> None:
    check_id(point.id)
    point.x, point.y, point.z = (check_number(v) for v in point.at)


def check_line(line: Line3D, points: dict[str, Point3D]) -> None:
    check_id(line.id)
    for end in (line.a, line.b):
        if end != ORIGIN and end not in points:
            raise refuse("unknown_id", id=end)
    if line.a == line.b:
        raise refuse("same_ends")


def check_size_value(size: Size3D) -> None:
    value = size.value = check_number(size.value)
    most = {"slope": 90.0, "angle": 180.0}.get(size.kind)
    if value <= -SMALLEST or (most is not None and value >= most + SMALLEST):
        raise refuse("out_of_range")
    if value < SMALLEST or (most is not None and value > most - SMALLEST):
        raise refuse("use_relation")


def check_item(item: Item, points: dict[str, Point3D], lines: dict[str, Line3D]) -> None:
    """One relation or size: its id, what it takes, that those exist, and a size's value."""
    check_id(item.id)
    kinds = _RELATIONS if isinstance(item, Relation3D) else _SIZES
    if item.kind not in kinds:
        raise refuse("unknown_kind")
    _check_shape(item, *kinds[item.kind])
    for point_id in item.points:
        if point_id == ORIGIN:
            if item.kind in _NOT_THE_ORIGIN:
                raise refuse("origin")
        elif point_id not in points:
            raise refuse("unknown_id", id=point_id)
    for line_id in item.lines:
        if line_id not in lines:
            raise refuse("unknown_id", id=line_id)
    if item.kind in ("on_line", "middle", "to_line") and item.lines:
        line = lines[item.lines[0]]
        if item.points[0] in (line.a, line.b):
            raise refuse("own_end")
    if isinstance(item, Size3D):
        check_size_value(item)


def _check_shape(item: Item, n_points: tuple[int, int], n_lines: tuple[int, int], part: tuple[str, ...]) -> None:
    if item.kind == "middle" and not item.lines:  # a point in the middle of two others: `split` makes these
        n_points, n_lines = (3, 3), (0, 0)
    if not (n_points[0] <= len(item.points) <= n_points[1] and n_lines[0] <= len(item.lines) <= n_lines[1]):
        raise refuse("wrong_shape")
    if len(set(item.points)) != len(item.points) or len(set(item.lines)) != len(item.lines):
        raise refuse("used_twice")
    given = [name for name in _PART_FIELDS if getattr(item.part, name, None) is not None]
    if len(given) != (1 if part else 0) or any(name not in part for name in given):
        raise refuse("wrong_part")
    if isinstance(item, Relation3D):
        wanted = {"same": (1, 3), "mirror": (1, 1)}.get(item.kind, (0, 0))
        if not wanted[0] <= len(item.axes) <= wanted[1] or len(set(item.axes)) != len(item.axes) or set(item.axes) - set(AXES):
            raise refuse("wrong_axes")
        return
    if (item.kind == "along") != (len(item.axis) == 1 and item.axis in AXES) or (item.kind != "along" and item.axis):
        raise refuse("wrong_axes")
    if (item.kind == "slope") != (item.plane in SLOPE_PLANES) or (item.kind != "slope" and item.plane):
        raise refuse("wrong_plane")


def lines_at(point_id: str, lines: list[Line3D]) -> list[Line3D]:
    return [line for line in lines if point_id in (line.a, line.b)]


def bend_tangent(radius: float, corner, end1, end2) -> float:
    """How far from the sharp corner a bend begins, on both lines. Infinite when the line doubles back on itself."""
    u, v = sub(end1, corner), sub(end2, corner)
    lengths = norm(u) * norm(v)
    if lengths == 0:
        return math.inf
    half = math.acos(max(-1.0, min(1.0, dot(u, v) / lengths))) / 2
    return radius / math.tan(half) if half > 1e-9 else math.inf


def check_bends(sketch: Sketch3D) -> tuple[str, str] | None:
    """The first bend that cannot be made: (point id, reason), or None. `bend_corner`: not exactly two lines meet there, or they run
    straight on. `bend_too_short`: a line has no room for the bends at its ends."""
    if not sketch.bends:
        return None
    at = {point.id: point.at for point in sketch.points}
    at[ORIGIN] = (0.0, 0.0, 0.0)
    meeting: dict[str, list[Line3D]] = {}
    for line in sketch.lines:
        meeting.setdefault(line.a, []).append(line)
        meeting.setdefault(line.b, []).append(line)
    used: dict[str, float] = {}
    for bend in sketch.bends:
        lines = meeting.get(bend.point_id, [])
        if len(lines) != 2:
            return bend.point_id, "bend_corner"
        ends = [at[line.b if line.a == bend.point_id else line.a] for line in lines]
        tangent = bend_tangent(bend.radius, at[bend.point_id], *ends)
        if tangent < 1e-9 * bend.radius:
            return bend.point_id, "bend_corner"
        for line, end in zip(lines, ends):
            used[line.id] = used.get(line.id, 0.0) + tangent
            if used[line.id] > norm(sub(end, at[bend.point_id])) * (1 + 1e-9):
                return bend.point_id, "bend_too_short"
    return None


def bends_left_out(sketch: Sketch3D) -> dict[str, str]:
    """Every bend that is not made, by point id, with why: the first that cannot be, then the first of the rest, and so on."""
    out: dict[str, str] = {}
    while (bad := check_bends(dataclasses.replace(sketch, bends=[b for b in sketch.bends if b.point_id not in out]))) is not None:
        out[bad[0]] = bad[1]
    return out


def check_radius(bend: Bend3D) -> None:
    bend.radius = check_number(bend.radius)
    if bend.radius < SMALLEST:
        raise refuse("out_of_range")


def check_state(sketch: Sketch3D) -> None:
    """A whole state: raises `Sketch3DError`. It does not ask whether the state is solved."""
    if len(sketch.lines) > MAX_LINES:
        raise Sketch3DError("sketch_too_large")
    ids = [thing.id for things in (sketch.points, sketch.lines, sketch.relations, sketch.sizes) for thing in things]
    if len(set(ids)) != len(ids):
        raise refuse("id_in_use")
    points = {point.id: point for point in sketch.points}
    lines = {line.id: line for line in sketch.lines}
    for point in sketch.points:
        check_point(point)
    for line in sketch.lines:
        check_line(line, points)
    at = {ORIGIN: (0.0, 0.0, 0.0), **{point.id: point.at for point in sketch.points}}
    for line in sketch.lines:
        if norm(sub(at[line.a], at[line.b])) < SAME_PLACE:
            raise Sketch3DError("collapses_line", index=None, line_id=line.id)
    if len({frozenset((line.a, line.b)) for line in sketch.lines}) != len(sketch.lines):
        raise refuse("line_over_line")
    for item in (*sketch.relations, *sketch.sizes):
        check_item(item, points, lines)
    if len({bend.point_id for bend in sketch.bends}) != len(sketch.bends):
        raise refuse("used_twice")
    for bend in sketch.bends:
        check_radius(bend)
        if bend.point_id != ORIGIN and bend.point_id not in points:
            raise refuse("unknown_id", id=bend.point_id)
        if len(lines_at(bend.point_id, sketch.lines)) != 2:
            raise refuse("bend_corner", point_id=bend.point_id)
