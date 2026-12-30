"""Where members meet: which ends share a point, which end lands on the middle of a member, which members cross. Points and lines only, one
tolerance (`placement.NEAR`), no kernel."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Sequence

import numpy as np

from app.fabrication.placement import NEAR, MemberLine
from app.sketch3d.models import Vec

_PARALLEL = 1e-3  # lines at a smaller angle than this (radians) do not cross


@dataclass(frozen=True)
class Meeting:
    """`ends`: (place of the member in the list, "a" or "b"). `through`: (place, how far along its line), for members that pass."""

    at: Vec
    ends: tuple[tuple[int, str], ...]
    through: tuple[tuple[int, float], ...]


def find_meetings(lines: Sequence[MemberLine]) -> list[Meeting]:
    """Every point where two members or more come together, in the order of the members."""
    n = len(lines)
    if n < 2:
        return []
    a, b = np.array([line.a for line in lines]), np.array([line.b for line in lines])
    length = np.linalg.norm(b - a, axis=1)
    way = (b - a) / length[:, None]
    points = np.stack([a, b], axis=1).reshape(-1, 3)  # a and b of the first, a and b of the second, ...
    groups = _together(points)
    places = [points[group[0]] for group in groups]
    ends = [[(k // 2, "ab"[k % 2]) for k in group] for group in groups]
    for at in _crossings(a, way, length):
        if not places or np.linalg.norm(np.array(places) - at, axis=1).min() > NEAR:
            places.append(at)
            ends.append([])
    from_a = np.array(places)[:, None, :] - a[None, :, :]
    along = np.einsum("pmi,mi->pm", from_a, way)
    off = np.linalg.norm(from_a - along[:, :, None] * way[None, :, :], axis=2)
    passes = (off <= NEAR) & (along > NEAR) & (along < length - NEAR)
    found = []
    for index, (at, here) in enumerate(zip(places, ends)):
        own = {member for member, _ in here}
        through = [(int(m), float(along[index, m])) for m in np.flatnonzero(passes[index]) if m not in own]
        if len(here) + len(through) >= 2:
            found.append(Meeting(tuple(float(c) for c in at), tuple(here), tuple(through)))
    return sorted(found, key=lambda meeting: min(m for m, _ in meeting.ends + meeting.through))


def _together(points: np.ndarray) -> list[list[int]]:
    """Points no further than the tolerance from one another, in groups, each in order."""
    apart2 = np.zeros((len(points), len(points)))
    for column in points.T:
        apart2 += (column[:, None] - column[None, :]) ** 2
    near = apart2 <= NEAR**2
    group_of = np.full(len(points), -1)
    groups: list[list[int]] = []
    for k in range(len(points)):
        if group_of[k] >= 0:
            continue
        group, waiting = [], [k]
        group_of[k] = len(groups)
        while waiting:
            j = waiting.pop()
            group.append(j)
            for i in np.flatnonzero(near[j] & (group_of < 0)):
                group_of[i] = len(groups)
                waiting.append(int(i))
        groups.append(sorted(group))
    return groups


def _crossings(a: np.ndarray, way: np.ndarray, length: np.ndarray) -> list[np.ndarray]:
    """Points where two lines cross away from their ends."""
    i, j = np.triu_indices(len(a), 1)
    across = np.cross(way[i], way[j])
    size2 = (across**2).sum(axis=1)
    keep = size2 > _PARALLEL**2
    i, j, across, size2 = i[keep], j[keep], across[keep], size2[keep]
    apart = a[j] - a[i]
    keep = np.abs((apart * across).sum(axis=1)) <= NEAR * np.sqrt(size2)
    i, j, across, size2, apart = i[keep], j[keep], across[keep], size2[keep], apart[keep]
    s = (np.cross(apart, way[j]) * across).sum(axis=1) / size2
    t = (np.cross(apart, way[i]) * across).sum(axis=1) / size2
    keep = (s > NEAR) & (s < length[i] - NEAR) & (t > NEAR) & (t < length[j] - NEAR)
    return list(a[i][keep] + s[keep][:, None] * way[i][keep])
