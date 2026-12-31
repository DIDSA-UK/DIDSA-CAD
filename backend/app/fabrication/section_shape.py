"""The outline of a section, from its shape and sizes, and what can be read off it: area, centroid, anchors, a face to extrude.

`outline(shape, dims)` makes one (`own_outline` for a section the user drew); a size that makes no sense is `InvalidSection`, with a
`reason`. `describe` is the answer of `POST /document/sections/outline`.

Millimetres. `x` runs right along the width `b`, `y` up along the height `h`, and 0,0 is the middle of the bounding box. The flange of a tee
is at the top, the web of a channel at the left, the corner of an angle at the bottom left. Flanges with a slope have the thickness `tf` half
way along a channel's width and a quarter of the way in on a beam's.

Every loop is kept anticlockwise, holes too; the first is the outside. A loop goes to and from JSON as
`[{"start": [x, y], "end": [x, y], "mid": [x, y] | null}, ...]`, where `mid` is a point of an arc, half way along it; a circle is two arcs."""

from __future__ import annotations

import math
from dataclasses import dataclass
from functools import cached_property, lru_cache
from typing import Iterable, Iterator, Mapping, Sequence

import numpy as np
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakeWire
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.GC import GC_MakeArcOfCircle
from OCC.Core.gp import gp_Ax2, gp_Circ, gp_Dir, gp_Pln, gp_Pnt
from OCC.Core.TopoDS import TopoDS_Face, TopoDS_Wire, topods

Point = tuple[float, float]
AnchorKey = int | str  # 1 to 9 as on a phone keypad, "centroid", or "origin" (a section the user drew)

STEEL_G_CM3 = 7.85
_TINY = 1e-6
_INSIDE = 0.05  # mm
_TOUCH = 0.01  # mm: a line no deeper than this in an arc only touches it, and whether rounding calls that a crossing must not matter
_JOINED = 0.01  # a drawn outline whose ends are this near each other is closed
# The most a section the user drew may have: far more than any section, and little enough to be worked on at once.
_MOST_LOOPS, _MOST_SIDES = 100, 1000
_FARTHEST = 1e6  # mm

DIMS = {
    "tube_rect": ("h", "b", "t", "ro", "ri"),
    "tube_round": ("d", "t"),
    "angle": ("h", "b", "t", "r1", "r2"),
    "channel": ("h", "b", "tw", "tf", "r1", "r2", "slope"),
    "beam": ("h", "b", "tw", "tf", "r", "slope"),
    "tee": ("h", "b", "tw", "tf", "r"),
    "bar_round": ("d",),
    "bar_rect": ("h", "b"),
}
_MAY_BE_ZERO = {"ro", "ri", "r1", "r2", "r", "slope"}


class InvalidSection(ValueError):
    """`reason`: `unknown_shape`, `missing_size`, `size_not_positive`, `wall_too_thick`, `radius_too_large`, `no_outline`, `not_closed`,
    `crosses_itself`, `hole_outside`, `too_complex`, `unknown_anchor`."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


@dataclass(frozen=True)
class Seg:
    """A side of a loop: straight, or an arc through `mid`, which is half way along it."""

    start: Point
    end: Point
    mid: Point | None = None

    @cached_property
    def arc(self) -> tuple[Point, float, float]:
        """Centre, radius and the angle turned through, anticlockwise positive."""
        assert self.mid is not None
        (ax, ay), (bx, by), (cx, cy) = self.start, self.mid, self.end
        bx, by, cx, cy = bx - ax, by - ay, cx - ax, cy - ay
        d = 2 * (bx * cy - by * cx)
        if abs(d) < 1e-12:
            raise InvalidSection("no_outline")
        b2, c2 = bx * bx + by * by, cx * cx + cy * cy
        ux, uy = (cy * b2 - by * c2) / d, (bx * c2 - cx * b2) / d
        centre, radius = (ax + ux, ay + uy), math.hypot(ux, uy)
        begin, finish = (math.atan2(p[1] - centre[1], p[0] - centre[0]) for p in (self.start, self.end))
        turned = (finish - begin) % (2 * math.pi)
        return centre, radius, turned if d > 0 else turned - 2 * math.pi

    def tangent(self, at_end: bool) -> Point:
        """The way the loop runs, at the start or the end of this side."""
        if self.mid is None:
            return _unit2(self.end[0] - self.start[0], self.end[1] - self.start[1])
        (cx, cy), _, angle = self.arc
        x, y = self.end if at_end else self.start
        x, y = _unit2(x - cx, y - cy)
        return (-y, x) if angle > 0 else (y, -x)

    def at(self, part: float) -> tuple[Point, Point]:
        """The point that far along it (0 to 1), and the way it runs there."""
        if self.mid is None:
            (x0, y0), (x1, y1) = self.start, self.end
            return (x0 + (x1 - x0) * part, y0 + (y1 - y0) * part), self.tangent(False)
        centre, _, angle = self.arc
        tangent = self.tangent(False)
        return _turned(self.start, centre, angle * part), _turned(tangent, (0.0, 0.0), angle * part)

    def points(self, step: float) -> list[Point]:
        """From the start up to, but not, the end; an arc in steps of at most `step` radians."""
        if self.mid is None:
            return [self.start]
        centre, _, angle = self.arc
        n = max(2, math.ceil(abs(angle) / step - 1e-9))
        return [_turned(self.start, centre, angle * i / n) for i in range(n)]

    def reversed(self) -> Seg:
        return Seg(self.end, self.start, self.mid)


@dataclass(frozen=True)
class Circle:
    centre: Point
    d: float

    def points(self, step: float) -> list[Point]:
        n = math.ceil(2 * math.pi / step - 1e-9)
        return [_turned((self.centre[0] + self.d / 2, self.centre[1]), self.centre, 2 * math.pi * i / n) for i in range(n)]


Loop = Circle | tuple[Seg, ...]


@dataclass(frozen=True)
class Crossing:
    """Where a line crosses an outline: `t` along it, the outward normal there, and whether it is well inside a straight side."""

    t: float
    normal: Point
    flat: bool


def _unit2(x: float, y: float) -> Point:
    length = math.hypot(x, y)
    return x / length, y / length


def _turned(p: Point, about: Point, angle: float) -> Point:
    c, s, x, y = math.cos(angle), math.sin(angle), p[0] - about[0], p[1] - about[1]
    return about[0] + c * x - s * y, about[1] + s * x + c * y


@dataclass(frozen=True)
class Outline:
    loops: tuple[Loop, ...]
    origin: Point | None = None  # where the origin of the user's own sketch was

    # --- Sizes

    @cached_property
    def area_and_centroid(self) -> tuple[float, Point]:
        """By formula: a polygon, and the piece between each arc and its chord."""
        area = mx = my = 0.0
        for index, loop in enumerate(self.loops):
            a, x, y = _moments(loop)
            sign = -1 if index else 1
            area, mx, my = area + sign * a, mx + sign * x, my + sign * y
        return area, (mx / area, my / area)

    @property
    def area(self) -> float:
        return self.area_and_centroid[0]

    @property
    def centroid(self) -> Point:
        return self.area_and_centroid[1]

    @cached_property
    def box(self) -> tuple[float, float, float, float]:
        """x0, y0, x1, y1 of the outside."""
        return _box(self.loops[0])

    @property
    def width(self) -> float:
        return self.box[2] - self.box[0]

    @property
    def height(self) -> float:
        return self.box[3] - self.box[1]

    @cached_property
    def is_round(self) -> bool:
        """Looks the same however it is turned."""
        return all(isinstance(loop, Circle) and math.hypot(*loop.centre) < _TINY for loop in self.loops)

    @cached_property
    def is_convex(self) -> bool:
        """The outside: nothing of it stands out in front of one of its flats."""
        loop = self.loops[0]
        if isinstance(loop, Circle):
            return True
        turns = [side.arc[2] > 0 for side in loop if side.mid is not None]
        for side, after in _pairs(loop):
            a, b = side.tangent(True), after.tangent(False)
            turns.append(a[0] * b[1] - a[1] * b[0] > -_TINY)
        return all(turns)

    @cached_property
    def key(self) -> tuple:
        """The same for outlines that are the same."""
        return tuple(_loop_key(loop) for loop in self.loops)

    # --- Anchors

    def anchor(self, key: AnchorKey) -> Point:
        if key == "centroid":
            return self.centroid
        if key == "origin" and self.origin is not None:
            return self.origin
        if isinstance(key, bool) or not isinstance(key, int) or not 1 <= key <= 9:
            raise InvalidSection("unknown_anchor")
        x0, y0, x1, y1 = self.box
        row, column = divmod(key - 1, 3)
        return (x0, (x0 + x1) / 2, x1)[column], (y1, (y0 + y1) / 2, y0)[row]

    def anchors(self) -> dict[str, Point]:
        keys: list[AnchorKey] = [*range(1, 10), "centroid"]
        return {str(key): self.anchor(key) for key in keys + (["origin"] if self.origin is not None else [])}

    # --- Other outlines

    @cached_property
    def mirrored(self) -> Outline:
        """Left and right changed over."""
        flip = lambda p: (-p[0], p[1])
        loops = []
        for loop in self.loops:
            if isinstance(loop, Circle):
                loops.append(Circle(flip(loop.centre), loop.d))
            else:
                loops.append(tuple(Seg(flip(s.end), flip(s.start), flip(s.mid) if s.mid else None) for s in reversed(loop)))
        return Outline(tuple(loops), flip(self.origin) if self.origin is not None else None)

    @cached_property
    def filled(self) -> Outline:
        """The outside only: what a tube is cut around."""
        return self if len(self.loops) == 1 else Outline(self.loops[:1], self.origin)

    def grown(self, by: float) -> Outline:
        """The outside only, moved out by `by`; the box of that if it cannot be done (a shape that closes up on itself)."""
        if by <= _TINY:
            return self.filled
        try:
            return Outline((_grown(self.loops[0], by),))
        except InvalidSection:
            x0, y0, x1, y1 = self.box
            corners = [(x0 - by, y0 - by), (x1 + by, y0 - by), (x1 + by, y1 + by), (x0 - by, y1 + by)]
            return Outline((tuple(Seg(p, q) for p, q in zip(corners, corners[1:] + corners[:1])),))

    # --- For the joints: no kernel needed

    @cached_property
    def samples(self) -> np.ndarray:
        """Points all along the loops, corners and the furthest points of arcs among them."""
        return np.array([p for loop in self.loops for p in _dense(loop)])

    @cached_property
    def key_points(self) -> np.ndarray:
        """A few points of every side, a hair inside the material: the same ones however the outline is laid on itself. (Not on the edge: there
        a cut that runs flush with a side would be hit or missed by chance.)"""
        points = []
        for index, loop in enumerate(self.loops):
            if isinstance(loop, Circle):
                r = loop.d / 2 + (-_INSIDE if index == 0 else _INSIDE)
                points += [_turned((loop.centre[0] + r, loop.centre[1]), loop.centre, math.pi / 12 * k) for k in range(24)]
                continue
            for side in loop:
                for part in (1 / 16, 1 / 4, 1 / 2, 3 / 4, 15 / 16):
                    (x, y), (tx, ty) = side.at(part)
                    inwards = _INSIDE if index == 0 else -_INSIDE
                    points.append((x - ty * inwards, y + tx * inwards))
        return np.array(points)

    def support(self, x: float, y: float) -> float:
        """How far the outside reaches along (x, y), which need not be a unit vector."""
        loop, length = self.loops[0], math.hypot(x, y)
        if isinstance(loop, Circle):
            return loop.centre[0] * x + loop.centre[1] * y + loop.d / 2 * length
        best = max(side.start[0] * x + side.start[1] * y for side in loop)
        for side in loop:
            if side.mid is not None and length > 0:
                (cx, cy), r, angle = side.arc
                turned = math.atan2(y, x) - math.atan2(side.start[1] - cy, side.start[0] - cx)
                if (turned if angle > 0 else -turned) % (2 * math.pi) <= abs(angle):
                    best = max(best, cx * x + cy * y + r * length)
        return best

    @cached_property
    def eight_sides(self) -> np.ndarray:
        """Rows (nx, ny, reach): the outside is within all of these half planes."""
        ways = [(math.cos(k * math.pi / 4), math.sin(k * math.pi / 4)) for k in range(8)]
        return np.array([(x, y, self.support(x, y)) for x, y in ways])

    def first_hits(self, points: np.ndarray, way: Point) -> np.ndarray:
        """For lines through `points` (n, 2) along the unit vector `way`: how far along each the outside begins, or nan if it is missed."""
        found = np.full(len(points), np.inf)
        wx, wy = way
        for loop in self.loops[:1]:
            for side in [None] if isinstance(loop, Circle) else loop:
                if side is not None and side.mid is None:
                    ux, uy = side.tangent(False)
                    across = wx * uy - wy * ux
                    if abs(across) < 1e-9:
                        continue
                    x, y = side.start[0] - points[:, 0], side.start[1] - points[:, 1]
                    t, along = (x * uy - y * ux) / across, (x * wy - y * wx) / across
                    ok = (along >= -_TINY) & (along <= math.dist(side.start, side.end) + _TINY)
                    found = np.where(ok, np.minimum(found, t), found)
                    continue
                (cx, cy), r = (loop.centre, loop.d / 2) if side is None else side.arc[:2]
                x, y = cx - points[:, 0], cy - points[:, 1]
                middle, off = x * wx + y * wy, x * wy - y * wx
                half = np.sqrt(np.maximum(r * r - off * off, 0))
                for t in (middle - half, middle + half):
                    ok = np.abs(off) <= r
                    if side is not None:
                        angle = side.arc[2]
                        begin = math.atan2(side.start[1] - cy, side.start[0] - cx)
                        turned = np.arctan2(t * wy - y, t * wx - x) - begin
                        turned = np.mod(turned if angle > 0 else -turned, 2 * math.pi)
                        ok &= (turned <= abs(angle) + 1e-9) | (turned >= 2 * math.pi - 1e-9)
                    found = np.where(ok, np.minimum(found, t), found)
        return np.where(np.isinf(found), np.nan, found)

    @cached_property
    def polygons(self) -> list[np.ndarray]:
        return [np.array(_flat_points(loop, math.radians(7.5))) for loop in self.loops]

    def holds(self, points: np.ndarray) -> np.ndarray:
        """Which of the points (n, 2) are in the material."""
        inside = np.zeros(len(points), dtype=bool)
        for polygon in self.polygons:
            inside ^= inside_polygon(polygon, points)
        return inside

    def meets(self, area: np.ndarray) -> bool:
        """Whether a convex polygon (n, 2) covers any of the material."""
        if len(area) < 3:
            return False
        if self.holds(area).any():
            return True
        a, b = area, np.roll(area, -1, axis=0)
        for polygon in self.polygons:
            c, d = polygon, np.roll(polygon, -1, axis=0)
            side = lambda p, q, r: (q[..., 0] - p[..., 0]) * (r[..., 1] - p[..., 1]) - (q[..., 1] - p[..., 1]) * (r[..., 0] - p[..., 0])
            a1, b1 = a[:, None], b[:, None]
            crossing = (side(a1, b1, c) * side(a1, b1, d) < 0) & (side(c, d, a1) * side(c, d, b1) < 0)
            if crossing.any():
                return True
        return bool(inside_polygon(area, self.polygons[0]).any())  # all of it, or a corner on its edge

    def crossings(self, start: Point, way: Point) -> list[Crossing]:
        """Where the line through `start` along `way` crosses the outside, in order."""
        found = []
        loop = self.loops[0]
        if isinstance(loop, Circle):
            for t in _line_circle(start, way, loop.centre, loop.d / 2, _TOUCH):
                x, y = start[0] + t * way[0] - loop.centre[0], start[1] + t * way[1] - loop.centre[1]
                found.append(Crossing(t, _unit2(x, y), False))
            return found
        for side in loop:
            found += _cross_arc(side, start, way) if side.mid is not None else _cross_line(side, start, way)
        return sorted(found, key=lambda crossing: crossing.t)

    @cached_property
    def symmetries(self) -> list[tuple[np.ndarray, np.ndarray]]:
        """Every way the outline can be laid on itself, as (matrix, shift); determinant -1 for a mirror image. For a round one: as it is, and
        mirrored; it can also be turned by any angle."""
        flip = np.diag([-1.0, 1.0])
        if self.is_round:
            return [(np.eye(2), np.zeros(2)), (flip, np.zeros(2))]
        c = np.array(self.centroid)
        found = []
        for mirrored in (False, True):
            for degrees in range(0, 360, 15):
                a = math.radians(degrees)
                matrix = np.array([[math.cos(a), -math.sin(a)], [math.sin(a), math.cos(a)]]) @ (flip if mirrored else np.eye(2))
                if _same_loops(self, matrix, c - matrix @ c, self):
                    found.append((matrix, c - matrix @ c))
        return found

    # --- For the kernel and for JSON

    def face(self) -> TopoDS_Face:
        """In the plane z = 0, facing +z."""
        made = BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), _wire(self.loops[0]))
        for hole in self.loops[1:]:
            made.Add(topods.Wire(_wire(hole).Reversed()))
        return made.Face()

    def as_loops(self) -> list[list[dict]]:
        return [_loop_to_json(loop) for loop in self.loops]


# --- Making one ----------------------------------------------------------------------------------------------------------------------------


def outline(shape: str, dims: Mapping[str, float], own_outline: Mapping | None = None) -> Outline:
    """The outline of a section as it is written under "Agreed" in docs/fabrications-worker-briefs.md."""
    if shape == "own":
        return _own(own_outline)
    if shape not in DIMS:
        raise InvalidSection("unknown_shape")
    values = []
    for name in DIMS[shape]:
        value = dims.get(name)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
            raise InvalidSection("missing_size")
        if value < 0 or (value == 0 and name not in _MAY_BE_ZERO):
            raise InvalidSection("size_not_positive")
        values.append(float(value))
    return _from_sizes(shape, tuple(values))


@lru_cache(maxsize=512)
def _from_sizes(shape: str, values: tuple[float, ...]) -> Outline:
    sizes = dict(zip(DIMS[shape], values))
    loops = tuple(loop if isinstance(loop, Circle) else _rounded(loop) for loop in _CORNERS[shape](**sizes))
    made = Outline(loops)
    _check_holes(made, "wall_too_thick")
    return made


def describe(shape: str, dims: Mapping[str, float], own_outline: Mapping | None = None) -> dict:
    """The answer of `POST /document/sections/outline`."""
    made = outline(shape, dims, own_outline)
    return {
        "loops": made.as_loops(),
        "area_mm2": made.area,
        "centroid": list(made.centroid),
        "kg_m_steel": made.area * STEEL_G_CM3 / 1000,
        "anchors": {key: list(point) for key, point in made.anchors().items()},
    }


Corner = tuple[float, float, float]  # x, y and the radius it is rounded by


def _rect(b: float, h: float, r: float) -> list[Corner]:
    return [(-b / 2, -h / 2, r), (b / 2, -h / 2, r), (b / 2, h / 2, r), (-b / 2, h / 2, r)]


def _tube_rect(h, b, t, ro, ri):
    if 2 * t >= min(h, b):
        raise InvalidSection("wall_too_thick")
    return [_rect(b, h, ro), _rect(b - 2 * t, h - 2 * t, ri)]


def _tube_round(d, t):
    if 2 * t >= d:
        raise InvalidSection("wall_too_thick")
    return [Circle((0.0, 0.0), d), Circle((0.0, 0.0), d - 2 * t)]


def _angle(h, b, t, r1, r2):
    if t >= min(h, b):
        raise InvalidSection("wall_too_thick")
    x, y = -b / 2, -h / 2
    return [[(x, y, 0), (x + b, y, 0), (x + b, y + t, r2), (x + t, y + t, r1), (x + t, y + h, r2), (x, y + h, 0)]]


def _channel(h, b, tw, tf, r1, r2, slope):
    x, y = b / 2, h / 2
    toe, root = y - tf + slope * b / 2, y - tf - slope * (b / 2 - tw)
    if tw >= b or root <= 0 or toe >= y:
        raise InvalidSection("wall_too_thick")
    upper = [(x, y, 0), (x, toe, r2), (-x + tw, root, r1)]
    return [[(-x, -y, 0), *((p, -q, r) for p, q, r in upper), *reversed(upper), (-x, y, 0)]]


def _beam(h, b, tw, tf, r, slope):
    x, y, w = b / 2, h / 2, tw / 2
    toe, root = y - tf + slope * b / 4, y - tf - slope * (b / 4 - w)
    if tw >= b or root <= 0 or toe >= y:
        raise InvalidSection("wall_too_thick")
    right = [(x, -y, 0), (x, -toe, 0), (w, -root, r), (w, root, r), (x, toe, 0), (x, y, 0)]
    return [right + [(-p, q, k) for p, q, k in reversed(right)]]


def _tee(h, b, tw, tf, r):
    if tw >= b or tf >= h:
        raise InvalidSection("wall_too_thick")
    x, y, w = b / 2, h / 2, tw / 2
    right = [(w, -y, 0), (w, y - tf, r), (x, y - tf, 0), (x, y, 0)]
    return [right + [(-p, q, k) for p, q, k in reversed(right)]]


_CORNERS = {
    "tube_rect": _tube_rect,
    "tube_round": _tube_round,
    "angle": _angle,
    "channel": _channel,
    "beam": _beam,
    "tee": _tee,
    "bar_round": lambda d: [Circle((0.0, 0.0), d)],
    "bar_rect": lambda h, b: [_rect(b, h, 0)],
}


def _rounded(corners: Sequence[Corner]) -> tuple[Seg, ...]:
    """Straight sides between corners, each with an arc of its radius."""
    n = len(corners)
    cut: list[tuple[Point, Point | None, Point, float]] = []  # where the arc of each corner starts, its middle, its end; what it takes off
    for i, (x, y, r) in enumerate(corners):
        if r <= _TINY:
            cut.append(((x, y), None, (x, y), 0.0))
            continue
        a, b = (_unit2(p[0] - x, p[1] - y) for p in (corners[i - 1], corners[(i + 1) % n]))
        half = math.acos(max(-1.0, min(1.0, a[0] * b[0] + a[1] * b[1]))) / 2
        t, out = r / math.tan(half), r / math.sin(half) - r
        m = _unit2(a[0] + b[0], a[1] + b[1])
        cut.append(((x + a[0] * t, y + a[1] * t), (x + m[0] * out, y + m[1] * out), (x + b[0] * t, y + b[1] * t), t))
    sides = []
    for i, (start, mid, end, off) in enumerate(cut):
        if mid is not None:
            sides.append(Seg(start, end, mid))
        after = cut[(i + 1) % n]
        length = math.dist(corners[i][:2], corners[(i + 1) % n][:2])
        if off + after[3] > length + _TINY:
            raise InvalidSection("radius_too_large")
        if math.dist(end, after[0]) > _TINY:
            sides.append(Seg(end, after[0]))
    return tuple(sides)


def _own(given: Mapping | None) -> Outline:
    """A section the user drew, from its `loops` and `origin`. The same ones give the same Outline, so that what is worked out from it (which
    ways it can be laid on itself, say) is worked out once."""

    def pair(p) -> Point:
        found = float(p[0]), float(p[1])
        if not all(abs(c) <= _FARTHEST for c in found):  # a NaN fails the comparison
            raise InvalidSection("no_outline")
        return found

    def side(s) -> tuple:
        return pair(s["start"]), pair(s["end"]), pair(s["mid"]) if s.get("mid") is not None else None

    try:
        if given is None or len(given["loops"]) > _MOST_LOOPS:
            raise InvalidSection("no_outline" if given is None else "too_complex")
        if sum(len(loop) for loop in given["loops"]) > _MOST_SIDES:
            raise InvalidSection("too_complex")
        loops = tuple(tuple(side(s) for s in loop) for loop in given["loops"])
        origin = given.get("origin")
        origin = (0.0, 0.0) if origin is None else pair(origin)
    except InvalidSection:
        raise
    except (AttributeError, IndexError, KeyError, TypeError, ValueError, OverflowError) as exc:
        raise InvalidSection("no_outline") from exc
    return _from_loops(loops, origin)


@lru_cache(maxsize=64)
def _from_loops(given: tuple, origin: Point) -> Outline:
    try:
        loops = [_loop_from_json([{"start": start, "end": end, "mid": mid} for start, end, mid in loop]) for loop in given]
        loops.sort(key=lambda loop: -_moments(loop)[0])
        x0, y0, x1, y1 = _box(loops[0])
    except InvalidSection:
        raise
    except (IndexError, ValueError, ZeroDivisionError) as exc:
        raise InvalidSection("no_outline") from exc
    move = lambda p: (p[0] - (x0 + x1) / 2, p[1] - (y0 + y1) / 2)
    moved = Outline(
        tuple(
            Circle(move(loop.centre), loop.d)
            if isinstance(loop, Circle)
            else tuple(Seg(move(s.start), move(s.end), move(s.mid) if s.mid else None) for s in loop)
            for loop in loops
        ),
        move(origin),
    )
    _check_holes(moved, "hole_outside")
    if not BRepCheck_Analyzer(moved.face()).IsValid():
        raise InvalidSection("crosses_itself")
    return moved


def _check_holes(made: Outline, reason: str) -> None:
    """Every hole inside the outside, and outside every other hole."""
    for i, hole in enumerate(made.polygons[1:], 1):
        for j, other in enumerate(made.polygons):
            if i != j and bool(inside_polygon(other, hole).all()) != (j == 0):
                raise InvalidSection(reason)


# --- Loops ---------------------------------------------------------------------------------------------------------------------------------


def _pairs(loop: tuple[Seg, ...]) -> Iterator[tuple[Seg, Seg]]:
    return zip(loop, loop[1:] + loop[:1])


def _flat_points(loop: Loop, step: float) -> list[Point]:
    return loop.points(step) if isinstance(loop, Circle) else [p for side in loop for p in side.points(step)]


def _dense(loop: Loop) -> list[Point]:
    """Points along a loop, straight sides too, and the furthest of each arc along x and y."""
    if isinstance(loop, Circle):
        return loop.points(math.radians(5))
    points = []
    for side in loop:
        if side.mid is None:
            (x0, y0), (x1, y1) = side.start, side.end
            n = min(64, max(12, math.ceil(math.dist(side.start, side.end) / 2)))
            points += [(x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n) for i in range(n)]
        else:
            points += side.points(math.radians(7.5)) + _arc_extremes(side)
    return points


def _arc_extremes(side: Seg) -> list[Point]:
    (cx, cy), r, angle = side.arc
    begin = math.atan2(side.start[1] - cy, side.start[0] - cx)
    low, high = sorted((begin, begin + angle))
    quarter = math.pi / 2
    return [
        (cx + r * math.cos(k * quarter), cy + r * math.sin(k * quarter))
        for k in range(math.ceil(low / quarter), math.floor(high / quarter) + 1)
    ]


def _box(loop: Loop) -> tuple[float, float, float, float]:
    if isinstance(loop, Circle):
        (x, y), r = loop.centre, loop.d / 2
        return x - r, y - r, x + r, y + r
    points = [p for side in loop for p in [side.start, *(_arc_extremes(side) if side.mid is not None else [])]]
    xs, ys = [p[0] for p in points], [p[1] for p in points]
    return min(xs), min(ys), max(xs), max(ys)


def _moments(loop: Loop) -> tuple[float, float, float]:
    """Area, and area times the place of the centroid."""
    if isinstance(loop, Circle):
        a = math.pi * loop.d**2 / 4
        return a, a * loop.centre[0], a * loop.centre[1]
    area = mx = my = 0.0
    for side in loop:
        (x0, y0), (x1, y1) = side.start, side.end
        k = x0 * y1 - x1 * y0
        area, mx, my = area + k / 2, mx + k * (x0 + x1) / 6, my + k * (y0 + y1) / 6
        if side.mid is not None:
            (cx, cy), r, angle = side.arc
            a = r * r / 2 * (angle - math.sin(angle))
            u = _unit2(side.mid[0] - cx, side.mid[1] - cy)
            out = 4 * r * math.sin(abs(angle) / 2) ** 3 / (3 * (abs(angle) - math.sin(abs(angle))))
            area, mx, my = area + a, mx + a * (cx + u[0] * out), my + a * (cy + u[1] * out)
    return area, mx, my


def inside_polygon(polygon: np.ndarray, points: np.ndarray) -> np.ndarray:
    x, y = points[:, 0, None], points[:, 1, None]
    x0, y0 = polygon[:, 0], polygon[:, 1]
    x1, y1 = np.roll(x0, -1), np.roll(y0, -1)
    spans = (y0 > y) != (y1 > y)
    with np.errstate(divide="ignore", invalid="ignore"):
        at = x0 + (y - y0) * (x1 - x0) / (y1 - y0)
    return (np.count_nonzero(spans & (x < at), axis=1) % 2).astype(bool)


def _round2(p: Point) -> Point:
    return round(p[0], 4) + 0.0, round(p[1], 4) + 0.0


def _loop_key(loop: Loop) -> tuple:
    if isinstance(loop, Circle):
        return "o", _round2(loop.centre), round(loop.d, 4)
    return tuple(sorted((_round2(s.start), _round2(s.end), _round2(s.mid) if s.mid else ()) for s in loop))


def _marks(loop: Loop) -> tuple[np.ndarray, np.ndarray]:
    """Points that say where a loop is, and for each what it is: a circle (its diameter), a corner, or the middle of an arc or a side."""
    if isinstance(loop, Circle):
        return np.array([loop.centre]), np.array([loop.d + 10.0])
    points, kinds = [], []
    for side in loop:
        middle = side.mid or ((side.start[0] + side.end[0]) / 2, (side.start[1] + side.end[1]) / 2)
        points += [side.start, middle]
        kinds += [0.0, 1.0 if side.mid is None else 2.0]
    return np.array(points), np.array(kinds)


def _same_loops(one: Outline, matrix: np.ndarray, shift: np.ndarray, other: Outline, within: float = 1e-4) -> bool:
    """Whether `one`, moved, falls on `other`."""
    if len(one.loops) != len(other.loops):
        return False
    left = [_marks(loop) for loop in other.loops]
    for loop in one.loops:
        points, kinds = _marks(loop)
        points = points @ matrix.T + shift
        for index, (others, other_kinds) in enumerate(left):
            if len(others) != len(points):
                continue
            far = np.abs(points[:, None, :] - others[None, :, :]).max(axis=2) + 1e6 * (np.abs(kinds[:, None] - other_kinds) > within)
            if (far.min(axis=0) <= within).all() and (far.min(axis=1) <= within).all():
                del left[index]
                break
        else:
            return False
    return True


def falls_on(one: Outline, matrix: np.ndarray, shift: np.ndarray, other: Outline, within: float) -> bool:
    """Whether `one`, moved by `matrix` and `shift`, falls on `other` within `within` mm."""
    return _same_loops(one, matrix, shift, other, within)


# --- Growing -------------------------------------------------------------------------------------------------------------------------------


def _grown(loop: Loop, by: float) -> Loop:
    """Moved out: arcs keep their centres, corners between straight sides stay sharp. An inner arc smaller than `by` closes up, and with it the
    groove it is the bottom of."""
    if isinstance(loop, Circle):
        return Circle(loop.centre, loop.d + 2 * by)
    sides = [side for side in loop if side.mid is None or side.arc[2] > 0 or side.arc[1] > by + _TINY]
    moved = [_moved_out(side, by) for side in sides]
    n = len(moved)
    corners: list[tuple[Point, Point, Point | None]] = []  # between a side and the next: where the first ends, the next starts, an arc's middle
    for i, side in enumerate(moved):
        after, corner = moved[(i + 1) % n], sides[i].end
        if math.dist(side.end, after.start) < 1e-6:
            corners.append((side.end, side.end, None))
            continue
        a, b = side.tangent(True), after.tangent(False)
        if side.mid is None and after.mid is None:
            across = a[0] * b[1] - a[1] * b[0]
            x, y = after.start[0] - side.start[0], after.start[1] - side.start[1]
            if abs(across) < 1e-9:
                if a[0] * b[0] + a[1] * b[1] < 0 and n > 4:  # the two walls of a groove that has closed up
                    return _grown(tuple(s for k, s in enumerate(sides) if k not in (i, (i + 1) % n)), by)
                if abs(x * a[1] - y * a[0]) > _TINY:
                    raise InvalidSection("crosses_itself")
                corners.append((side.end, side.end, None))  # one side, that the groove had cut in two
                continue
            t = (x * b[1] - y * b[0]) / across
            meet = (side.start[0] + a[0] * t, side.start[1] + a[1] * t)
            corners.append((meet, meet, None))
        elif a[0] * b[1] - a[1] * b[0] > 0:  # a corner that points out, with an arc beside it: rounded, `by` away from it everywhere
            m = _unit2(a[1] + b[1], -a[0] - b[0])
            corners.append((side.end, after.start, (corner[0] + m[0] * by, corner[1] + m[1] * by)))
        else:
            meet = _meet(side, after, corner)
            corners.append((meet, meet, None))
    out: list[Seg] = []
    for i, side in enumerate(moved):
        start, (end, following, middle) = corners[i - 1][1], corners[i]
        if side.mid is None and math.dist(start, end) > _TINY:
            (ax, ay), (bx, by_) = side.tangent(False), _unit2(end[0] - start[0], end[1] - start[1])
            if ax * bx + ay * by_ < 0:  # the narrow bottom of a groove: its walls have passed each other
                raise InvalidSection("crosses_itself")
        out.append(_trimmed(side, start, end))
        if middle is not None:
            out.append(Seg(end, following, middle))
    return tuple(side for side in out if math.dist(side.start, side.end) > _TINY)


def _moved_out(side: Seg, by: float) -> Seg:
    if side.mid is None:
        x, y = side.tangent(False)
        move = lambda p: (p[0] + y * by, p[1] - x * by)
        return Seg(move(side.start), move(side.end))
    (cx, cy), r, angle = side.arc
    k = (r + (by if angle > 0 else -by)) / r
    move = lambda p: (cx + (p[0] - cx) * k, cy + (p[1] - cy) * k)
    return Seg(move(side.start), move(side.end), move(side.mid))


def _trimmed(side: Seg, start: Point, end: Point) -> Seg:
    if side.mid is None or (math.dist(start, side.start) < _TINY and math.dist(end, side.end) < _TINY):
        return Seg(start, end, side.mid)
    centre, _, angle = side.arc
    begin, finish = (math.atan2(p[1] - centre[1], p[0] - centre[0]) for p in (start, end))
    turned = (finish - begin) % (2 * math.pi) - (0 if angle > 0 else 2 * math.pi)
    return Seg(start, end, _turned(start, centre, turned / 2))


def _meet(side: Seg, after: Seg, near: Point) -> Point:
    """Where two moved sides cross, one of them an arc: the place nearest the corner they had."""
    if side.mid is None:
        side, after = after, side
    centre, r, _ = side.arc
    if after.mid is None:
        x, y = after.tangent(False)
        found = [(after.start[0] + t * x, after.start[1] + t * y) for t in _line_circle(after.start, (x, y), centre, r)]
    else:
        other, r2, _ = after.arc
        d = math.dist(centre, other)
        along = (d * d + r * r - r2 * r2) / (2 * d) if d > _TINY else 0.0
        if d <= _TINY or abs(along) > r:
            raise InvalidSection("crosses_itself")
        ux, uy = (other[0] - centre[0]) / d, (other[1] - centre[1]) / d
        off = math.sqrt(r * r - along * along)
        found = [(centre[0] + ux * along - uy * k, centre[1] + uy * along + ux * k) for k in (off, -off)]
    if not found:
        raise InvalidSection("crosses_itself")
    return min(found, key=lambda p: math.dist(p, near))


# --- A line across a loop ------------------------------------------------------------------------------------------------------------------


def _line_circle(start: Point, way: Point, centre: Point, r: float, least: float = 0.0) -> list[float]:
    """`way` is a unit vector. `least`: how deep it must go in to count."""
    x, y = centre[0] - start[0], centre[1] - start[1]
    middle, off = x * way[0] + y * way[1], x * way[1] - y * way[0]
    if abs(off) >= r - least:
        return []
    half = math.sqrt(r * r - off * off)
    return [middle - half, middle + half]


def _cross_line(side: Seg, start: Point, way: Point) -> list[Crossing]:
    ux, uy = side.tangent(False)
    across = way[0] * uy - way[1] * ux
    if abs(across) < 1e-9:
        return []
    x, y = side.start[0] - start[0], side.start[1] - start[1]
    t, along = (x * uy - y * ux) / across, (x * way[1] - y * way[0]) / across
    length = math.dist(side.start, side.end)
    if not -_TINY <= along <= length + _TINY:
        return []
    return [Crossing(t, (uy, -ux), 0.01 < along < length - 0.01)]


def _cross_arc(side: Seg, start: Point, way: Point) -> list[Crossing]:
    (cx, cy), r, angle = side.arc
    begin = math.atan2(side.start[1] - cy, side.start[0] - cx)
    found = []
    for t in _line_circle(start, way, (cx, cy), r, _TOUCH):
        x, y = start[0] + t * way[0] - cx, start[1] + t * way[1] - cy
        turned = (math.atan2(y, x) - begin) * (1 if angle > 0 else -1) % (2 * math.pi)
        if turned <= abs(angle) + 1e-9 or turned >= 2 * math.pi - 1e-9:
            sign = 1 if angle > 0 else -1
            found.append(Crossing(t, _unit2(x * sign, y * sign), False))
    return found


# --- The kernel, and JSON ------------------------------------------------------------------------------------------------------------------


def _wire(loop: Loop) -> TopoDS_Wire:
    at = lambda p: gp_Pnt(p[0], p[1], 0)
    if isinstance(loop, Circle):
        circle = gp_Circ(gp_Ax2(at(loop.centre), gp_Dir(0, 0, 1), gp_Dir(1, 0, 0)), loop.d / 2)
        return BRepBuilderAPI_MakeWire(BRepBuilderAPI_MakeEdge(circle).Edge()).Wire()
    made = BRepBuilderAPI_MakeWire()
    for side in loop:
        if side.mid is None:
            made.Add(BRepBuilderAPI_MakeEdge(at(side.start), at(side.end)).Edge())
        else:
            made.Add(BRepBuilderAPI_MakeEdge(GC_MakeArcOfCircle(at(side.start), at(side.mid), at(side.end)).Value()).Edge())
    if not made.IsDone():
        raise InvalidSection("not_closed")
    return made.Wire()


def _loop_to_json(loop: Loop) -> list[dict]:
    if isinstance(loop, Circle):
        (x, y), r = loop.centre, loop.d / 2
        right, top, left, bottom = (x + r, y), (x, y + r), (x - r, y), (x, y - r)
        loop = (Seg(right, left, top), Seg(left, right, bottom))
    return [{"start": list(s.start), "end": list(s.end), "mid": list(s.mid) if s.mid is not None else None} for s in loop]


def _loop_from_json(sides: Iterable[Mapping]) -> Loop:
    """Any point of an arc will do for `mid`. The sides follow each other, in either direction round."""
    read = lambda p: (float(p[0]), float(p[1]))
    loop = tuple(Seg(read(s["start"]), read(s["end"]), read(s["mid"]) if s.get("mid") is not None else None) for s in sides)
    if not loop or not all(math.isfinite(c) for s in loop for p in (s.start, s.end, s.mid or s.start) for c in p):
        raise InvalidSection("no_outline")
    if any(math.dist(side.end, after.start) > _JOINED for side, after in _pairs(loop)):
        raise InvalidSection("not_closed")
    # The ends are put exactly on each other, and the middles of arcs in the middle.
    loop = tuple(_trimmed(Seg(side.start, side.end, side.mid), side.start, after.start) for side, after in _pairs(loop))
    loop = tuple(side if side.mid is None else _with_middle(side) for side in loop if math.dist(side.start, side.end) > _TINY)
    if all(side.mid is not None for side in loop) and loop:
        (cx, cy), r, _ = loop[0].arc
        same = all(math.dist(side.arc[0], (cx, cy)) < 1e-4 and abs(side.arc[1] - r) < 1e-4 for side in loop)
        if same and abs(abs(sum(side.arc[2] for side in loop)) - 2 * math.pi) < 1e-3:
            return Circle((cx, cy), 2 * r)
    if len(loop) < 2:
        raise InvalidSection("no_outline")
    area = _moments(loop)[0]
    if abs(area) < _TINY:
        raise InvalidSection("no_outline")
    return loop if area > 0 else tuple(side.reversed() for side in reversed(loop))


def _with_middle(side: Seg) -> Seg:
    centre, _, angle = side.arc
    return Seg(side.start, side.end, _turned(side.start, centre, angle / 2))
