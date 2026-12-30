"""From a meeting and a choice to the cuts at each end (docs/fabrications-worker-briefs.md, "Joints"). All of it is geometry of lines and
outlines: nothing is built here, so a corner is worked out in about a millisecond and what each cut is made by is known before the kernel
starts.

`settle` does one meeting. Its `Body`s are placed relative to the meeting's point, so the same corner somewhere else is the same call.
A body is finished one after the other; a later one is cut back against the finished ones, and only where it reaches them:

- on a flat face by the plane of that face (`Plane`), however wide the end is;
- on anything else by the outline of the other member (`Cope`), a tube's filled, grown by the gap. A cope also ends at the middle of what
  the line runs into, so that nothing is left inside a tube or behind it.

Whether the line meets a flat is judged by the line itself and, if that runs into a corner or past the section (a frame drawn along the tops
of its beams), by the middle of the section."""

from __future__ import annotations

import itertools
import math
from dataclasses import dataclass, field, replace
from functools import lru_cache

import numpy as np

from app.fabrication.cache import Cache
from app.fabrication.placement import NEAR, Frame, carried, unit
from app.fabrication.section_shape import Outline, falls_on
from app.sketch3d.models import Vec, add, dot, sub, times

KINDS = ("mitre", "through", "flat", "cope", "bend", "open")
ALIKE = 0.1  # mm: outlines nearer than this at a corner are alike
SHARP = 20.0  # degrees
_LEAST_SIN = math.sin(math.radians(5))  # at a smaller angle two members count as running along each other
_LEAST_TURN = math.cos(math.radians(0.5))
_LEAST_FACING = math.sin(math.radians(10))  # a face hit at a smaller angle than this is not landed on
_O: Vec = (0.0, 0.0, 0.0)


@dataclass(frozen=True)
class Plane:
    """Takes off the side `normal` points to. `role`: `square`, `mitre`, `flat`, or `middle` (the end of a cope)."""

    point: Vec
    normal: Vec
    role: str

    def moved(self, by: Vec) -> Plane:
        return replace(self, point=add(self.point, by))


@dataclass(frozen=True)
class Cope:
    """Takes off the inside of `outline` along the z of `frame` from `low` to `high`, less what its own `planes` take off. `instead`: the flat
    cut to use if the kernel fails. `lands`: the line of the member runs into it, so that where its own ends are makes no difference."""

    outline: Outline
    frame: Frame
    low: float
    high: float
    planes: tuple[Plane, ...] = ()
    instead: Plane | None = None
    lands: bool = True

    def moved(self, by: Vec) -> Cope:
        instead = self.instead.moved(by) if self.instead else None
        frame = replace(self.frame, at=add(self.frame.at, by))
        return replace(self, frame=frame, planes=tuple(p.moved(by) for p in self.planes), instead=instead)


@dataclass(frozen=True)
class BentCope:
    """Takes off the inside of a bent member: `outline` carried from `start` round the corner `turn_at` to `finish`."""

    outline: Outline
    frame: Frame  # at `start`
    turn_at: Vec
    finish: Vec
    radius: float
    instead: Plane | None = None

    def moved(self, by: Vec) -> BentCope:
        frame = replace(self.frame, at=add(self.frame.at, by))
        return replace(self, frame=frame, turn_at=add(self.turn_at, by), finish=add(self.finish, by))


Cut = Plane | Cope | BentCope


@dataclass(frozen=True)
class Body:
    """A member at a meeting: `out` points from the meeting along it. One that passes has `ended` False. `frame.at` is the middle of its
    section beside the meeting's point, which is 0,0,0. `bend`: the corner it goes round there, if it does."""

    outline: Outline
    frame: Frame
    out: Vec
    ended: bool = True
    bend: BentCope | None = None

    @property
    def key(self) -> tuple:
        frame = self.frame
        numbers = [round(c, 7) + 0.0 for v in (frame.x, frame.y, frame.z, self.out) for c in v] + [round(c, 5) + 0.0 for c in frame.at]
        bend = self.bend
        round_it = bend and (bend.radius, *(round(c, 5) + 0.0 for v in (bend.frame.at, bend.turn_at, bend.finish) for c in v))
        return self.outline.key, tuple(numbers), self.ended, round_it


@dataclass(frozen=True)
class Asked:
    """A choice as it applies to one meeting: `named` are the places of its members in the list of ends, then in that of the passing ones."""

    kind: str
    ends: tuple[int, ...]
    passing: tuple[int, ...]
    order: tuple[tuple[str, int], ...] = ()  # ("end" or "on", place)


@dataclass
class Settled:
    """`ends`: the cuts of each end. `split`: for each passing member None, or the cuts of the piece towards its start and of the other.
    `loose`: ends ("end", place) and pieces ("on", place, 0 or 1) that were not shown to touch another: the kernel has to look."""

    kind: str
    order: tuple[tuple[str, int], ...]
    possible: tuple[str, ...]
    fell_back: bool = False
    ends: list[tuple[Cut, ...]] = field(default_factory=list)
    split: list[tuple[tuple[Cut, ...], tuple[Cut, ...]] | None] = field(default_factory=list)
    sharp: set[tuple[str, int]] = field(default_factory=set)
    loose: list[tuple] = field(default_factory=list)


# --- One end against another ---------------------------------------------------------------------------------------------------------------


@dataclass
class _Work:
    """A body while it is being cut."""

    body: Body
    name: tuple
    cuts: list[Cut] = field(default_factory=list)

    @property
    def planes(self) -> list[Plane]:
        return [cut for cut in self.cuts if isinstance(cut, Plane)]


@dataclass(frozen=True)
class _Landing:
    """Where a body's line runs into another: the place, the outward normal, and the middle of what it runs into."""

    point: Vec
    normal: Vec
    flat: bool
    way: Vec  # square to the other member, into it
    middle: Vec


def _in_space(frame: Frame, flat: tuple[float, float]) -> Vec:
    return add(times(frame.x, flat[0]), times(frame.y, flat[1]))


def along_each_other(e: Body, x: Body) -> bool:
    return math.hypot(dot(e.out, x.frame.x), dot(e.out, x.frame.y)) < _LEAST_SIN


def _way_across(e: Body, x: Body) -> tuple[tuple[float, float], float]:
    """The way `e` comes in, in the plane of the section of `x`, and how much of each millimetre goes that way."""
    wx, wy = -dot(e.out, x.frame.x), -dot(e.out, x.frame.y)
    size = math.hypot(wx, wy)
    return (wx / size, wy / size), size


def _landings(e: Body, x: Body) -> list[_Landing]:
    """By the line of `e`, and by the middle of its section where that is somewhere else. Without those that miss."""
    way, size = _way_across(e, x)
    way3 = _in_space(x.frame, way)
    found = []
    starts = [_O] if math.dist(e.frame.at, _O) < NEAR else [_O, e.frame.at]
    for start in starts:
        crossings = x.outline.crossings(x.frame.local(start)[:2], way)
        if not crossings:
            continue
        first = crossings[0]
        # What it runs into ends at the next crossing; two at one place are the two sides of a corner.
        after = next((c.t for c in crossings[1:] if c.t > first.t + NEAR), first.t)
        there = lambda t: add(start, times(e.out, -t / size))
        normal = _in_space(x.frame, first.normal)
        flat = first.flat and dot(normal, e.out) >= _LEAST_FACING
        found.append(_Landing(there(first.t), normal, flat, way3, there((first.t + after) / 2)))
    return found


def _landing(e: Body, x: Body) -> _Landing | None:
    found = _landings(e, x)
    return next((landing for landing in found if landing.flat), found[0] if found else None)


def _facing(e: Body, x: Body) -> _Landing:
    """For a line that misses `x`: the side of it that faces `e`."""
    way, size = _way_across(e, x)
    start = x.frame.local(_O)[:2]
    t = -x.outline.support(-way[0], -way[1]) - (start[0] * way[0] + start[1] * way[1])
    cx, cy = x.outline.centroid
    middle = (cx - start[0]) * way[0] + (cy - start[1]) * way[1]
    there = lambda t: times(e.out, -t / size)
    way3 = _in_space(x.frame, way)
    return _Landing(there(t), times(way3, -1), False, way3, there(middle))


def _fits_flat(e: Body, x: Body, landing: _Landing) -> bool:
    """Whether `e`, cut by the plane it lands on, stays clear of `x`: nothing of an open section stands out in front of that plane where `e`
    comes in."""
    if x.outline.is_convex:
        return True
    (wx, wy), _ = _way_across(e, x)
    across = (-wy, wx)
    ends = [x.frame.local(tuple(p))[:2] for p in e.frame.points(e.outline.samples)]
    sides = [p[0] * across[0] + p[1] * across[1] for p in ends]
    nx, ny = dot(landing.normal, x.frame.x), dot(landing.normal, x.frame.y)
    hx, hy, _ = x.frame.local(landing.point)
    polygon = x.outline.polygons[0]
    for (a, b), least in (
        ((nx, ny), hx * nx + hy * ny + NEAR),
        (across, min(sides) + NEAR),
        ((-across[0], -across[1]), -max(sides) + NEAR),
    ):
        polygon = _clipped(polygon, a, b, least)
        if len(polygon) < 3:
            return True
    x0, y0 = polygon[:, 0], polygon[:, 1]
    return abs((x0 * np.roll(y0, -1) - np.roll(x0, -1) * y0).sum()) / 2 < NEAR


def _clipped(polygon: np.ndarray, a: float, b: float, least: float) -> np.ndarray:
    """The part of a polygon where a x + b y >= least."""
    kept = []
    height = polygon[:, 0] * a + polygon[:, 1] * b - least
    for i in range(len(polygon)):
        h0, h1 = height[i - 1], height[i]
        if (h0 >= 0) != (h1 >= 0):
            kept.append(polygon[i - 1] + (polygon[i] - polygon[i - 1]) * h0 / (h0 - h1))
        if h1 >= 0:
            kept.append(polygon[i])
    return np.array(kept)


def starts_at(out: Vec, plane: Plane, points: np.ndarray) -> np.ndarray:
    """For points of a section: how far along `out` the fibre through each is cut off by `plane`."""
    return ((np.array(plane.point) - points) @ np.array(plane.normal)) / dot(out, plane.normal)


def _section_points(body: Body) -> np.ndarray:
    return body.frame.points(body.outline.samples)


def _half_spaces(body: Body, planes: list[Plane], grown: float) -> tuple[np.ndarray, np.ndarray]:
    """The body lies within all of n . p <= d."""
    eight, axes = body.outline.eight_sides, body.frame.axes
    normals = eight[:, :2] @ axes[:2]
    reach = eight[:, 2] + normals @ np.array(body.frame.at) + grown
    if not planes:
        return normals, reach
    n = np.array([p.normal for p in planes])
    d = np.array([dot(p.normal, p.point) + grown for p in planes])
    return np.vstack([normals, n]), np.concatenate([reach, d])


@lru_cache(maxsize=64)
def _threes(n: int) -> np.ndarray:
    return np.array(list(itertools.combinations(range(n), 3)))


def _reaches(e: _Work, x: _Work, gap: float) -> bool:
    """Whether they may run into each other (by more than a hair), as they are cut so far. Boxed in with eight sides each, so it can say yes
    of round ones that just miss."""
    if e.body.bend or x.body.bend:
        return True
    n1, d1 = _half_spaces(e.body, e.planes, 0)
    n2, d2 = _half_spaces(x.body, x.planes, gap - NEAR)
    n, d = np.vstack([n1, n2]), np.concatenate([d1, d2])
    i, j, k = _threes(len(n)).T
    jk = np.cross(n[j], n[k])
    size = (n[i] * jk).sum(axis=1)
    keep = np.abs(size) > 1e-9
    i, j, k, jk, size = i[keep], j[keep], k[keep], jk[keep], size[keep]
    corners = (d[i, None] * jk + d[j, None] * np.cross(n[k], n[i]) + d[k, None] * np.cross(n[i], n[j])) / size[:, None]
    return bool(((corners @ n.T) <= d + 1e-6).all(axis=1).any())


def _has(x: _Work, point: Vec, into: Vec) -> bool:
    """Whether the finished `x` is there: a point of its surface, `into` pointing in."""
    if any(dot(sub(point, cut.point), cut.normal) > 2 * NEAR for cut in x.planes):
        return False
    inside = add(point, times(into, 0.05))
    for cut in x.cuts:
        if isinstance(cut, Cope):
            px, py, _ = cut.frame.local(inside)
            if cut.outline.holds(np.array([[px, py]]))[0]:
                return False
    return True


def _parted(one: Body, other: Body, x: Body) -> tuple[Plane, Plane]:
    """For the two halves of a member that `x` cuts in two: the end of each, in the middle of what it runs into there. They come from both
    sides, and what one leaves the other must not fill as well."""
    found = [_landings(half, x) for half in (one, other)]
    k = next((k for k, pair in enumerate(zip(*found)) if pair[0].flat or pair[1].flat), 0)
    first, last = (landings[k] if landings else _facing(half, x) for half, landings in zip((one, other), found))
    # Along the face that it lands on, if there is one: square to the way it comes in would take a corner off an end that lies flat.
    flat = [times(landing.normal, sign) for landing, sign in ((first, -1), (last, 1)) if landing.flat]
    normal = flat[0] if len(flat) == 1 or (flat and dot(*flat) > 1 - 1e-6) else first.way
    at = first.middle, last.middle
    if dot(sub(at[1], at[0]), normal) < 0:
        at = (times(add(*at), 0.5),) * 2
    return Plane(at[0], normal, "middle"), Plane(at[1], times(normal, -1), "middle")


def _cope(e: Body, x: _Work, gap: float, instead: Plane, lands: bool) -> Cope:
    """The tool is as long as `e` is wide where it goes through, and ends where `x` ends only if that is within reach."""
    body = x.body
    _, size = _way_across(e, body)
    slope = dot(e.out, body.frame.z) / size
    way, _ = _way_across(e, body)
    local = (_section_points(e) - np.array(body.frame.at)) @ body.frame.axes.T
    cx, cy = body.outline.centroid
    # Each fibre of `e` moves `slope` along `x` for every millimetre it goes across; take it where it passes the middle of `x`.
    z = local[:, 2] - slope * ((cx - local[:, 0]) * way[0] + (cy - local[:, 1]) * way[1])
    x0, y0, x1, y1 = body.outline.box
    more = math.hypot(x1 - x0, y1 - y0) * abs(slope) + gap + 5
    low, high = float(z.min()) - more, float(z.max()) + more
    planes: list[Plane] = []
    if body.ended:
        sign = 1 if dot(body.out, body.frame.z) > 0 else -1
        nearest = low if sign > 0 else -high
        points = _section_points(body)
        for plane in x.planes:
            if starts_at(body.out, plane, points).max() > nearest:
                planes.append(replace(plane, point=add(plane.point, times(plane.normal, gap))))
    return Cope(body.outline.grown(gap), body.frame, low, high, tuple(planes), instead, lands)


def _to_centre(cut: BentCope) -> Vec:
    return unit(sub(unit(sub(cut.finish, cut.turn_at)), cut.frame.z))


def _short_cut(cut: BentCope) -> float:
    """How far a bend passes its sharp corner by."""
    turn = math.acos(max(-1.0, min(1.0, dot(cut.frame.z, unit(sub(cut.finish, cut.turn_at))))))
    return cut.radius * (1 / math.cos(turn / 2) - 1)


def _cut_back(e: _Work, x: _Work, gap: float, want: str | None, sharp: set) -> str | None:
    """Cuts `e` where it runs into `x`; gives back how."""
    if x.body.bend is not None:
        cut = replace(x.body.bend, outline=x.body.bend.outline.grown(gap))
        if cut not in e.cuts:  # both ends of the bent piece are here
            level = add(cut.turn_at, times(_to_centre(cut), _short_cut(cut)))
            e.cuts += [Plane(times(e.body.out, dot(level, e.body.out)), times(e.body.out, -1), "middle"), cut]
        return "cope"
    if along_each_other(e.body, x.body):
        if x.body.ended and dot(e.body.out, x.body.out) < 0 and _reaches(e, x, gap):
            tip = _tip(x)
            e.cuts.append(Plane(times(x.body.out, tip - gap), x.body.out, "square"))
            return "flat"
        if dot(e.body.out, x.body.out) > 0 and x.body.ended:
            sharp.add(e.name)
        return None
    if not _reaches(e, x, gap):
        return None
    angle = dot(e.body.out, x.body.out)
    if (angle if x.body.ended else abs(angle)) > math.cos(math.radians(SHARP)):
        sharp.add(e.name)
    landing = _landing(e.body, x.body)
    kind, plane = _by_rule(e.body, x.body, landing, want, gap)
    if landing is not None and x.body.ended and not _has(x, landing.point, times(landing.normal, -1)):
        e.cuts.append(_cope(e.body, x, gap, plane, False))  # it runs into the side of its end: nothing to land on
        return "cope"
    if kind == "flat":
        e.cuts.append(plane)
        return kind
    landing = landing or _facing(e.body, x.body)
    # In an open section it ends along the face it runs into; round a tube, square to the way it comes in.
    along_face = landing.flat and not x.body.outline.is_convex
    e.cuts += [Plane(landing.middle, times(landing.normal, -1) if along_face else landing.way, "middle"), _cope(e.body, x, gap, plane, True)]
    return kind


def _by_rule(e: Body, x: Body, landing: _Landing | None, want: str | None, gap: float) -> tuple[str, Plane]:
    """Flat or cope, and the flat cut there (which for a cope is the one to fall back on)."""
    lands = landing is not None and landing.flat
    if landing is None or dot(landing.normal, e.out) < _LEAST_FACING:
        landing = _facing(e, x)
    plane = Plane(add(landing.point, times(landing.normal, gap)), times(landing.normal, -1), "flat")
    if want == "cope" or (want is None and not lands) or not _fits_flat(e, x, landing):
        return "cope", plane
    return "flat", plane


def _tip(work: _Work) -> float:
    """How far from the meeting the body begins, by its planes."""
    points = _section_points(work.body)
    return float(np.max([starts_at(work.body.out, plane, points) for plane in work.planes], axis=0).min())


def _run_on(work: _Work, others: list[Body]) -> None:
    """Square, on the far side of the widest of the others: far enough for the whole of each of them to land on it, and never short of the
    meeting's point."""
    x = work.body
    ends = [0.0]
    for e in others:
        if along_each_other(e, x):
            continue
        points = _section_points(e)
        landing = _landing(e, x)
        kind, plane = _by_rule(e, x, landing, None, 0)
        if kind == "flat":
            s = starts_at(e.out, plane, points)
        else:
            way, size = _way_across(e, x)
            flat = ((points - np.array(x.frame.at)) @ x.frame.axes.T)[:, :2]
            cx, cy = x.outline.centroid
            t = x.outline.first_hits(flat, way)
            s = -np.where(np.isnan(t), (cx - flat[:, 0]) * way[0] + (cy - flat[:, 1]) * way[1], t) / size
        ends.append(float(((points + s[:, None] * np.array(e.out)) @ np.array(x.out)).min()))
    work.cuts.append(Plane(times(x.out, min(ends)), times(x.out, -1), "square"))


def _bounded(work: _Work) -> None:
    if work.body.ended and not work.planes:
        work.cuts.append(Plane(_O, times(work.body.out, -1), "square"))


def _pruned(work: _Work) -> tuple[Cut, ...]:
    """Without the cuts that take nothing off once the others are made, and without the ends of copes where they make no difference: one cope
    takes the kernel as long as everything else here together. A cope is left out only where every fibre is cut off well before it."""
    points = _section_points(work.body)
    cuts: list[Cut] = list(dict.fromkeys(work.planes))  # of two alike, each would be left out for the other
    for plane in reversed(list(cuts)):
        if len(cuts) > 1 and not _takes_off(work.body, plane, [cut for cut in cuts if cut is not plane]):
            cuts.remove(plane)
    planes = len(cuts)
    starts = [starts_at(work.body.out, plane, points) for plane in cuts]
    nowhere = np.full(len(points), -np.inf)
    by_planes = np.max([nowhere, *starts], axis=0)
    stands_in, without_end = list(starts), list(starts)
    for cut in work.cuts:
        if isinstance(cut, Cope):
            cuts.append(cut)
            first, last = through_cope(work.body.out, cut, points)
            starts.append(first)
            # Only where nothing is left behind it does a cope stand in for another.
            stands_in.append(np.where(last <= by_planes, first, -np.inf) if cut.outline.is_convex else nowhere)
            without_end.append(through_cope(work.body.out, replace(cut, planes=()), points)[0])
    for i in reversed(range(planes, len(cuts))):
        others = np.max([nowhere, *stands_in[:i], *stands_in[i + 1 :]], axis=0)
        if (starts[i] - others).max() <= -0.2:
            del cuts[i], starts[i], stands_in[i], without_end[i]
        elif cuts[i].lands and (without_end[i] - np.maximum(others, stands_in[i])).max() <= 1e-6:
            cuts[i] = replace(cuts[i], planes=())
    return (*cuts, *(cut for cut in work.cuts if isinstance(cut, BentCope)))


def _takes_off(body: Body, plane: Plane, others: list[Plane]) -> bool:
    """Whether `plane` cuts off more than all of `others` somewhere in the section: more by a hair, so that of two alike one goes."""
    x0, y0, x1, y1 = (c + more for c, more in zip(body.outline.box, (-1, -1, 1, 1)))
    area = np.array([(x0, y0), (x1, y0), (x1, y1), (x0, y1)])
    corners = body.frame.points(area)
    a, b = body.frame.axes[0], body.frame.axes[1]
    slope = lambda p: np.array([-dot(tuple(a), p.normal), -dot(tuple(b), p.normal)]) / dot(body.out, p.normal)
    first, (sx, sy) = starts_at(body.out, plane, corners)[0], slope(plane)
    for other in others:
        (ox, oy), start = slope(other), starts_at(body.out, other, corners)[0]
        # first + s . (p - corner) >= start + o . (p - corner) + a hair
        kx, ky = sx - ox, sy - oy
        least = start - first + 1e-3 + kx * x0 + ky * y0
        if abs(kx) + abs(ky) < 1e-9:
            if least > 0:
                return False
            continue
        area = _clipped(area, kx, ky, least)
        if len(area) < 3:
            return False
    return body.outline.meets(area)


def through_cope(out: Vec, cut: Cope, points: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """For points of a section: how far along `out` the fibre through each comes out of what `cut` takes off, and how far it goes in on the
    other side (for a hollow in the outline, of the first and the last of it). Minus infinity where it passes it by."""
    into = -(cut.frame.axes[:2] @ np.array(out))
    size = math.hypot(*into)
    flat = ((points - np.array(cut.frame.at)) @ cut.frame.axes.T)[:, :2]
    if size < 1e-6:  # along it: only its own ends end it
        inside = cut.outline.filled.holds(flat)
        first, last = np.where(inside, np.inf, np.nan), np.where(inside, -np.inf, np.nan)
    else:
        way = (float(into[0] / size), float(into[1] / size))
        first = -cut.outline.first_hits(flat, way) / size
        last = cut.outline.first_hits(flat, (-way[0], -way[1])) / size
    for plane in cut.planes:
        slope = dot(out, plane.normal)
        room = (np.array(plane.point) - points) @ np.array(plane.normal)
        if abs(slope) < 1e-9:
            first = np.where(room < 0, np.nan, first)
        elif slope > 0:
            first = np.minimum(first, room / slope)
        else:
            last = np.maximum(last, room / slope)
    missed = ~(first > last)
    return np.where(missed, -np.inf, first), np.where(missed, -np.inf, last)


def starts_at_cope(out: Vec, cut: Cope | BentCope, points: np.ndarray) -> np.ndarray:
    if isinstance(cut, BentCope):
        starts = np.max([through_cope(out, part, points)[0] for part in _straightened(cut)], axis=0)
        return np.where(np.isposinf(starts), -np.inf, starts)  # a member that lies in one of its legs: nothing to say
    return through_cope(out, cut, points)[0]


@lru_cache(maxsize=256)
def _straightened(cut: BentCope) -> list[Cope]:
    """As straight pieces, mitred, so many that the bend is out by no more than 0.005 mm."""
    after = unit(sub(cut.finish, cut.turn_at))
    turn = math.acos(max(-1.0, min(1.0, dot(cut.frame.z, after))))
    x0, y0, x1, y1 = cut.outline.box
    outside = cut.radius + math.hypot(x1 - x0, y1 - y0)
    count = math.ceil(turn / (2 * math.acos(outside / (outside + 0.005))))
    step = turn / count
    across = unit(sub(after, times(cut.frame.z, dot(after, cut.frame.z))))
    side = 2 * cut.radius * math.tan(step / 2)
    corner = add(cut.turn_at, times(cut.frame.z, side / 2 - cut.radius * math.tan(turn / 2)))
    parts, frame, begins = [], cut.frame, ()
    for k in range(count + 1):
        if k == count:
            parts.append(Cope(cut.outline, frame, 0, 0, begins))
            break
        angle = step * (k + 1)
        way = add(times(cut.frame.z, math.cos(angle)), times(across, math.sin(angle)))
        both = unit(add(frame.z, way))
        parts.append(Cope(cut.outline, frame, 0, 0, (*begins, Plane(corner, both, "mitre"))))
        frame, begins = carried(frame, corner, way), (Plane(corner, times(both, -1), "mitre"),)
        corner = add(corner, times(way, side))
    return parts


# --- Whether they touch --------------------------------------------------------------------------------------------------------------------


@lru_cache(maxsize=256)
def wall_points(outline: Outline) -> np.ndarray:
    """Points just inside the material, all along its edges."""
    left = outline.samples
    found = []
    for k in range(8):
        moved = left + 0.05 * np.array([math.cos((k + 0.5) * math.pi / 4), math.sin((k + 0.5) * math.pi / 4)])
        inside = outline.holds(moved)
        found.append(moved[inside])
        left = left[~inside]
    return np.vstack(found)


def _touches(e: _Work, x: _Work, gap: float) -> bool:
    """Whether some fibre of `e` ends on the material of `x`. No is not certain: the end of `x` may lie on `e`."""
    if e.body.bend or x.body.bend or any(isinstance(cut, BentCope) for cut in e.cuts):
        return False
    points = e.body.frame.points(wall_points(e.body.outline))
    out = np.array(e.body.out)
    starts, ways = [], []
    for cut in e.cuts:
        if isinstance(cut, Plane):
            starts.append(starts_at(e.body.out, cut, points))
            ways.append(np.array(cut.normal))
        else:
            starts.append(starts_at_cope(e.body.out, cut, points))
            ways.append(-out)
    if not starts:
        return False
    which = np.argmax(starts, axis=0)
    at = points + np.max(starts, axis=0)[:, None] * out
    ways = np.array(ways)[which]
    for step in (0, 1, 1.5, 2) if gap > 0 else (0,):
        if _material(x, at + ways * (gap * step + 0.05)).any():
            return True
    return False


def _material(x: _Work, points: np.ndarray) -> np.ndarray:
    local = (points - np.array(x.body.frame.at)) @ x.body.frame.axes.T
    there = x.body.outline.holds(local[:, :2])
    for cut in x.cuts:
        if isinstance(cut, Plane):
            there &= (points - np.array(cut.point)) @ np.array(cut.normal) <= NEAR
        elif isinstance(cut, Cope):
            flat = ((points - np.array(cut.frame.at)) @ cut.frame.axes.T)[:, :2]
            there &= ~cut.outline.holds(flat)
    return there


# --- What is possible, and the defaults ----------------------------------------------------------------------------------------------------


def alike(e: Body, x: Body) -> bool:
    """Whether the two outlines, carried along their lines to the plane that halves the corner, fall on each other. Carrying one to that plane
    and on along the other line is the same as its mirror image in that plane."""
    apart = sub(e.out, x.out)
    if dot(apart, apart) < 1e-9:
        return False
    n = unit(apart)
    image = lambda v: sub(v, times(n, 2 * dot(v, n)))
    to_x = lambda v: (dot(v, x.frame.x), dot(v, x.frame.y))
    matrix = np.array([to_x(image(e.frame.x)), to_x(image(e.frame.y))]).T
    at = image(e.frame.at)
    # From there along the line of `x` to the plane of its section.
    shift = np.array(x.frame.local(at)[:2])
    return falls_on(e.outline, matrix, shift, x.outline, ALIKE)


def can_bend(e: Body, x: Body) -> bool:
    turn = dot(e.out, x.out)
    return -_LEAST_TURN < turn < math.cos(math.radians(5)) and alike(e, x)


def _possible(kind: str, ends: list[Body], passing: list[Body], one_piece: bool) -> bool:
    if kind == "open":
        return True
    if kind == "mitre":
        return len(ends) >= 2 and all(dot(e.out, x.out) < math.cos(math.radians(5)) for e, x in itertools.combinations(ends, 2))
    if kind == "through":
        if len(ends) < 2 and (ends or len(passing) < 2):
            return False
        return any(not along_each_other(e, x) for e, x in itertools.combinations(ends + passing, 2))
    if kind == "bend":
        return one_piece and len(ends) == 2 and not passing and can_bend(*ends)
    if not ends or not passing:
        return False
    if any(along_each_other(e, x) for e in ends for x in passing):
        return False
    if kind == "cope":
        return True
    return all(_by_rule(e, x, _landing(e, x), "flat", 0)[0] == "flat" for e in ends for x in passing)


# --- One meeting ---------------------------------------------------------------------------------------------------------------------------


_settled = Cache(4096)


def settle(
    ends: list[Body],
    passing: list[Body],
    usual: tuple[int, ...],
    bigger: tuple[tuple[str, int], ...],
    asked: Asked | None,
    gap: float,
    one_piece: bool = False,
) -> Settled:
    """One meeting. `usual`: the ends in the usual order; `bigger`: ends and passing ones, bigger first and then in the usual order.
    `one_piece`: the two ends are of one section and material, so they could be bent. Remembered, so do not change the answer."""
    key = (tuple(b.key for b in ends), tuple(b.key for b in passing), usual, bigger, asked, round(gap, 6), one_piece)
    known = _settled.get(key)
    if known is None:
        known = _settled.put(key, _settle(ends, passing, usual, bigger, asked, gap, one_piece))
    return known


def _settle(ends, passing, usual, bigger, asked, gap, one_piece) -> Settled:
    possible = tuple(k for k in KINDS if _possible(k, ends, passing, one_piece))
    fell_back = False
    bent = any(b.bend for b in ends)
    if asked is not None and not bent:
        named_ends, named_passing = [ends[i] for i in asked.ends], [passing[i] for i in asked.passing]
        targets = named_passing if asked.kind in ("through", "bend") else passing
        fell_back = not _possible(asked.kind, named_ends, passing if asked.kind == "bend" else targets, one_piece)
        if fell_back:
            asked = None
    if asked is None:
        asked = _default(ends, passing, usual, bigger)
    done = _Meeting(ends, passing, usual, bigger, asked, gap)
    done.run()
    kind = asked.kind or done.first_kind or "open"
    answer = Settled(kind, asked.order, possible, fell_back, sharp=done.sharp)
    answer.ends = [_pruned(done.ends[i]) for i in range(len(ends))]
    for i in range(len(passing)):
        pieces = done.pieces.get(i)
        answer.split.append(pieces and tuple(_pruned(piece) for piece in pieces))
    if kind != "open" or asked.ends != tuple(range(len(ends))):
        answer.loose = done.loose()
    return answer


def _default(ends: list[Body], passing: list[Body], usual, bigger) -> Asked:
    """`kind` is "" where each end goes by the rule of what it lands on."""
    everyone, all_passing = tuple(range(len(ends))), tuple(range(len(passing)))
    if ends and passing:
        return Asked("", (), ())
    if passing:
        kind = "through" if _possible("through", ends, passing, False) else "open"
        return Asked(kind, (), all_passing, bigger if kind == "through" else ())
    if len(ends) > 2:
        return Asked("through", everyone, (), tuple(("end", i) for i in usual))
    e, x = ends
    in_line = dot(e.out, x.out) < 0 and along_each_other(e, x)
    if not _possible("mitre", ends, [], False):
        return Asked("open", everyone, ())
    if in_line or alike(e, x):
        return Asked("mitre", everyone, ())
    return Asked("through", everyone, (), bigger)


class _Meeting:
    def __init__(self, ends, passing, usual, bigger, asked: Asked, gap: float):
        self.ends = [_Work(body, ("end", i)) for i, body in enumerate(ends)]
        self.passing = [_Work(body, ("on", i)) for i, body in enumerate(passing)]
        self.usual, self.bigger, self.asked, self.gap = usual, bigger, asked, gap
        self.pieces: dict[int, tuple[_Work, _Work]] = {}
        self.finished: list[_Work] = []
        self.sharp: set[tuple[str, int]] = set()
        self.first_kind: str | None = None

    def run(self) -> None:
        asked = self.asked
        in_order = {i for role, i in asked.order if role == "on"} if asked.kind == "through" else set()
        # Members that pass and are not in the order stay whole, but where two of them cross, one has to give way.
        for role, i in self.bigger:
            if role == "on" and i not in in_order:
                self._pass(i, stays=asked.kind == "open" and i in asked.passing)
        named = [i for i in self.usual if i in asked.ends]
        if asked.kind == "through":
            self._in_order()
        elif asked.kind == "mitre":
            for i in named:
                self._mitre(self.ends[i], [self.ends[j] for j in named if j != i])
            self.finished += [self.ends[i] for i in named]
        elif asked.kind == "open":
            for i in named:
                _bounded(self.ends[i])
            self.finished += [self.ends[i] for i in named]
        else:
            for i in named:
                self._end(self.ends[i], asked.kind or None)
        for i in self.usual:
            if i not in asked.ends:
                self._end(self.ends[i], None)

    def _end(self, work: _Work, want: str | None) -> None:
        if work.body.bend is None:
            for x in self.finished:
                how = _cut_back(work, x, self.gap, want if not x.body.ended else None, self.sharp)
                self.first_kind = self.first_kind or how
            _bounded(work)
        self.finished.append(work)

    def _pass(self, i: int, stays: bool = False) -> None:
        """A passing member: whole, or in two pieces where it runs into one that is there already."""
        whole = self.passing[i]
        in_the_way = [x for x in self.finished if not along_each_other(whole.body, x.body) and _reaches(whole, x, self.gap)]
        if stays or not in_the_way:
            self.finished.append(whole)
            return
        z = whole.body.frame.z
        pieces = tuple(_Work(replace(whole.body, out=out, ended=True), ("on", i, k)) for k, out in enumerate((times(z, -1), z)))
        before = list(self.finished)
        for x in in_the_way:
            if x.body.bend is None:
                for piece, plane in zip(pieces, _parted(*(piece.body for piece in pieces), x.body)):
                    piece.cuts.append(plane)
        for piece in pieces:
            for x in before:
                _cut_back(piece, x, self.gap, None, self.sharp)
            _bounded(piece)
        self.pieces[i] = pieces
        self.finished += pieces

    def _in_order(self) -> None:
        order = self.asked.order
        bodies = [(self.ends if role == "end" else self.passing)[i] for role, i in order]
        for k, (role, i) in enumerate(order):
            if role == "on":
                self._pass(i)
                continue
            if k == 0:
                _run_on(self.ends[i], [work.body for work in bodies[1:]])
            self._end(self.ends[i], None)

    def _mitre(self, work: _Work, others: list[_Work]) -> None:
        for x in others:
            normal = unit(sub(x.body.out, work.body.out))
            work.cuts.append(Plane(times(normal, -self.gap / 2), normal, "mitre"))
            if dot(work.body.out, x.body.out) > math.cos(math.radians(SHARP)):
                self.sharp.add(work.name)
        for x in self.finished:
            _cut_back(work, x, self.gap, None, self.sharp)

    def loose(self) -> list[tuple]:
        """Those that were cut and are not seen to touch any other."""
        touching: set[tuple] = set()
        for e, x in itertools.permutations(self.finished, 2):
            if e.name in touching and x.name in touching:
                continue
            if e.body.ended and _touches(e, x, self.gap):
                touching |= {e.name, x.name}
        opened = {("end", i) for i in self.asked.ends} if self.asked.kind == "open" else set()
        cut = [work for work in self.finished if work.body.ended and work.body.bend is None]
        return [work.name for work in cut if work.name not in touching | opened]
