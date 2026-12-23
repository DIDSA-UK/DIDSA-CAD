"""A part's outline seen from above: whether two of them overlap, and which squares of a grid one covers.

The outline is kept as the sides that are left when every triangle is laid flat, turned the same way round, and sides between neighbours are
struck out. A point is under the part when those sides wind round it, so holes, nested parts and meshes with inside-out faces all come out
right, and a mesh of a million triangles is soon a few hundred sides. Lengths are whole micrometres, so a shared corner is always one corner.
"""

import math
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from app.slicer import models

UM = 1000  # to a millimetre
OVERLAP_UM = 50  # parts that share less than this only touch
_STEP_UM = 25  # between the lines the overlap check looks along
_OFF = 0.377  # lines lie at (n + this) steps, so none runs through a corner or along a side
_SAME_UM = 2.0
_MOST_CROSSINGS = 2_000_000


@dataclass(frozen=True)
class Outline:
    sides: np.ndarray  # (n, 4): x1, y1, x2, y2 in micrometres
    weight: np.ndarray  # how many times each side counts, less than 0 when it runs the other way; for a polygon, all 1
    even_odd: bool = False  # a polygon, as printers' plates are written: either way round
    low_z: float = 0.0  # mm
    high_z: float = 0.0

    @property
    def low(self) -> np.ndarray:
        return np.minimum(self.sides[:, :2].min(0), self.sides[:, 2:].min(0))

    @property
    def high(self) -> np.ndarray:
        return np.maximum(self.sides[:, :2].max(0), self.sides[:, 2:].max(0))

    def shifted(self, dx: int, dy: int) -> "Outline":
        return Outline(self.sides + np.array([dx, dy, dx, dy]), self.weight, self.even_odd, self.low_z, self.high_z)

    def turned(self, degrees: float) -> "Outline":
        """Turned about 0,0, anticlockwise."""
        turn = turn_matrix(degrees)
        points = np.rint(self.sides.reshape(-1, 2) @ turn[:2, :2].T).astype(np.int64)
        return Outline(points.reshape(-1, 4), self.weight, self.even_odd, self.low_z, self.high_z)


def turn_matrix(degrees: float) -> np.ndarray:
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    if degrees % 90 == 0:
        c, s = round(c), round(s)
    return np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]], float)


def of_polygon(points: list) -> Outline:
    p = np.rint(np.array(points, float) * UM).astype(np.int64)
    return Outline(np.hstack([p, np.roll(p, -1, axis=0)]), np.ones(len(p), np.int64), even_odd=True)


def _net(sides: np.ndarray, weight: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Equal sides added up, those that run opposite ways taken off, and those that come to nothing left out."""
    back = (sides[:, 0] > sides[:, 2]) | ((sides[:, 0] == sides[:, 2]) & (sides[:, 1] > sides[:, 3]))
    sides = np.where(back[:, None], sides[:, [2, 3, 0, 1]], sides)
    weight = np.where(back, -weight, weight)
    order = np.lexsort(sides.T)
    sides, weight = sides[order], weight[order]
    first = np.flatnonzero(np.concatenate([[True], (sides[1:] != sides[:-1]).any(1)]))
    total = np.add.reduceat(weight, first)
    return sides[first][total != 0], total[total != 0]


def of_model(path: Path, matrix: np.ndarray, tick: Callable[[], None] = lambda: None) -> Outline:
    """The outline of a stored model moved by `matrix`."""
    sides, weights, waiting, low, high = [], [], 0, math.inf, -math.inf

    def add_up() -> None:
        net = _net(np.concatenate(sides), np.concatenate(weights))
        sides[:], weights[:] = [net[0]], [net[1]]

    for v in models.moved(path, matrix):
        tick()
        low, high = min(low, float(v[..., 2].min())), max(high, float(v[..., 2].max()))
        p = np.rint(v[..., :2] * UM).astype(np.int64)
        a, b, c = p[:, 0], p[:, 1], p[:, 2]
        area = (b[:, 0] - a[:, 0]) * (c[:, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (c[:, 0] - a[:, 0])
        p = np.where((area < 0)[:, None, None], p[:, ::-1], p)[area != 0]
        if not len(p):
            continue
        piece = np.concatenate([p, np.roll(p, -1, axis=1)], axis=2).reshape(-1, 4)
        piece, weight = _net(piece, np.ones(len(piece), np.int64))
        sides.append(piece)
        weights.append(weight)
        waiting += len(piece)
        if waiting > 5_000_000:
            add_up()
            waiting = len(sides[0])
    if not sides:
        return Outline(np.zeros((0, 4), np.int64), np.zeros(0, np.int64), low_z=low, high_z=high)
    add_up()
    return Outline(sides[0], weights[0], low_z=low, high_z=high)


def _lines(low: np.ndarray, high: np.ndarray, step: float, off: float) -> tuple[np.ndarray, np.ndarray]:
    """The first and last of the lines at (n + off) steps between two heights. None when the last is before the first."""
    return np.ceil(low / step - off).astype(np.int64), np.floor(high / step - off).astype(np.int64)


def stretches(o: Outline, step: float, off: float, first: int, last: int) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Where the lines first..last run through the outline: the line, and from which x to which x."""
    x1, y1, x2, y2 = o.sides.T
    a, b = _lines(np.minimum(y1, y2), np.maximum(y1, y2), step, off)
    a, b = np.maximum(a, first), np.minimum(b, last)
    use = (b >= a) & (y1 != y2)
    x1, y1, x2, y2, a, count = x1[use], y1[use], x2[use], y2[use], a[use], (b - a + 1)[use]
    side = np.repeat(np.arange(len(a)), count)
    line = a[side] + np.arange(len(side)) - np.repeat(np.cumsum(count) - count, count)
    x = x1[side] + ((line + off) * step - y1[side]) * ((x2 - x1) / (y2 - y1))[side]
    into = (o.weight[use] * np.where(y2 < y1, 1, -1))[side]
    order = np.lexsort((x, line))
    line, x, into = line[order], x[order], into[order]
    if o.even_odd:
        inside = np.arange(1, len(line) + 1) % 2 == 1  # every line crosses a closed polygon an even number of times
    else:
        inside = np.cumsum(into) > 0
    before = np.concatenate([[False], inside[:-1]])
    begins, ends = np.flatnonzero(inside & ~before), np.flatnonzero(~inside & before)
    line, start, end = line[begins], x[begins], x[ends]
    if len(line) > 1:  # hair gaps between faces that do not quite share a corner
        joined = (line[1:] == line[:-1]) & (start[1:] - end[:-1] <= _SAME_UM)
        line, start, end = line[np.concatenate([[True], ~joined])], start[np.concatenate([[True], ~joined])], end[np.concatenate([~joined, [True]])]
    return line, start, end


def _all_share(sets: list, width: float) -> bool:
    """Whether some line has a stretch longer than `width` that is in every one of the sets."""
    line = np.concatenate([np.concatenate([s[0], s[0]]) for s in sets])
    x = np.concatenate([np.concatenate([s[1], s[2]]) for s in sets])
    into = np.concatenate([np.repeat([1, -1], len(s[0])) for s in sets])
    order = np.lexsort((x, line))
    x, inside = x[order], np.cumsum(into[order])
    return bool(((inside[:-1] == len(sets)) & (np.diff(x) > width)).any())


def overlap(a: Outline, b: Outline, tick: Callable[[], None] = lambda: None) -> bool:
    """Whether two parts share ground: always when it is 0.1 mm each way, never when it is less than 0.05 mm, however long.

    Looks along lines 0.025 mm apart. Shared ground counts when it is wide enough on one line and in the same place 0.05 mm further on."""
    if not len(a.sides) or not len(b.sides):
        return False
    low, high = np.maximum(a.low, b.low), np.minimum(a.high, b.high)
    if (high - low <= OVERLAP_UM).any():
        return False
    first, last = (int(n) for n in _lines(low[1], high[1], _STEP_UM, _OFF))
    apart = OVERLAP_UM // _STEP_UM
    crossings = sum(float((np.minimum(s.max(1), high[1]) - np.maximum(s.min(1), low[1])).clip(0).sum()) / _STEP_UM for s in (a.sides[:, 1::2], b.sides[:, 1::2]))
    at_once = max(int((last - first + 1) / (crossings / _MOST_CROSSINGS + 1)), 1)
    for start in range(first, last + 1, at_once):
        tick()
        end = min(start + at_once - 1 + apart, last)
        found = [stretches(o, _STEP_UM, _OFF, start, end) for o in (a, b)]
        if _all_share([*found, *((line - apart, x0, x1) for line, x0, x1 in found)], OVERLAP_UM):
            return True
    return False


# --- a grid ---


def _fill(shape: tuple[int, int], row: np.ndarray, start: np.ndarray, end: np.ndarray) -> np.ndarray:
    """Marks the squares start..end of each row, both included, as far as they are on the grid."""
    start, end = np.maximum(start, 0), np.minimum(end, shape[1] - 1)
    ok = (row >= 0) & (row < shape[0]) & (end >= start)
    marks = np.zeros((shape[0], shape[1] + 1), np.int64)
    np.add.at(marks, (row[ok], start[ok]), 1)
    np.add.at(marks, (row[ok], end[ok] + 1), -1)
    return np.cumsum(marks[:, :-1], axis=1) > 0


def touched(o: Outline, cell: int, shape: tuple[int, int]) -> np.ndarray:
    """The squares one of the outline's sides runs through. Running along the edge of a square does not count."""
    x1, y1, x2, y2 = o.sides.T.astype(float)
    low, high = np.minimum(y1, y2), np.maximum(y1, y2)
    a, b = np.floor((low + 1) / cell).astype(np.int64), np.floor((high - 1) / cell).astype(np.int64)
    count = np.maximum(b - a + 1, 0)
    side = np.repeat(np.arange(len(a)), count)
    row = a[side] + np.arange(len(side)) - np.repeat(np.cumsum(count) - count, count)
    slope = np.where(high - low > 0, (x2 - x1) / np.where(high - low > 0, y2 - y1, 1), 0)[side]
    from_y, to_y = np.maximum(row * cell, low[side]), np.minimum((row + 1) * cell, high[side])
    flat = (high - low == 0)[side]
    xa = np.where(flat, x1[side], x1[side] + (from_y - y1[side]) * slope)
    xb = np.where(flat, x2[side], x1[side] + (to_y - y1[side]) * slope)
    start, end = np.floor((np.minimum(xa, xb) + 1) / cell), np.floor((np.maximum(xa, xb) - 1) / cell)
    return _fill(shape, row, start.astype(np.int64), end.astype(np.int64))


def middles(o: Outline, cell: int, shape: tuple[int, int]) -> np.ndarray:
    """The squares the outline covers along the line through their middle."""
    off = 0.5 + 0.1 / cell  # beside the exact middle, where a corner may lie
    line, start, end = stretches(o, cell, off, 0, shape[0] - 1)
    return _fill(shape, line, np.floor((start + 1) / cell).astype(np.int64), np.floor((end - 1) / cell).astype(np.int64))


def covered(o: Outline, cell: int, shape: tuple[int, int]) -> np.ndarray:
    """Every square with some of the outline's inside in it."""
    return touched(o, cell, shape) | middles(o, cell, shape)


def hull(o: Outline) -> np.ndarray:
    """The corners of the outline's convex hull, anticlockwise."""
    points = np.unique(o.sides.reshape(-1, 2), axis=0)
    if len(points) > 1000:  # only the furthest corners in many directions can matter, but for a hair
        angles = np.linspace(0, 2 * math.pi, 720, endpoint=False)
        points = np.unique(points[np.unique((points @ np.array([np.cos(angles), np.sin(angles)])).argmax(0))], axis=0)

    def half(corners: list) -> list:
        out: list = []
        for x, y in corners:
            while len(out) > 1 and (out[-1][0] - out[-2][0]) * (y - out[-2][1]) - (out[-1][1] - out[-2][1]) * (x - out[-2][0]) <= 0:
                out.pop()
            out.append((x, y))
        return out[:-1]

    corners = points.tolist()
    return np.array(half(corners) + half(corners[::-1]))
