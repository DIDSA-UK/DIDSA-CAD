"""Ways up worth trying: on each of the part's largest flat faces, besides the one Orca chooses (docs/slicer-ux-scope.md section 4)."""

import math
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from app.slicer import models

MOST = 4
_LOOK_AT = 24  # flat faces, largest first
_FLAT_MM = 0.02  # how far a face may be from the plate and still stand on it
_SAME_WAY = math.cos(math.radians(5))
_SAME_LOOK = 0.01


@dataclass(frozen=True)
class WayUp:
    turn: np.ndarray  # 3x3
    note: str


def _areas(v: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Each triangle's direction and area."""
    cross = np.cross(v[:, 1] - v[:, 0], v[:, 2] - v[:, 0])
    length = np.linalg.norm(cross, axis=1)
    return cross / np.where(length > 0, length, 1)[:, None], length / 2


def _doubles(path: Path):
    return models.moved(path, np.eye(3, 4))


def flat_faces(path: Path, tick: Callable[[], None]) -> list[np.ndarray]:
    """The directions of the largest flat faces the part can stand on, largest first."""
    found: dict[bytes, list] = {}
    for v in _doubles(path):
        tick()
        n, area = _areas(v)
        n, v, area = n[area > 0], v[area > 0], area[area > 0]
        # Triangles of one face point the same way and lie as far along it. Rounded only to gather them; measured properly below.
        keys = np.column_stack([np.rint(n * 200 + 0.137), np.rint((n * v[:, 0]).sum(1) * 10 + 0.137)]).astype(np.int64)
        unique, back = np.unique(keys, axis=0, return_inverse=True)
        back = back.reshape(-1)
        total = np.bincount(back, area)
        for i in np.argsort(-total)[:2000]:
            entry = found.setdefault(unique[i].tobytes(), [0.0, np.zeros(3)])
            entry[0] += total[i]
        sums = np.column_stack([np.bincount(back, area * n[:, k]) for k in range(3)])
        for i in np.argsort(-total)[:2000]:
            found[unique[i].tobytes()][1] += sums[i]
    largest = sorted(found.values(), key=lambda e: -e[0])[: 4 * _LOOK_AT]
    ways: list[np.ndarray] = []
    for _, total in largest:
        way = total / (np.linalg.norm(total) or 1)
        if len(ways) < _LOOK_AT and np.linalg.norm(way) > 0.5 and not any(way @ other > 0.99999 for other in ways):
            ways.append(way)
    if not ways:
        return []
    n = np.array(ways)
    furthest = np.max([(v.reshape(-1, 3) @ n.T).max(0) for v in _doubles(path)], axis=0)
    standing = np.zeros(len(n))
    for v in _doubles(path):
        tick()
        touching = ((v @ n.T) > furthest - _FLAT_MM).all(1)  # triangles whose three corners are on the plate
        standing += (touching * _areas(v)[1][:, None]).sum(0)
    order = [i for i in np.argsort(-standing) if standing[i] > max(standing.max() * 0.02, 1)]
    return [n[i] for i in order]


def onto_plate(down: np.ndarray) -> np.ndarray:
    """The smallest turn that brings this direction to straight down."""
    z = np.array([0.0, 0.0, -1.0])
    axis, cos = np.cross(down, z), float(down @ z)
    if cos < -0.999999:
        return np.diag([1.0, -1.0, -1.0])
    x, y, w = axis
    k = np.array([[0, -w, y], [w, 0, -x], [-y, x, 0]])
    return np.eye(3) + k + k @ k / (1 + cos)


def look(path: Path, turn: np.ndarray) -> np.ndarray:
    """A few lengths that tell ways up apart: the height, the height of the middle of the material, how it leans, and the area on the plate."""
    up = turn[2]
    low, high, volume, first, second, standing = math.inf, -math.inf, 0.0, 0.0, 0.0, 0.0
    for v in _doubles(path):
        z = v @ up
        low, high = min(low, float(z.min())), max(high, float(z.max()))
    for v in _doubles(path):
        v = v - low * up  # so that 0,0,0, the fourth corner of every piece, is on the plate
        z = v @ up
        piece = np.einsum("ij,ij->i", v[:, 0], np.cross(v[:, 1], v[:, 2])) / 6
        total = z.sum(1)
        volume += float(piece.sum())
        first += float((piece * total / 4).sum())
        second += float((piece * (total**2 + (z**2).sum(1)) / 20).sum())
        standing += float(_areas(v)[1][(z < _FLAT_MM).all(1)].sum())
    volume = volume or 1.0
    return np.array([high - low, first / volume, math.sqrt(abs(second / volume)), math.sqrt(standing)])


def choose(path: Path, best: np.ndarray | None, fits: Callable[[np.ndarray], bool], tick: Callable[[], None]) -> list[WayUp]:
    """Up to four, `best` (the slicer's own) first, then the largest faces. Two that stand on the same side, or look the same because the part is
    symmetrical, count as one."""
    ways = [WayUp(best, "The slicer's own choice")] if best is not None else []
    for n, down in enumerate(flat_faces(path, tick)):
        ways.append(WayUp(onto_plate(down), "On its largest flat face" if n == 0 else "On another flat face"))
    chosen: list[WayUp] = []
    looks: list[np.ndarray] = []
    for way in ways:
        if len(chosen) == MOST:
            break
        tick()
        if any(way.turn[2] @ other.turn[2] > _SAME_WAY for other in chosen):
            continue
        mine = look(path, way.turn)
        if any(np.abs(mine - other).max() <= _SAME_LOOK * max(other[0], mine[0]) for other in looks) or not fits(way.turn):
            continue
        chosen.append(way)
        looks.append(mine)
    return chosen
