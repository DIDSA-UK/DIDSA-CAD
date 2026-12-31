"""The edges of a flat wire as the straight lines and arcs of a section's outline. Lines and arcs of circles are taken as they are; every other
curve (a spline, an ellipse, the outline of a letter) is followed by arcs, none further than `WITHIN` from it."""

from __future__ import annotations

import math

from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepTools import BRepTools_WireExplorer
from OCC.Core.GeomAbs import GeomAbs_Circle, GeomAbs_Line
from OCC.Core.gp import gp_Pnt, gp_Vec
from OCC.Core.TopAbs import TopAbs_REVERSED
from OCC.Core.TopoDS import TopoDS_Wire

from app.fabrication.section_shape import InvalidSection, Seg

WITHIN = 0.01  # mm
_AIM = 0.008  # mm: a little inside `WITHIN`, since only points of the curve are measured
_STRAIGHT = 1e-5  # mm: an arc that bulges no more than about a quarter of this is a line
_SHORTEST = 0.005  # mm: a piece of a curve this short is taken as straight
_MOST = 1000  # sides of one wire


def sides_of(wire: TopoDS_Wire) -> list[Seg]:
    """In order round the wire, which lies in the plane z = 0."""
    sides: list[Seg] = []
    explorer = BRepTools_WireExplorer(wire)
    while explorer.More():
        edge = explorer.Current()
        if not BRep_Tool.Degenerated(edge):
            sides += _sides_of_edge(BRepAdaptor_Curve(edge), explorer.Orientation() == TopAbs_REVERSED)
        if len(sides) > _MOST:
            raise InvalidSection("too_complex")
        explorer.Next()
    return sides


def _sides_of_edge(curve: BRepAdaptor_Curve, backwards: bool) -> list[Seg]:
    first, last = curve.FirstParameter(), curve.LastParameter()
    if backwards:
        first, last = last, first

    def point(u: float) -> tuple[float, float]:
        p = curve.Value(u)
        return p.X(), p.Y()

    if curve.GetType() == GeomAbs_Line:
        return [Seg(point(first), point(last))]
    if curve.GetType() == GeomAbs_Circle:
        # Two or more arcs for more than half a turn, so that each has a chord.
        count = max(1, math.ceil(abs(last - first) / math.pi - 1e-9))
        at = [first + (last - first) * i / count for i in range(count + 1)]
        return [Seg(point(a), point(b), point((a + b) / 2)) for a, b in zip(at, at[1:])]

    def way(u: float) -> tuple[float, float]:
        """Which way the outline runs at `u`."""
        p, v = gp_Pnt(), gp_Vec()
        curve.D1(u, p, v)
        x, y = v.X(), v.Y()
        length = math.hypot(x, y)
        if length > 1e-7:
            return (x / length, y / length) if not backwards else (-x / length, -y / length)
        # A curve whose handle lies on its end has no speed there: the way to a point just beside it.
        step = (last - first) * 1e-5
        a, b = (point(u), point(u + step)) if abs(u - first) <= abs(u - last) else (point(u - step), point(u))
        x, y = b[0] - a[0], b[1] - a[1]
        length = math.hypot(x, y) or 1.0
        return x / length, y / length

    sides: list[Seg] = []

    def follow(a: float, b: float, depth: int) -> None:
        start, end = point(a), point(b)
        if math.dist(start, end) < _SHORTEST and math.dist(start, point((a + b) / 2)) < _SHORTEST:
            if math.dist(start, end) > 1e-6:
                sides.append(Seg(start, end))
            return
        found = _biarc(start, way(a), end, way(b))
        samples = [point(a + (b - a) * i / 32) for i in range(33)]
        if found is not None and _follows(found, samples):
            sides.extend(found)
        elif depth >= 24:
            raise InvalidSection("too_complex")
        else:
            follow(a, (a + b) / 2, depth + 1)
            follow((a + b) / 2, b, depth + 1)
        if len(sides) > _MOST:
            raise InvalidSection("too_complex")

    # In quarters to begin with: an S or a loop must not be judged by its ends alone.
    at = [first + (last - first) * i / 4 for i in range(5)]
    for a, b in zip(at, at[1:]):
        follow(a, b, 0)
    return sides


def _biarc(p0, t0, p1, t1) -> list[Seg] | None:
    """Two arcs from `p0` to `p1` that leave along `t0`, arrive along `t1` and meet without a corner. None when there is no such pair."""
    vx, vy = p1[0] - p0[0], p1[1] - p0[1]
    square = vx * vx + vy * vy
    if square < 1e-12:
        return None
    across = 2 * (1 - (t0[0] * t1[0] + t0[1] * t1[1]))
    along = vx * (t0[0] + t1[0]) + vy * (t0[1] + t1[1])
    if across > 1e-10:
        d = (-along + math.sqrt(along * along + across * square)) / across
    elif along > 0:
        d = square / (2 * along)
    else:
        return None
    if not d > 1e-9:
        return None
    meet = ((p0[0] + p1[0] + d * (t0[0] - t1[0])) / 2, (p0[1] + p1[1] + d * (t0[1] - t1[1])) / 2)
    one, two = _arc(p0, t0, meet), _arc(p1, (-t1[0], -t1[1]), meet)
    if one is None or two is None:
        return None
    return [one, two.reversed()]


def _arc(p, t, q) -> Seg | None:
    """From `p`, leaving along `t`, to `q`."""
    cx, cy = q[0] - p[0], q[1] - p[1]
    chord = math.hypot(cx, cy)
    if chord < 1e-6:
        return None
    ux, uy = cx / chord, cy / chord
    lean = math.atan2(t[0] * uy - t[1] * ux, t[0] * ux + t[1] * uy)  # from the way it leaves to the chord; the arc turns twice this
    if abs(lean) > math.pi * 0.9:
        return None
    if abs(lean) * chord < _STRAIGHT:
        return Seg(p, q)
    half, out = -lean / 2, chord / (2 * math.cos(lean / 2))
    c, s = math.cos(half), math.sin(half)
    return Seg(p, q, (p[0] + (c * ux - s * uy) * out, p[1] + (s * ux + c * uy) * out))


def _follows(sides: list[Seg], samples: list[tuple[float, float]]) -> bool:
    """Whether the curve through `samples` and the sides stay within reach of each other, both ways."""
    if any(min(_distance(side, p) for side in sides) > _AIM for p in samples):
        return False
    chords = list(zip(samples, samples[1:]))
    for side in sides:
        for part in (0.25, 0.5, 0.75):
            p = side.at(part)[0]
            if min(_to_chord(a, b, p) for a, b in chords) > _AIM:
                return False
    return True


def _distance(side: Seg, p) -> float:
    if side.mid is None:
        return _to_chord(side.start, side.end, p)
    (cx, cy), r, angle = side.arc
    begin = math.atan2(side.start[1] - cy, side.start[0] - cx)
    turned = (math.atan2(p[1] - cy, p[0] - cx) - begin) * (1 if angle > 0 else -1) % (2 * math.pi)
    if turned <= abs(angle):
        return abs(math.hypot(p[0] - cx, p[1] - cy) - r)
    return min(math.dist(p, side.start), math.dist(p, side.end))


def _to_chord(a, b, p) -> float:
    dx, dy = b[0] - a[0], b[1] - a[1]
    square = dx * dx + dy * dy
    t = 0.0 if square == 0 else max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / square))
    return math.hypot(p[0] - a[0] - t * dx, p[1] - a[1] - t * dy)
