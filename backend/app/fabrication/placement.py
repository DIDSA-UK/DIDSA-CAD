"""Where a member's section stands: its frame, from its line, which way up it is, its turn, mirror, anchor and shift.

The app is Y up. A section's own axes are those of `section_shape`: `x` along its width, `y` along its height. Looking at the end the line
runs to, `y` points along `up` (made square to the line), and `turn` goes from `x` towards `y`. The anchor is the point of the section that
lies on the line, and `shift` moves the section from there along its own axes; `mirror` changes left and right over about the line, anchor and
shift included, so a channel whose back runs along the line keeps its back there.

`up` is chosen once and stored (docs/fabrications-worker-briefs.md, "Which way up"): `resolve_up` gives the one to use and the one to keep."""

from __future__ import annotations

import math
from dataclasses import dataclass
from functools import cached_property
from typing import Iterable

import numpy as np

from app.fabrication.section_shape import AnchorKey, Outline
from app.sketch3d.models import Vec, add, cross, dot, norm, sub, times

NEAR = 0.01  # mm: points nearer than this are one point
_ONE_DEGREE = math.cos(math.radians(1))
UP: Vec = (0.0, 1.0, 0.0)
_UPRIGHT_UP: Vec = (0.0, 0.0, 1.0)


def unit(v: Vec) -> Vec:
    return times(v, 1 / norm(v))


def is_along(v: Vec, w: Vec) -> bool:
    """Two unit vectors within one degree of each other, either way round."""
    return abs(dot(v, w)) > _ONE_DEGREE


@dataclass(frozen=True)
class MemberLine:
    """One line that is to be a member. `density` in g/cm3. `up` is the stored one, if there is one. `bends`: the radius the 3D sketch has at
    each end. `sketch`: every line of its own sketch, which the default `up` of an upright member needs (empty for a body edge)."""

    id: str
    a: Vec
    b: Vec
    outline: Outline
    density: float | None = None
    up: Vec | None = None
    turn: float = 0.0
    mirror: bool = False
    anchor: AnchorKey = 5
    shift: tuple[float, float] = (0.0, 0.0)
    bends: tuple[float | None, float | None] = (None, None)
    sketch: tuple[tuple[Vec, Vec], ...] = ()

    @cached_property
    def length(self) -> float:
        return math.dist(self.a, self.b)

    @cached_property
    def way(self) -> Vec:
        return unit(sub(self.b, self.a))

    @cached_property
    def is_upright(self) -> bool:
        return is_along(self.way, UP)

    @cached_property
    def profile(self) -> Outline:
        """The outline as it stands in the member's frame."""
        return self.outline.mirrored if self.mirror else self.outline


@dataclass(frozen=True)
class Frame:
    """`at` is the middle of the section's box beside the start of the line, `z` runs along the line."""

    at: Vec
    x: Vec
    y: Vec
    z: Vec

    @cached_property
    def axes(self) -> np.ndarray:
        """Rows x, y, z."""
        return np.array([self.x, self.y, self.z])

    def point(self, x: float, y: float, z: float) -> Vec:
        return tuple(self.at[i] + x * self.x[i] + y * self.y[i] + z * self.z[i] for i in range(3))

    def local(self, p: Vec) -> Vec:
        d = sub(p, self.at)
        return dot(d, self.x), dot(d, self.y), dot(d, self.z)

    def turned_into(self, v: Vec) -> Vec:
        """A direction in the frame's own axes."""
        return dot(v, self.x), dot(v, self.y), dot(v, self.z)

    def points(self, flat: np.ndarray, z: float = 0.0) -> np.ndarray:
        """Points (n, 2) of the section, in space."""
        return np.array(self.at) + flat @ self.axes[:2] + z * self.axes[2]


def resolve_up(line: MemberLine) -> tuple[Vec, Vec, bool]:
    """The `up` to use, the one to keep, and whether the kept one had to be left aside because the line has come to run along it."""
    if line.up is None or norm(line.up) < 1e-9:
        up = default_up(line.a, line.b, line.sketch)
        return up, up, False
    stored = unit(line.up)
    if is_along(stored, line.way):
        return default_up(line.a, line.b, line.sketch), line.up, True
    return stored, line.up, False


def default_up(a: Vec, b: Vec, sketch: Iterable[tuple[Vec, Vec]] = ()) -> Vec:
    """Up, for a member that is not upright. For one that is, level and away from the first sloping or level line that meets its top (towards
    it at its bottom), so that a post stands to its beam as if the two were one bent piece."""
    if not is_along(unit(sub(b, a)), UP):
        return UP
    bottom, top = sorted((a, b), key=lambda p: p[1])
    others = [(p, q) for p, q in sketch if math.dist(p, q) > NEAR and not is_along(unit(sub(q, p)), UP)]
    for corner, sign in ((top, 1), (bottom, -1)):
        for p, q in others:
            if distance_to_line(corner, p, q) <= NEAR:
                far = p if math.dist(p, corner) > math.dist(q, corner) + NEAR else q
                level = sub(corner, far)
                return unit((sign * level[0] + 0.0, 0.0, sign * level[2] + 0.0))
    return _UPRIGHT_UP


def distance_to_line(point: Vec, a: Vec, b: Vec) -> float:
    """To the line between its ends."""
    d = sub(b, a)
    t = max(0.0, min(1.0, dot(sub(point, a), d) / dot(d, d)))
    return math.dist(point, add(a, times(d, t)))


def frame_of(line: MemberLine, up: Vec) -> Frame:
    """`up`: the one to use, from `resolve_up`."""
    z = line.way
    y = unit(sub(up, times(z, dot(up, z))))
    x = cross(y, z)
    turn = line.turn % 360
    if turn % 90 == 0:
        c, s = ((1, 0), (0, 1), (-1, 0), (0, -1))[int(turn // 90) % 4]
    else:
        c, s = math.cos(math.radians(turn)), math.sin(math.radians(turn))
    x, y = add(times(x, c), times(y, s)), add(times(x, -s), times(y, c))
    anchor = line.outline.anchor(line.anchor)
    right, above = line.shift[0] - anchor[0], line.shift[1] - anchor[1]
    if line.mirror:
        right = -right
    return Frame(add(line.a, add(times(x, right), times(y, above))), x, y, z)


def carried(frame: Frame, corner: Vec, z: Vec) -> Frame:
    """The frame of a bent member after a bend at `corner` into the direction `z`: turned with the bend, so the section does not twist."""
    both = add(frame.z, z)
    turn = lambda v: add(sub(v, times(both, dot(both, v) / (1 + dot(frame.z, z)))), times(z, 2 * dot(frame.z, v)))
    return Frame(corner, turn(frame.x), turn(frame.y), z)
