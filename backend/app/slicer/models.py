"""The meshes a client sends: read, checked, kept as binary STL files, and put on the plate.

Numpy works through the file in pieces, because a model may have 4 million triangles and the server may be a small one.
"""

import math
import os
import re
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from app.slicer.errors import SlicerError

TRIANGLE = np.dtype([("normal", "<f4", 3), ("v", "<f4", (3, 3)), ("attr", "<u2")])
HEADER = 84
PIECE = 200_000  # triangles at a time
WELD_MM = 0.001  # corners this close are the same corner; Orca slices such meshes without trouble
_ON_PLATE_MM = 0.05  # Orca sets every part down on the plate by itself, so one that is higher or lower would not print where it was put
_EDGE_MM = 0.01
_SMALLEST_MM = 0.01


@dataclass(frozen=True)
class MeshInfo:
    triangles: int
    size_mm: list
    closed: bool


def _bad(message: str) -> SlicerError:
    return SlicerError("bad_model", message)


# --- reading ---


def store_stl(source: Path, target: Path) -> MeshInfo:
    """Checks an uploaded STL (binary or text) and writes it to `target` as binary."""
    size = source.stat().st_size
    count = 0
    if size >= HEADER:
        with open(source, "rb") as f:
            count = int.from_bytes(f.read(HEADER)[80:], "little")
    if count and size == HEADER + count * TRIANGLE.itemsize:
        os.replace(source, target)
    else:
        with open(source, "rb") as f:
            if not f.read(512).lstrip().lower().startswith(b"solid"):
                raise _bad("This is not an STL file, or it is cut short.")
        _text_to_binary(source, target)
        source.unlink()
    return inspect(target)


_NUMBER = rb"\s+([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)"
_VERTEX = re.compile(rb"\s*vertex" + _NUMBER * 3 + rb"\s*$", re.I)


def _text_to_binary(source: Path, target: Path) -> None:
    count = 0
    with open(source, "rb") as f, open(target, "wb") as out:
        out.write(bytes(HEADER))
        corners: list = []

        def write() -> None:
            piece = np.zeros(len(corners) // 3, TRIANGLE)
            piece["v"] = np.array(corners, "<f4").reshape(-1, 3, 3)
            out.write(piece.tobytes())
            corners.clear()

        in_loop = 0
        while line := f.readline(4096):
            word = line.split(None, 1)[:1]
            if not word:
                continue
            word = word[0].lower()
            if word == b"vertex":
                found = _VERTEX.match(line)
                if not found:
                    raise _bad("The STL file has a line that cannot be read.")
                corners.append([float(x) for x in found.groups()])
                in_loop += 1
                if in_loop > 3:  # said here, not at the loop's end: a file without one would all be kept in memory
                    raise _bad("The STL file has a face that is not a triangle.")
            elif word == b"endloop":
                if in_loop != 3:
                    raise _bad("The STL file has a face that is not a triangle.")
                in_loop = 0
                count += 1
                if len(corners) >= PIECE * 3:
                    write()
        if in_loop:
            raise _bad("This STL file is cut short.")
        write()
        out.seek(80)
        out.write(count.to_bytes(4, "little"))


def _pieces(path: Path):
    """Corner arrays (n, 3, 3) of 32-bit floats."""
    count = (path.stat().st_size - HEADER) // TRIANGLE.itemsize
    with open(path, "rb") as f:
        f.seek(HEADER)
        for _ in range(0, count, PIECE):
            yield np.frombuffer(f.read(PIECE * TRIANGLE.itemsize), TRIANGLE)["v"]


def inspect(path: Path) -> MeshInfo:
    low, high, count = np.full(3, np.inf), np.full(3, -np.inf), 0
    for v in _pieces(path):
        if not np.isfinite(v).all() or np.abs(v).max() > 1e6:
            raise _bad("The STL file has corners that are not usable numbers.")
        low, high, count = np.minimum(low, v.min((0, 1))), np.maximum(high, v.max((0, 1))), count + len(v)
    if not count or (high - low).max() < _SMALLEST_MM:
        raise _bad("The STL file has nothing in it to print.")
    return MeshInfo(count, [round(float(x), 4) for x in high - low], is_closed(path))


# --- closed or not ---

_MIX = np.uint64(0x9E3779B97F4A7C15)


def _mix(x: np.ndarray) -> np.ndarray:
    x = (x ^ (x >> np.uint64(30))) * np.uint64(0xBF58476D1CE4E5B9)
    x = (x ^ (x >> np.uint64(27))) * np.uint64(0x94D049BB133111EB)
    return x ^ (x >> np.uint64(31))


def _corner_hashes(v: np.ndarray) -> np.ndarray:
    bits = (v + np.float32(0)).view("<u4").astype(np.uint64)  # + 0 turns -0 into 0
    h = _mix(bits[..., 0] + _MIX)
    h = _mix(h ^ (bits[..., 1] + _MIX * np.uint64(2)))
    return _mix(h ^ (bits[..., 2] + _MIX * np.uint64(3)))


def _edge_hashes(corners: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """One number for each edge, whichever way it runs, and which edges have a length."""
    a, b = corners, np.roll(corners, -1, axis=1)
    return _mix(np.minimum(a, b) * np.uint64(3) + np.maximum(a, b)), a != b


def is_closed(path: Path) -> bool:
    """Every edge belongs to an even number of triangles. XOR of the edges' numbers is then 0, which needs no memory at all. If it is not, the
    edges left over are looked at again with nearly equal corners taken as one."""
    with np.errstate(over="ignore"):
        total = np.uint64(0)
        for v in _pieces(path):
            edges, real = _edge_hashes(_corner_hashes(v))
            total ^= np.bitwise_xor.reduce(edges[real], initial=np.uint64(0))
        return bool(total == 0) or _closed_when_welded(path)


def _closed_when_welded(path: Path, most: int = 300_000) -> bool:
    everything = []
    for v in _pieces(path):
        edges, real = _edge_hashes(_corner_hashes(v))
        everything.append(edges[real])
    found, counts = np.unique(np.concatenate(everything), return_counts=True)
    del everything
    odd = found[counts % 2 == 1]
    if len(odd) > most:
        return False
    starts, ends = [], []
    for v in _pieces(path):
        edges, real = _edge_hashes(_corner_hashes(v))
        left = real & np.isin(edges, odd)
        starts.append(v[left])
        ends.append(np.roll(v, -1, axis=1)[left])
    a, b = np.concatenate(starts), np.concatenate(ends)
    labels = _weld(np.concatenate([a, b]).astype(float))
    pairs = np.sort(np.stack([labels[: len(a)], labels[len(a) :]], 1), axis=1)
    pairs = pairs[pairs[:, 0] != pairs[:, 1]]
    if not len(pairs):
        return True
    return bool((np.unique(pairs, axis=0, return_counts=True)[1] % 2 == 0).all())


def _weld(corners: np.ndarray) -> np.ndarray:
    """A label for each corner; corners within WELD_MM of each other share one."""
    unique, back = np.unique(corners, axis=0, return_inverse=True)
    parent = list(range(len(unique)))

    def root(i: int) -> int:
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    cells: dict[tuple, list[int]] = {}
    for i, (corner, cell) in enumerate(zip(unique.tolist(), np.floor(unique / WELD_MM).astype(np.int64).tolist())):
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for dz in (-1, 0, 1):
                    for j in cells.get((cell[0] + dx, cell[1] + dy, cell[2] + dz), ()):
                        if math.dist(corner, unique[j]) <= WELD_MM:
                            parent[root(i)] = root(j)
        cells.setdefault(tuple(cell), []).append(i)
    return np.array([root(i) for i in range(len(unique))])[np.asarray(back).reshape(-1)]


# --- on the plate ---


def usable(value) -> bool:
    """A real, finite number. JSON also allows true, NaN, and whole numbers too long for a computer's."""
    try:
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
    except OverflowError:
        return False


def read_matrix(value, where: str) -> np.ndarray:
    ok = isinstance(value, list) and len(value) == 12 and all(usable(x) for x in value)
    matrix = np.array(value, float).reshape(3, 4) if ok else None
    if not ok or np.abs(matrix).max() > 1e6 or not 1e-9 < abs(np.linalg.det(matrix[:, :3])) < 1e9:
        raise SlicerError("out_of_range", "The part's position must be 12 usable numbers, the first three rows of a 4x4 matrix.", where)
    return matrix


def inside(polygon, x: np.ndarray, y: np.ndarray) -> np.ndarray:
    """Even-odd rule, so an outline that turns back on itself leaves its hole out."""
    result = np.zeros(np.broadcast(x, y).shape, bool)
    for (x1, y1), (x2, y2) in zip(polygon, polygon[1:] + polygon[:1]):
        if y1 != y2:
            crosses = (y1 > y) != (y2 > y)
            result ^= crosses & (x < (x2 - x1) * (y - y1) / (y2 - y1) + x1)
    return result


def _distance(polygon, x: np.ndarray, y: np.ndarray) -> np.ndarray:
    """From each point to the nearest side of the polygon."""
    best = np.full(x.shape, np.inf)
    for (x1, y1), (x2, y2) in zip(polygon, polygon[1:] + polygon[:1]):
        dx, dy = x2 - x1, y2 - y1
        length = dx * dx + dy * dy
        t = np.clip(((x - x1) * dx + (y - y1) * dy) / length, 0, 1) if length else 0.0
        best = np.minimum(best, np.hypot(x - x1 - t * dx, y - y1 - t * dy))
    return best


def within(polygon, x: np.ndarray, y: np.ndarray, slack: float = _EDGE_MM) -> np.ndarray:
    """Inside, or no further out than `slack`."""
    ok = inside(polygon, x, y)
    out = ~ok
    if out.any():
        ok[out] = _distance(polygon, x[out], y[out]) <= slack
    return ok


def overlaps(polygon, tri: np.ndarray) -> bool:
    """Whether any of the triangles (n, 3, 2) shares more than an edge with the polygon."""
    p = np.array(polygon)
    tri = tri[((tri.max(1) > p.min(0) + _EDGE_MM) & (tri.min(1) < p.max(0) - _EDGE_MM)).all(1)]
    if not len(tri):
        return False
    x, y = tri[..., 0], tri[..., 1]
    deep = inside(polygon, x, y)
    if deep.any() and (_distance(polygon, x[deep], y[deep]) > _EDGE_MM).any():
        return True
    # Sides that properly cross.
    a, b = tri, np.roll(tri, -1, axis=1)
    for c, d in zip(p, np.roll(p, -1, axis=0)):

        def side(o, q, r):
            return (q[..., 0] - o[..., 0]) * (r[..., 1] - o[..., 1]) - (q[..., 1] - o[..., 1]) * (r[..., 0] - o[..., 0])

        length = max(float(np.hypot(*(d - c))), 1e-9)
        far1, far2 = side(c, d, a) / length, side(c, d, b) / length
        if ((far1 * far2 < 0) & (np.minimum(abs(far1), abs(far2)) > _EDGE_MM) & (side(a, b, c) * side(a, b, d) < 0)).any():
            return True
    # The polygon lies inside one triangle.
    cx, cy = p.mean(0)
    s = [side(a[:, i], b[:, i], np.array([cx, cy])) for i in range(3)]
    return bool(((s[0] > 0) & (s[1] > 0) & (s[2] > 0) | (s[0] < 0) & (s[1] < 0) & (s[2] < 0)).any()) and bool(inside(polygon, cx, cy))


@dataclass(frozen=True)
class Placed:
    low: np.ndarray
    high: np.ndarray


def check_place(path: Path, matrix: np.ndarray, printer, where: str, tick: Callable[[], None] = lambda: None) -> Placed:
    """The part, moved by `matrix`, is on the plate, off the excluded areas and not too tall."""
    low, high = np.full(3, np.inf), np.full(3, -np.inf)
    off = SlicerError("off_plate", "The part does not fit on the plate where it is.", where)
    for v in moved(path, matrix):
        tick()
        low, high = np.minimum(low, v.min((0, 1))), np.maximum(high, v.max((0, 1)))
        if not within(printer.outline, v[..., 0].ravel(), v[..., 1].ravel()).all():
            raise off
        for area in printer.excluded:
            if overlaps(area, v[..., :2]):
                raise SlicerError("off_plate", "The part is over an area this printer keeps clear.", where)
    if high[2] - min(low[2], 0) > printer.height_mm + _EDGE_MM:
        raise SlicerError("too_tall", f"The part is {high[2]:.1f} mm tall here and the printer can print {printer.height_mm:g} mm.", where)
    if abs(low[2]) > _ON_PLATE_MM:
        raise SlicerError("off_plate", "The part does not sit on the plate.", where)
    return Placed(low, high)


def moved(path: Path, matrix: np.ndarray):
    for v in _pieces(path):
        yield v @ matrix[:, :3].T + matrix[:, 3]


def write_moved(path: Path, matrix: np.ndarray, target: Path, tick: Callable[[], None] = lambda: None) -> None:
    mirrored = np.linalg.det(matrix[:, :3]) < 0
    with open(path, "rb") as f:
        head = bytes(80) + f.read(HEADER)[80:]
    with open(target, "wb") as out:
        out.write(head)
        for v in moved(path, matrix):
            tick()
            piece = np.zeros(len(v), TRIANGLE)
            # Orca works the normals out itself. Minus zero has a byte over 127 in it, and without one near the start Orca takes the file for
            # text and cannot read it, which happened to plain boxes in some places on the plate.
            piece["normal"] = -0.0
            piece["v"] = v[:, ::-1] if mirrored else v
            out.write(piece.tobytes())
