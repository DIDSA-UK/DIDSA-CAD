"""Which finished pieces are the same, for the cut list: the same shape to 0.1 mm, whichever way round they lie in the frame.

The key is made from the corners of the solid, the middles of its edges and its volume, in the piece's own frame: the least of what they give
for every way the section can lie on itself and for both ways round. A round section has no corners and can be turned by any angle, so there
the places where its fibres begin and end are used, turned so that something the piece has (a cut that leans, a bend) points along x.

A left hand and a right hand piece differ; the key of a piece's mirror image can be asked for."""

from __future__ import annotations

import hashlib
import math
from typing import TYPE_CHECKING, Iterable, Sequence

import numpy as np
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Ellipse, GeomAbs_Line
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_VERTEX
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.fabrication.joints import BentCope, Cut, Plane, starts_at, starts_at_cope
from app.fabrication.placement import Frame
from app.fabrication.section_shape import Circle, Outline

if TYPE_CHECKING:
    from app.fabrication.build import Piece

_STEP = 0.1
_ASIDE = 0.0137  # sizes people use, and halves of them, do not fall on the edge between two steps


def leans(first: Frame, last: Frame, start_cuts: Iterable[Cut], end_cuts: Iterable[Cut], frames: Sequence[Frame]) -> list[float]:
    """The directions round a round section that something points in: a cut, or the way it is bent. One, if nothing does."""
    found = []
    for frame, cuts in ((first, start_cuts), (last, end_cuts)):
        for cut in cuts:
            way = frame.turned_into(cut.normal if isinstance(cut, Plane) else cut.frame.z)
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
    starts = [starts_at(out, cut, there) if isinstance(cut, Plane) else starts_at_cope(out, cut, there) for cut in cuts if not isinstance(cut, BentCope)]
    return sign * np.max(starts, axis=0)


def tip(outline: Outline, frame: Frame, cuts: Sequence[Cut], at_start: bool) -> float:
    """How far the end of a member reaches past `frame.at`."""
    if len(cuts) == 1 and isinstance(cuts[0], Plane):
        nx, ny, nz = frame.turned_into(cuts[0].normal)
        x, y, z = frame.local(cuts[0].point)
        return (outline.support(-nx, -ny) + nx * x + ny * y + nz * z) / abs(nz)
    z = fibres(frame, cuts, outline.samples, at_start)
    return float(-z.min() if at_start else z.max())


def shape_key(piece: Piece, mirrored: bool) -> str:
    outline = piece.outline
    if outline.is_round:
        angles = leans(piece.frames[0], piece.frames[-1], piece.start_cuts, piece.end_cuts, piece.frames)
        keys = []
        for angle in angles:
            points = _round_points(piece, angle)
            c, s = math.cos(angle), math.sin(angle)
            back = np.array([[c, s], [-s, c]])
            for matrix in (back, np.diag([1.0, -1.0]) @ back):
                keys += _keys(piece, points, matrix, np.zeros(2), mirrored)
    else:
        points = _path(piece) if piece.is_ring else _corner_points(piece)
        keys = [key for matrix, shift in outline.symmetries for key in _keys(piece, points, matrix, shift, mirrored)]
    least = min(keys, key=lambda key: key.tolist())
    size = math.floor((piece.volume / outline.area + _ASIDE) / _STEP)
    radii = sorted(round(r, 1) for r in piece.radii)
    return hashlib.sha1(least.tobytes() + repr((size, radii)).encode()).hexdigest()[:20]


def _keys(piece: Piece, points: np.ndarray, matrix: np.ndarray, shift: np.ndarray, mirrored: bool) -> list[np.ndarray]:
    """The points as they lie when the section is laid on itself by `matrix`. A mirror image of the section is the same piece turned end for
    end; for the mirror image of the piece it is the other way about."""
    turned_round = (np.linalg.det(matrix) < 0) != mirrored
    found = []
    for frame in _bases(piece, turned_round):
        local = (points - np.array(frame.at)) @ frame.axes.T
        z = -local[:, 2] if turned_round else local[:, 2]
        if not piece.corners:
            z = z - z.min()
        laid = np.column_stack([local[:, :2] @ matrix.T + shift, z])
        steps = np.floor((laid + _ASIDE) / _STEP).astype(np.int64)
        found.append(steps[np.lexsort(steps.T[::-1])])
    return found


def _bases(piece: Piece, turned_round: bool) -> list[Frame]:
    """Frames that every piece like this one has in the same places."""
    if not piece.corners:
        return [piece.frames[0]]
    if piece.is_ring:  # it could have begun with any of its straight parts
        found = []
        corners = [np.array(p) for p in piece.corners]
        for k, frame in enumerate(piece.frames[:-1]):
            middle = (corners[k - 1] + corners[k]) / 2
            found.append(Frame(tuple(float(c) for c in middle), frame.x, frame.y, frame.z))
        return found
    first, last = piece.frames[0], piece.frames[-1]
    return [last if turned_round else Frame(piece.corners[0], first.x, first.y, first.z)]


def _path(piece: Piece) -> np.ndarray:
    return np.array(piece.corners)


def _corner_points(piece: Piece) -> np.ndarray:
    """Corners, and the middles of straight and round edges. Where two round faces meet, the edge is only as exact as the kernel's
    approximation of it, and its ends say enough."""
    points = []
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(piece.solid, TopAbs_VERTEX, found)
    for i in range(1, found.Size() + 1):
        points.append(BRep_Tool.Pnt(topods.Vertex(found.FindKey(i))))
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(piece.solid, TopAbs_EDGE, edges)
    for i in range(1, edges.Size() + 1):
        edge = topods.Edge(edges.FindKey(i))
        if BRep_Tool.Degenerated(edge):
            continue
        curve = BRepAdaptor_Curve(edge)
        if curve.GetType() in (GeomAbs_Line, GeomAbs_Circle, GeomAbs_Ellipse):
            points.append(curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2))
    return np.array([(p.X(), p.Y(), p.Z()) for p in points])


def _round_points(piece: Piece, angle: float) -> np.ndarray:
    """Where the fibres of a round section begin and end, at angles that lie evenly to both sides of `angle`; and where it is bent."""
    found = [np.array(piece.corners)] if piece.corners else []
    if not piece.is_ring:
        turns = angle + math.radians(7.5) + np.arange(24) * math.radians(15)
        circles = [loop for loop in piece.outline.loops if isinstance(loop, Circle)]
        flat = np.vstack([np.column_stack([np.cos(turns), np.sin(turns)]) * circle.d / 2 for circle in circles])
        for frame, cuts, at_start in ((piece.frames[0], piece.start_cuts, True), (piece.frames[-1], piece.end_cuts, False)):
            z = fibres(frame, cuts, flat, at_start)
            found.append(frame.points(flat) + z[:, None] * frame.axes[2])
    return np.vstack(found)
