"""The curve a sketch Text follows: joined Lines, Arcs, Circles, Ellipses, EllipseArcs and Splines as one path, measured along its length.
No OCCT. `placed_text` is the entry: how a Text of a Sketch is to be laid out (`app.sketch.text_layout`), and where."""

import math
from bisect import bisect_right
from dataclasses import dataclass, replace
from functools import cached_property, lru_cache

from app.sketch.models import Arc, Circle, Ellipse, EllipseArc, Line, Sketch, SketchEntity, Spline, TextEntity
from app.sketch.text_layout import Point2, TextStyle

# Ends this near each other (mm) are joined: a Point both curves have, or two that the solver holds together.
_JOINED = 1e-4
_SHORTEST = 1e-9

# How far (mm) a line that stands for a whole axis of the part goes each way.
_AXIS_REACH = 1e6

# How exactly lengths along an ellipse or a spline are measured (mm).
_MEASURED = 1e-7
_NODES = tuple(
    (sign * node, weight)
    for node, weight in ((0.0, 0.5688888888888889), (0.5384693101056831, 0.4786286704993665), (0.9061798459386640, 0.2369268850561891))
    for sign in ((1, -1) if node else (1,))
)  # Gauss-Legendre, 5 points


class _Curve:
    """One smooth curve, run from its start to its end. `at` gives the place at a distance from the start, and which way the curve runs there
    (radians); `nearest` the distance along it of the place nearest to a point, and how far apart the two are."""

    length: float

    def at(self, distance: float) -> tuple[float, float, float]:
        raise NotImplementedError

    def nearest(self, x: float, y: float) -> tuple[float, float]:
        raise NotImplementedError

    def reversed(self) -> "_Curve":
        raise NotImplementedError

    def end(self, *, last: bool) -> Point2:
        return self.at(self.length if last else 0.0)[:2]


@dataclass(frozen=True)
class _Straight(_Curve):
    x0: float
    y0: float
    x1: float
    y1: float

    @cached_property
    def length(self) -> float:
        return math.hypot(self.x1 - self.x0, self.y1 - self.y0)

    def at(self, distance: float) -> tuple[float, float, float]:
        t = distance / self.length
        dx, dy = self.x1 - self.x0, self.y1 - self.y0
        return self.x0 + dx * t, self.y0 + dy * t, math.atan2(dy, dx)

    def nearest(self, x: float, y: float) -> tuple[float, float]:
        along = ((x - self.x0) * (self.x1 - self.x0) + (y - self.y0) * (self.y1 - self.y0)) / self.length
        along = min(max(along, 0.0), self.length)
        return along, math.dist(self.at(along)[:2], (x, y))

    def reversed(self) -> "_Straight":
        return _Straight(self.x1, self.y1, self.x0, self.y0)


@dataclass(frozen=True)
class _Round(_Curve):
    """Part or all of a circle. `sweep` is negative where it runs clockwise."""

    x: float
    y: float
    radius: float
    start: float
    sweep: float

    @cached_property
    def length(self) -> float:
        return self.radius * abs(self.sweep)

    def at(self, distance: float) -> tuple[float, float, float]:
        angle = self.start + math.copysign(distance / self.radius, self.sweep)
        return (
            self.x + self.radius * math.cos(angle),
            self.y + self.radius * math.sin(angle),
            angle + math.copysign(math.pi / 2, self.sweep),
        )

    def nearest(self, x: float, y: float) -> tuple[float, float]:
        out = math.hypot(x - self.x, y - self.y)
        # At the centre everywhere is as near: then the place where text stands upright, the top or, run the other way, the foot.
        angle = math.atan2(y - self.y, x - self.x) if out > _SHORTEST else -math.copysign(math.pi / 2, self.sweep)
        turned = math.copysign(1.0, self.sweep) * (angle - self.start) % math.tau
        if turned <= abs(self.sweep):
            return turned * self.radius, abs(out - self.radius)
        return min(((along, math.dist(self.at(along)[:2], (x, y))) for along in (0.0, self.length)), key=lambda found: found[1])

    def reversed(self) -> "_Round":
        return replace(self, start=self.start + self.sweep, sweep=-self.sweep)


class _Measured(_Curve):
    """A curve whose length has no formula: `point` and `velocity` at a parameter from 0 to 1, and a table of the lengths between."""

    def point(self, t: float) -> Point2:
        raise NotImplementedError

    def velocity(self, t: float) -> Point2:
        raise NotImplementedError

    def length_between(self, t0: float, t1: float) -> float:
        half, middle = (t1 - t0) / 2, (t0 + t1) / 2
        return half * sum(weight * math.hypot(*self.velocity(middle + half * node)) for node, weight in _NODES)

    @property
    def _table(self) -> tuple[list[float], list[float]]:
        return _length_table(self)

    @cached_property
    def length(self) -> float:
        return self._table[1][-1]

    def _parameter(self, distance: float) -> float:
        parameters, lengths = self._table
        i = min(max(bisect_right(lengths, distance), 1), len(lengths) - 1)
        start, low, high = parameters[i - 1], parameters[i - 1], parameters[i]
        wanted = distance - lengths[i - 1]
        step = lengths[i] - lengths[i - 1]
        t = low + (high - low) * min(max(wanted / step, 0.0), 1.0) if step else low
        for _ in range(60):  # Newton's method, kept between two parameters it must lie between. A few turns do
            off = self.length_between(start, t) - wanted
            if abs(off) < _MEASURED:
                break
            low, high = (low, t) if off > 0 else (t, high)
            speed = math.hypot(*self.velocity(t))
            t = t - off / speed if speed else low
            if not low < t < high:
                t = (low + high) / 2
        return t

    def _direction(self, t: float) -> float:
        dx, dy = self.velocity(t)
        if math.hypot(dx, dy) < _SHORTEST:  # stands still here (a handle on its Point): the way from just before to just after
            (x0, y0), (x1, y1) = self.point(max(t - 1e-4, 0.0)), self.point(min(t + 1e-4, 1.0))
            dx, dy = x1 - x0, y1 - y0
        return math.atan2(dy, dx)

    def at(self, distance: float) -> tuple[float, float, float]:
        t = self._parameter(distance)
        return *self.point(t), self._direction(t)

    def nearest(self, x: float, y: float) -> tuple[float, float]:
        def apart(t: float) -> float:
            return math.dist(self.point(t), (x, y))

        def refined(i: int) -> float:
            low, high = max(i - 1, 0) / steps, min(i + 1, steps) / steps
            while high - low > 1e-10:
                third = (high - low) / 3
                if apart(low + third) <= apart(high - third):
                    high -= third
                else:
                    low += third
            return (low + high) / 2

        steps = 128
        far = [math.inf, *(apart(i / steps) for i in range(steps + 1)), math.inf]
        dips = [refined(i) for i in range(steps + 1) if far[i] >= far[i + 1] <= far[i + 2]]
        least = min(map(apart, dips))
        # Of places as near as each other (from the centre of an ellipse, the ends of its short axis) the one where text stands upright.
        t = max((t for t in dips if apart(t) < least + 1e-6), key=lambda t: round(math.cos(self._direction(t)), 6))
        parameters, lengths = self._table
        i = min(bisect_right(parameters, t), len(parameters) - 1)
        return lengths[i - 1] + self.length_between(parameters[i - 1], t), apart(t)


@lru_cache(maxsize=512)  # a text asks for its path once per outline
def _length_table(curve: _Measured) -> tuple[list[float], list[float]]:
    """Parameters of `curve`, and its length up to each. Finer where it turns sharply or slows down."""
    parameters, lengths = [0.0], [0.0]

    def measure(t0: float, t1: float, rough: float, halvings: int) -> None:
        middle = (t0 + t1) / 2
        first, second = curve.length_between(t0, middle), curve.length_between(middle, t1)
        if halvings and abs(first + second - rough) > _MEASURED / 64:
            measure(t0, middle, first, halvings - 1)
            measure(middle, t1, second, halvings - 1)
        else:
            parameters.append(t1)
            lengths.append(lengths[-1] + first + second)

    for i in range(16):
        measure(i / 16, (i + 1) / 16, curve.length_between(i / 16, (i + 1) / 16), 20)
    return parameters, lengths


@dataclass(frozen=True)
class _Elliptic(_Measured):
    """Part or all of an ellipse. `start` and `sweep` are of its own angle (`EllipseArc.local_angle`), negative where it runs clockwise."""

    x: float
    y: float
    major: float
    minor: float
    rotation: float
    start: float
    sweep: float

    def _turned(self, u: float, v: float) -> Point2:
        cos, sin = math.cos(self.rotation), math.sin(self.rotation)
        return u * cos - v * sin, u * sin + v * cos

    def point(self, t: float) -> Point2:
        angle = self.start + self.sweep * t
        dx, dy = self._turned(self.major * math.cos(angle), self.minor * math.sin(angle))
        return self.x + dx, self.y + dy

    def velocity(self, t: float) -> Point2:
        angle = self.start + self.sweep * t
        return self._turned(-self.sweep * self.major * math.sin(angle), self.sweep * self.minor * math.cos(angle))

    def reversed(self) -> "_Elliptic":
        return replace(self, start=self.start + self.sweep, sweep=-self.sweep)


@dataclass(frozen=True)
class _Cubic(_Measured):
    """One segment of a Spline: a cubic Bézier curve."""

    points: tuple[Point2, Point2, Point2, Point2]

    def point(self, t: float) -> Point2:
        s = 1 - t
        weights = (s * s * s, 3 * s * s * t, 3 * s * t * t, t * t * t)
        return sum(w * p[0] for w, p in zip(weights, self.points)), sum(w * p[1] for w, p in zip(weights, self.points))

    def velocity(self, t: float) -> Point2:
        s = 1 - t
        weights = (3 * s * s, 6 * s * t, 3 * t * t)
        steps = [(x1 - x0, y1 - y0) for (x0, y0), (x1, y1) in zip(self.points, self.points[1:])]
        return sum(w * d[0] for w, d in zip(weights, steps)), sum(w * d[1] for w, d in zip(weights, steps))

    def reversed(self) -> "_Cubic":
        return _Cubic(self.points[::-1])


@dataclass(frozen=True)
class TextPath:
    """Curves end to end. Two that are equal are the same path in the same place, so this can be part of a cache's key."""

    curves: tuple[_Curve, ...]
    closed: bool

    @cached_property
    def _starts(self) -> list[float]:
        starts = [0.0]
        for curve in self.curves:
            starts.append(starts[-1] + curve.length)
        return starts

    @property
    def length(self) -> float:
        return self._starts[-1]

    def at(self, distance: float) -> tuple[float, float, float]:
        """`(x, y, direction)`. Round and round a closed path; straight on past an end of an open one."""
        if self.closed:
            distance %= self.length
        on_it = min(max(distance, 0.0), self.length)
        i = min(bisect_right(self._starts, on_it), len(self.curves)) - 1
        x, y, direction = self.curves[i].at(on_it - self._starts[i])
        beyond = distance - on_it
        return x + beyond * math.cos(direction), y + beyond * math.sin(direction), direction

    def nearest(self, x: float, y: float) -> float:
        """How far along the path the place nearest to a point is."""
        found = [(apart, start + along) for curve, start in zip(self.curves, self._starts) for along, apart in (curve.nearest(x, y),)]
        return min(found, key=lambda place: place[0])[1]


def _curves_of(entity: SketchEntity | None, sketch: Sketch, origin: Point2) -> tuple[_Curve, ...]:
    """`entity` as curves end to end, seen from `origin`: none if it is no curve, or has shrunk to a point. A Line and a Spline run from their
    start to their end. What goes round a centre runs clockwise, so that text on it stands on the outside."""
    points = sketch.points

    def place(point_id: str) -> Point2:
        return points[point_id].x - origin[0], points[point_id].y - origin[1]

    curves: tuple[_Curve, ...] = ()
    if isinstance(entity, Line):
        (x0, y0), (x1, y1) = place(entity.start_point_id), place(entity.end_point_id)
        if entity.id in sketch.world_axis_line_ids:  # stands for the whole axis, both ways from the origin
            dx, dy = (x1 - x0) / entity.length(points) * _AXIS_REACH, (y1 - y0) / entity.length(points) * _AXIS_REACH
            x0, y0, x1, y1 = x0 - dx, y0 - dy, x0 + dx, y0 + dy
        curves = (_Straight(x0, y0, x1, y1),)
    elif isinstance(entity, (Circle, Arc)):
        (x, y), radius = place(entity.center_point_id), entity.radius(points)

        def angle(point_id: str) -> float:
            px, py = place(point_id)
            return math.atan2(py - y, px - x)

        if isinstance(entity, Circle):
            curves = (_Round(x, y, radius, angle(entity.radius_point_id), -math.tau),)
        else:
            start = angle(entity.start_point_id)
            curves = (_Round(x, y, radius, start, (angle(entity.end_point_id) - start) % math.tau or math.tau).reversed(),)
    elif isinstance(entity, (Ellipse, EllipseArc)):
        x, y = place(entity.center_point_id)
        major, minor = entity.major_radius(points), entity.minor_radius(points)
        if min(major, minor) < _SHORTEST:
            return ()
        shape = _Elliptic(x, y, major, minor, entity.rotation(points), 0.0, -math.tau)
        if isinstance(entity, EllipseArc):
            start = entity.local_angle(points, entity.start_point_id)
            sweep = (entity.local_angle(points, entity.end_point_id) - start) % math.tau or math.tau
            shape = replace(shape, start=start, sweep=sweep).reversed()
        curves = (shape,)
    elif isinstance(entity, Spline):
        curves = tuple(_Cubic(tuple(place(point_id) for point_id in segment)) for segment in entity.segments())
    return tuple(curve for curve in curves if curve.length > _SHORTEST)


def _reversed(curves: tuple[_Curve, ...]) -> tuple[_Curve, ...]:
    return tuple(curve.reversed() for curve in reversed(curves))


def _is_closed(curves: tuple[_Curve, ...]) -> bool:
    gap = math.dist(curves[0].end(last=False), curves[-1].end(last=True))
    return gap < min(_JOINED, 0.01 * sum(curve.length for curve in curves))


def _joined(pieces: list[tuple[_Curve, ...]]) -> tuple[_Curve, ...] | None:
    """`pieces` end to end, each turned round if need be: the first only if the second does not join its end."""
    if len(pieces) > 1 and any(_is_closed(piece) for piece in pieces):
        return None
    for path in (pieces[0], _reversed(pieces[0])):
        for piece in pieces[1:]:
            end = path[-1].end(last=True)
            way = next((way for way in (piece, _reversed(piece)) if math.dist(way[0].end(last=False), end) < _JOINED), None)
            if way is None:
                break
            path += way
        else:
            return path
    return None


def path_of(sketch: Sketch, text: TextEntity) -> TextPath | None:
    """The path `text` follows, as its curves are now, seen from its anchor Point. None if it follows none, or if one of its curves is gone or
    no longer joined to the next: the text is then straight."""
    entity_ids = text.path_entity_ids
    if not entity_ids or len(set(entity_ids)) < len(entity_ids):
        return None
    anchor = sketch.points[text.anchor_point_id]
    pieces = [_curves_of(sketch.entities.get(entity_id), sketch, (anchor.x, anchor.y)) for entity_id in entity_ids]
    if not all(pieces):
        return None
    curves = _joined(pieces)
    if curves is None:
        return None
    return TextPath(_reversed(curves) if text.path_reversed else curves, _is_closed(curves))


def place_on_path(sketch: Sketch, text: TextEntity) -> tuple[str, float, float] | None:
    """Where on its path `text` is, in the sketch, and the id of the curve that is part of: what its anchor can be put on and pinned to."""
    path = path_of(sketch, text)
    if path is None:
        return None
    anchor = sketch.points[text.anchor_point_id]
    x, y, _ = path.at(path.nearest(0.0, 0.0))

    def apart(entity_id: str) -> float:
        return min(curve.nearest(x, y)[1] for curve in _curves_of(sketch.entities[entity_id], sketch, (anchor.x, anchor.y)))

    return min(text.path_entity_ids, key=apart), anchor.x + x, anchor.y + y


def follow_trimmed(sketch: Sketch, old_id: str, new_ids: list[str], click: tuple[float, float], ends: tuple[Point2, Point2] | None = None) -> None:
    """A trim has put the curves `new_ids` in the place of `old_id`: the Texts on that one go over to the new one, or they would be straight. Of
    the two halves of a line, whose start and end `ends` were, to the one that is joined to the Text's other curves, or else to the one on its
    anchor's side of `click`. The app has the same rule (`_staysOnFirstHalf` in sketch_controller.dart)."""
    for text in sketch.texts():
        if old_id not in text.path_entity_ids:
            continue
        paths = [[new_id if entity_id == old_id else entity_id for entity_id in text.path_entity_ids] for new_id in new_ids]
        chosen = paths[0]
        if len(paths) == 2 and ends is not None:
            joined = [path_of(sketch, replace(text, path_entity_ids=path)) is not None for path in paths]
            if joined[0] != joined[1]:
                chosen = paths[joined.index(True)]
            else:
                (x0, y0), (x1, y1) = ends
                anchor = sketch.points[text.anchor_point_id]
                on_first = (anchor.x - click[0]) * (x1 - x0) + (anchor.y - click[1]) * (y1 - y0) < 0
                chosen = paths[0 if on_first else 1]
        text.path_entity_ids = chosen


@dataclass(frozen=True)
class PlacedText:
    """`style`: what `app.sketch.text_layout.lay_out` needs, any path included. `(x, y)`: where the anchor is in the sketch. `rotation_degrees`:
    how far the laid out text is then turned about it."""

    style: TextStyle
    x: float
    y: float
    rotation_degrees: float


def placed_text(sketch: Sketch, text: TextEntity) -> PlacedText:
    anchor, path = sketch.points[text.anchor_point_id], path_of(sketch, text)
    if path is None:
        return PlacedText(text.style(), anchor.x, anchor.y, text.rotation_degrees)
    spread = text.path_spread and not sketch.world_axis_line_ids.intersection(text.path_entity_ids)  # an axis has no length to share out
    return PlacedText(replace(text.style(), path=path, path_spread=spread), anchor.x, anchor.y, 0.0)
