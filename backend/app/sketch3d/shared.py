"""Shared coordinates: the relations that say two points have the same x, y or z, or that a coordinate cannot move, held by there being
only one number (docs/fabrications-investigation.md, 3.1). They can then never be called over-defined.

`same`, `mirror`, `pinned` and `follow` are that and nothing else (`mirror` keeps one equation). The rest join in where they come to
the same thing: a point on a line along X has the line's y and z, a line parallel to one along X is along X, a point in a plane square
to Y has the plane's y. What is left of them is an equation (`slvs_system`)."""

from __future__ import annotations

from collections.abc import Iterable

from app.sketch3d.equations import axes_of, tidy_direction
from app.sketch3d.models import ORIGIN, Line3D, Point3D, Relation3D, Resolved

Coordinate = tuple[str, int]  # (point id, axis), or ("", n) for a fixed value

# Two fixed values this near (mm) are the same one: a hole's centre at 1e-12 is at the origin's height.
SAME_MM = 1e-6


class Shared:
    """The coordinates of a sketch, as groups that are one number each."""

    def __init__(self, points: Iterable[Point3D], lines: dict[str, Line3D], relations: Iterable[Relation3D], resolved: Resolved):
        self.points = {point.id: point.at for point in points}
        self.points[ORIGIN] = (0.0, 0.0, 0.0)
        self.lines = lines
        self.resolved = resolved
        self._parent: dict[Coordinate, Coordinate] = {}
        self.fixed: dict[Coordinate, float] = {}  # by root, mm
        self._values: tuple[list, list, list] = ([], [], [])
        # Two different fixed values were asked to be one: nothing can solve this.
        self.clash = False
        # Relations that joined something no relation before them had joined.
        self.did_something: set[str] = set()
        # What each relation joins, by its id: pairs of points and the axis, also where they were one number already. Not a value that
        # the part or a pin gives, so two points that only happen to be at one height are not in it.
        self.links: dict[str, set[tuple[str, str, int]]] = {}
        for k in range(3):
            self._fix(ORIGIN, k, 0.0)
        todo = list(relations)
        changed = True
        while changed:  # a relation late in the list can put a line on an axis that an earlier one asks about
            changed = False
            for relation in todo:
                if self._apply(relation):
                    self.did_something.add(relation.id)
                    changed = True

    def root(self, point_id: str, axis: int) -> Coordinate:
        c = (point_id, axis)
        while (up := self._parent.get(c, c)) != c:
            self._parent[c] = self._parent.get(up, up)
            c = up
        return c

    def is_fixed(self, point_id: str, axis: int) -> bool:
        return self.root(point_id, axis) in self.fixed

    def together(self, axis: int, *point_ids: str) -> bool:
        """Whether all these points have the same coordinate."""
        return len({self.root(point_id, axis) for point_id in point_ids}) == 1

    def level_axes(self, *point_ids: str) -> list[int]:
        return [k for k in range(3) if self.together(k, *point_ids)]

    def collapsed_line(self) -> str | None:
        """A line whose two ends are one place."""
        for line in self.lines.values():
            if len(self.level_axes(line.a, line.b)) == 3:
                return line.id
        return None

    def snapped(self, place: Iterable[float]) -> tuple[float, float, float]:
        """A place of the part with each coordinate that is as good as a fixed one made that one, so that the equations and the
        shared coordinates mean the same number."""
        return tuple(next((known for known, _ in self._values[k] if abs(known - c) <= SAME_MM), c) for k, c in enumerate(place))

    def join(self, c1: Coordinate, c2: Coordinate) -> bool:
        """Whether that did something. Two different fixed values stay apart, and are a `clash`."""
        r1, r2 = self.root(*c1), self.root(*c2)
        if r1 == r2:
            return False
        if r1 in self.fixed:
            if r2 in self.fixed:
                self.clash = True
                return False
            r1, r2 = r2, r1
        self._parent[r1] = r2
        return True

    def _fix(self, point_id: str, axis: int, value: float) -> bool:
        for known, node in self._values[axis]:
            if abs(known - value) <= SAME_MM:
                return self.join((point_id, axis), node)
        node = ("", 3 * len(self._values[axis]) + axis)
        self._values[axis].append((value, node))
        self.fixed[node] = value
        return self.join((point_id, axis), node)

    def _share(self, relation: Relation3D, axes: Iterable[int], *point_ids: str) -> bool:
        first, axes = point_ids[0], list(axes)
        self.links.setdefault(relation.id, set()).update((first, other, k) for k in axes for other in point_ids[1:])
        return any([self.join((first, k), (other, k)) for k in axes for other in point_ids[1:]])

    def _apply(self, relation: Relation3D) -> bool:
        kind, points = relation.kind, relation.points
        ends = [(self.lines[line_id].a, self.lines[line_id].b) for line_id in relation.lines]
        where = self.resolved.get(relation.id)
        if kind in ("same", "mirror"):
            return self._share(relation, axes_of(relation), *points[:2])
        if kind == "pinned" or (kind == "follow" and where is None):  # what it followed is lost: it stays where it is
            return any([self._fix(points[0], k, self.points[points[0]][k]) for k in range(3)])
        if kind == "follow":
            return any([self._fix(points[0], k, where.point[k]) for k in range(3)])
        if kind == "on_line":
            return self._share(relation, self.level_axes(*ends[0]), *ends[0], points[0])
        if kind == "middle":
            trio = (points[0], *(ends[0] if ends else points[1:]))
            pairs = ((0, 1), (0, 2), (1, 2))
            return self._share(relation, [k for k in range(3) if any(self.together(k, trio[i], trio[j]) for i, j in pairs)], *trio)
        if kind == "parallel":
            level = {k for pair in ends for k in self.level_axes(*pair)}
            return any([self._share(relation, level, *pair) for pair in ends])
        if kind == "in_line":
            return self._share(relation, {k for pair in ends for k in self.level_axes(*pair)}, *ends[0], *ends[1])
        if kind == "square":
            done = False
            for one, other in (ends, ends[::-1]):
                level = self.level_axes(*one)
                if len(level) == 2:
                    done |= self._share(relation, {0, 1, 2} - set(level), *other)
            return done
        if where is None:
            return False
        if kind == "in_plane":
            normal = tidy_direction(where.normal)
            axis = [k for k in range(3) if normal[k]]
            return len(axis) == 1 and any([self._fix(point_id, axis[0], where.point[axis[0]]) for point_id in points])
        if kind == "beside":
            axis = [k for k, part in enumerate(tidy_direction(where.normal)) if part]
            return len(axis) == 1 and self._share(relation, axis, *ends[0])
        if kind == "square_to":
            return self._share(relation, [k for k, part in enumerate(tidy_direction(where.normal)) if not part], *ends[0])
        if kind == "on_edge":
            direction = tidy_direction(where.direction)
            return any([self._fix(points[0], k, where.point[k]) for k in range(3) if not direction[k]])
        return False  # `equal`: nothing to share
