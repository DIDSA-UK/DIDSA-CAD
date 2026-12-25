"""The py-slvs form of a 3D sketch: its shared coordinates as one parameter each, and an equation for what they do not already say.

Two rules stop py-slvs calling a right answer over-defined (docs/fabrications-investigation.md, 3.2): positions come in units of the
sketch's own size, and a relation whose points all share a coordinate is written in that plane (`wrkpln`), where it is one equation
and not two. `solver` checks every answer with its own equations, whatever the result code says."""

from __future__ import annotations

import math

from py_slvs import slvs

from app.sketch3d.equations import UNIT, Positions, outward, tidy_direction
from app.sketch3d.models import AXES, Item, Size3D, Vec, add, times
from app.sketch3d.shared import Coordinate, Shared
from app.sketch3d.validate import SLOPE_PLANES

_FIXED, _FREE = 1, 2


def _normal_quaternion(n: Vec) -> tuple[float, float, float, float]:
    """The rotation that takes Z to `n`, as py-slvs wants a workplane's normal."""
    if n[2] < -0.999999:
        return (0.0, 1.0, 0.0, 0.0)
    w, x, y = 1 + n[2], -n[1], n[0]
    size = math.sqrt(w * w + x * x + y * y)
    return (w / size, x / size, y / size, 0.0)


class SlvsSystem:
    def __init__(self, shared: Shared, at: Positions):
        self.shared, self.at = shared, at
        self.system = slvs.System()
        self._params: dict[Coordinate, int] = {}
        self._points: dict[str, int] = {}
        self._lines: dict[tuple[str, str], int] = {}
        self._planes: dict[object, int] = {}
        self._axes: dict[int, int] = {}

    def solve(self) -> int:
        """py-slvs's result code: 0 solved, 5 "redundant", others not solved. `values` has the positions either way."""
        return self.system.solve(group=_FREE, reportFailed=False)

    def values(self) -> dict[Coordinate, float]:
        return {root: self.system.getParam(handle).val for root, handle in self._params.items() if root not in self.shared.fixed}

    # The pieces.

    def _param(self, point_id: str, k: int) -> int:
        root = self.shared.root(point_id, k)
        if root not in self._params:
            self._params[root] = self.system.addParamV(self.at[point_id][k], group=_FIXED if root in self.shared.fixed else _FREE)
        return self._params[root]

    def _group(self, *point_ids: str) -> int:
        return _FIXED if all(self.shared.is_fixed(p, k) for p in point_ids for k in range(3)) else _FREE

    def _point(self, point_id: str) -> int:
        if point_id not in self._points:
            params = [self._param(point_id, k) for k in range(3)]
            self._points[point_id] = self.system.addPoint3d(*params, group=self._group(point_id))
        return self._points[point_id]

    def _line(self, a: str, b: str) -> int:
        if (a, b) not in self._lines:
            self._lines[a, b] = self.system.addLineSegment(self._point(a), self._point(b), group=self._group(a, b))
        return self._lines[a, b]

    def _fixed_line(self, point: Vec, direction: Vec) -> int:
        ends = [self.system.addPoint3dV(*p, group=_FIXED) for p in (point, add(point, direction))]
        return self.system.addLineSegment(*ends, group=_FIXED)

    def _axis(self, k: int) -> int:
        if k not in self._axes:
            self._axes[k] = self._fixed_line((0.0, 0.0, 0.0), UNIT[k])
        return self._axes[k]

    def _plane(self, point: Vec, normal: Vec) -> int:
        if (point, normal) not in self._planes:
            origin = self.system.addPoint3dV(*point, group=_FIXED)
            turned = self.system.addNormal3dV(*_normal_quaternion(normal), group=_FIXED)
            self._planes[point, normal] = self.system.addWorkplane(origin, turned, group=_FIXED)
        return self._planes[point, normal]

    def _flat(self, *point_ids: str) -> int:
        """The workplane these points are all in, when they share a coordinate; 0 (free in space) when they do not."""
        level = self.shared.level_axes(*point_ids)
        return self._plane((0.0, 0.0, 0.0), UNIT[level[0]]) if level else 0

    def _halfway(self, middle: str, one: str, other: str, k: int) -> None:
        """middle[k] halfway between the two others, and nothing about their other coordinates."""
        zero = self.system.addParamV(0.0, group=_FIXED)
        ends = []
        for point_id in (one, middle, other):
            params = [self._param(point_id, k) if axis == k else zero for axis in range(3)]
            ends.append(self.system.addPoint3d(*params, group=_FREE))
        first, second = (self.system.addLineSegment(ends[i], ends[i + 1], group=_FREE) for i in range(2))
        self.system.addEqualLength(first, second, group=_FREE)

    # The items.

    def add_item(self, item: Item, lines: dict, where, side, scale: float) -> None:
        s, g = self.system, {"group": _FREE}
        kind, points = item.kind, item.points
        ends = [(lines[line_id].a, lines[line_id].b) for line_id in item.lines]
        if isinstance(item, Size3D):
            value = item.value / scale
            if kind == "length":
                s.addPointsDistance(value, self._point(ends[0][0]), self._point(ends[0][1]), **g)
            elif kind == "along":
                axis = self._axis(AXES.index(item.axis))
                s.addPointsProjectDistance(-side * value, self._point(points[0]), self._point(points[1]), axis, **g)
            elif kind == "slope":
                h, v = SLOPE_PLANES[item.plane]
                angle = math.radians(item.value)
                square_to_it = add(times(UNIT[h], -side[0] * math.sin(angle)), times(UNIT[v], side[1] * math.cos(angle)))
                plane = self._plane((0.0, 0.0, 0.0), UNIT[3 - h - v])
                s.addPerpendicular(self._line(*ends[0]), self._fixed_line((0.0, 0.0, 0.0), square_to_it), wrkpln=plane, **g)
            elif kind == "angle":
                one, other = outward(lines[item.lines[0]], lines[item.lines[1]])
                s.addAngle(item.value, False, self._line(*one), self._line(*other), **g)
            elif kind == "to_line":
                s.addPointLineDistance(value, self._point(points[0]), self._line(*ends[0]), **g)
            elif kind == "to_plane":
                n = tidy_direction(where.normal)
                s.addPointPlaneDistance(value, self._point(points[0]), self._plane(where.point, times(n, side)), **g)
        elif kind == "mirror":
            self._halfway(points[2], points[0], points[1], AXES.index(item.axes))
        elif kind == "on_line":
            s.addPointOnLine(self._point(points[0]), self._line(*ends[0]), wrkpln=self._flat(points[0], *ends[0]), **g)
        elif kind == "middle":
            trio = (points[0], *(ends[0] if ends else points[1:]))
            level = self.shared.level_axes(*trio)
            if len(level) == 2:
                self._halfway(*trio, ({0, 1, 2} - set(level)).pop())
            elif len(level) < 2:
                s.addMidPoint(self._point(trio[0]), self._line(*trio[1:]), wrkpln=self._flat(*trio), **g)
        elif kind == "parallel":
            s.addParallel(self._line(*ends[0]), self._line(*ends[1]), wrkpln=self._flat(*ends[0], *ends[1]), **g)
        elif kind == "in_line":
            for point_id in ends[1]:
                if point_id not in ends[0]:
                    s.addPointOnLine(self._point(point_id), self._line(*ends[0]), wrkpln=self._flat(point_id, *ends[0]), **g)
        elif kind == "square":
            s.addPerpendicular(self._line(*ends[0]), self._line(*ends[1]), **g)
        elif kind == "equal":
            for one, other in zip(ends, ends[1:]):
                s.addEqualLength(self._line(*one), self._line(*other), **g)
        elif kind == "in_plane":
            for point_id in points:
                s.addPointInPlane(self._point(point_id), self._plane(where.point, tidy_direction(where.normal)), **g)
        elif kind == "beside":
            s.addPerpendicular(self._line(*ends[0]), self._fixed_line((0.0, 0.0, 0.0), tidy_direction(where.normal)), **g)
        elif kind == "square_to":
            normal = tidy_direction(where.normal)
            s.addParallel(self._line(*ends[0]), self._fixed_line((0.0, 0.0, 0.0), normal), wrkpln=self._flat(*ends[0]), **g)
        elif kind == "on_edge":
            direction = tidy_direction(where.direction)
            level = [k for k in range(3) if not direction[k]]
            plane = self._plane((0.0, 0.0, 0.0), UNIT[level[0]]) if level else 0
            s.addPointOnLine(self._point(points[0]), self._fixed_line(where.point, direction), wrkpln=plane, **g)
