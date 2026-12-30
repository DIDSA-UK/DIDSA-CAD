"""Which finished pieces are the same, for the cut list: the same shape to 0.1 mm, whichever way round they lie in the frame.

The key is made from where the fibres of the piece begin and end, at places all along the sides of its section, from where it bends, and from
its volume, all in the piece's own frame: the least of what they give for every way the section can lie on itself and for both ways round.
A round section can be turned by any angle, so it is turned so that something the piece has (a cut that leans, a bend) points along x.
Not from the corners of the solid: the kernel puts corners where the seam of a round face happens to lie.

A left hand and a right hand piece differ; the key of a piece's mirror image can be asked for."""

from __future__ import annotations

import hashlib
import math
from dataclasses import dataclass
from typing import TYPE_CHECKING, Iterable, Sequence

import numpy as np

from app.fabrication.joints import BentCope, Cut, Plane, starts_at, starts_at_cope, wall_points
from app.fabrication.placement import Frame
from app.fabrication.section_shape import Outline
from app.sketch3d.models import sub

if TYPE_CHECKING:
    from app.fabrication.build import Piece

_STEP = 0.1
_ASIDE = 0.0137  # sizes people use, and halves of them, do not fall on the edge between two steps


def leans(first: Frame, last: Frame, start_cuts: Iterable[Cut], end_cuts: Iterable[Cut], frames: Sequence[Frame]) -> list[float]:
    """The directions round a round section that something points in: a cut, or the way it is bent. One, if nothing does."""
    found = []
    for frame, cuts in ((first, start_cuts), (last, end_cuts)):
        for cut in cuts:
            ways = [cut.normal if isinstance(cut, Plane) else cut.frame.z]
            if isinstance(cut, BentCope):
                ways.append(sub(cut.finish, cut.turn_at))
            for way in map(frame.turned_into, ways):
                if math.hypot(way[0], way[1]) > 1e-6:
                    angle = math.atan2(way[1], way[0])
                    found += [angle, angle + math.pi]
    for before, after in zip(frames, frames[1:]):
        way = before.turned_into(after.z)
        if math.hypot(way[0], way[1]) > 1e-6:
            found.append(math.atan2(way[1], way[0]))
    return found or [0.0]


def fibres(frame: Frame, cuts: Iterable[Cut], points: np.ndarray, at_start: bool) -> np.ndarray:
    """For points (n, 2) of the section: the z in `frame` at which the material begins there, or ends."""
    sign = 1 if at_start else -1
    out = tuple(sign * c for c in frame.z)
    there = frame.points(points)
    starts = [starts_at(out, cut, there) if isinstance(cut, Plane) else starts_at_cope(out, cut, there) for cut in cuts]
    return sign * np.max(starts, axis=0)


def tip(outline: Outline, frame: Frame, cuts: Sequence[Cut], at_start: bool) -> float:
    """How far the end of a member reaches past `frame.at`."""
    if len(cuts) == 1 and isinstance(cuts[0], Plane):
        nx, ny, nz = frame.turned_into(cuts[0].normal)
        x, y, z = frame.local(cuts[0].point)
        return (outline.support(-nx, -ny) + nx * x + ny * y + nz * z) / abs(nz)
    # A bent tube may lie flush with this member: then not on the very edge of the section.
    points = wall_points(outline) if any(isinstance(cut, BentCope) for cut in cuts) else outline.samples
    z = fibres(frame, cuts, points, at_start)
    return float(-z.min() if at_start else z.max())


def shape_key(piece: Piece, mirrored: bool) -> str:
    outline = piece.outline
    keys = []
    if outline.is_round:
        for angle in leans(piece.frames[0], piece.frames[-1], piece.start_cuts, piece.end_cuts, piece.frames):
            # Fibres evenly to both sides of what points that way.
            c, s = math.cos(angle), math.sin(angle)
            back, half = np.array([[c, s], [-s, c]]), math.radians(7.5)
            flat = outline.key_points @ np.array([[math.cos(half), math.sin(half)], [-math.sin(half), math.cos(half)]])
            ends = None if piece.is_ring else _ends(piece, flat @ back)
            for matrix in (back, np.diag([1.0, -1.0]) @ back):
                keys += _keys(piece, ends, matrix, np.zeros(2), mirrored)
    else:
        ends = None if piece.is_ring else _ends(piece, outline.key_points)
        keys = [key for matrix, shift in outline.symmetries for key in _keys(piece, ends, matrix, shift, mirrored)]
    least = min(keys, key=lambda key: key.tolist())
    size = math.floor(piece.volume / outline.area + _ASIDE)  # to 1 mm of length: only for what the fibres do not show
    radii = sorted(round(r, 1) for r in piece.radii)
    return hashlib.sha1(least.tobytes() + repr((size, radii)).encode()).hexdigest()[:20]


@dataclass
class _Ends:
    """For each end the tip, as a height in the frame of the straight part there, and for the fibre through each of the points `flat` how far
    from the tip it begins. So pieces a hair longer than each other differ in one number, not in all."""

    flat: np.ndarray
    behind: tuple[np.ndarray, np.ndarray]
    tips: tuple[float, float]


def _ends(piece: Piece, flat: np.ndarray) -> _Ends:
    starts = fibres(piece.frames[0], piece.start_cuts, flat, True)
    ends = fibres(piece.frames[-1], piece.end_cuts, flat, False)
    there = np.ones(len(flat), dtype=bool)
    if not piece.corners and (starts < ends).any():  # of a short piece some fibres may be cut off altogether
        there = starts < ends
    low, high = float(starts[there].min()), float(ends[there].max())
    return _Ends(flat[there], (starts[there] - low, high - ends[there]), (low, high))


def _keys(piece: Piece, ends: _Ends | None, matrix: np.ndarray, shift: np.ndarray, mirrored: bool) -> list[np.ndarray]:
    """The piece as it lies when its section is laid on itself by `matrix`. A mirror image of the section is the same piece turned end for end;
    for the mirror image of the piece it is the other way about."""
    turned_round = (np.linalg.det(matrix) < 0) != mirrored
    order = (1, 0) if turned_round else (0, 1)
    rows = []
    if ends is not None:
        if piece.corners:  # from the bends to the tips
            z = [frame.local(corner)[2] for frame, corner in ((piece.frames[0], piece.corners[0]), (piece.frames[-1], piece.corners[-1]))]
            lengths = (z[0] - ends.tips[0], ends.tips[1] - z[1])
        else:
            lengths = (ends.tips[1] - ends.tips[0],) * 2
        rows.append([[-1.0, lengths[order[0]], lengths[order[1]], 0.0]])
        flat = ends.flat @ matrix.T + shift
        for place, k in enumerate(order):
            rows.append(np.column_stack([np.full(len(flat), float(place)), flat, ends.behind[k]]))
    found = []
    for frame in _bases(piece, turned_round):
        laid = list(rows)
        if frame is not None:
            local = (np.array(piece.corners) - np.array(frame.at)) @ frame.axes.T
            z = -local[:, 2] if turned_round else local[:, 2]
            laid.append(np.column_stack([np.full(len(z), 2.0), local[:, :2] @ matrix.T + shift, z]))
        steps = np.floor((np.vstack(laid) + _ASIDE) / _STEP).astype(np.int64)
        found.append(steps[np.lexsort(steps.T[::-1])])
    return found


def _bases(piece: Piece, turned_round: bool) -> list[Frame | None]:
    """Frames that every piece bent like this one has in the same places."""
    if not piece.corners:
        return [None]
    if piece.is_ring:  # it could have begun with any of its straight parts
        found = []
        corners = [np.array(p) for p in piece.corners]
        for k, frame in enumerate(piece.frames[:-1]):
            middle = (corners[k - 1] + corners[k]) / 2
            found.append(Frame(tuple(float(c) for c in middle), frame.x, frame.y, frame.z))
        return found
    first, last = piece.frames[0], piece.frames[-1]
    return [Frame(piece.corners[-1], last.x, last.y, last.z) if turned_round else Frame(piece.corners[0], first.x, first.y, first.z)]
