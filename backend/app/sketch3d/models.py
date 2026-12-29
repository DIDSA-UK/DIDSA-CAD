"""A 3D sketch in memory: points and straight lines in space, bends, relations and sizes.

The shape is the one in docs/3d-sketch-worker-briefs.md, "Agreed between sessions"; millimetres and degrees. Only plain data here:
`validate` checks it, `solver` solves it and `steps` changes it. Nothing in this package imports `app.document` (whose models hold a
`Sketch3D`): what a relation takes from the part arrives as numbers, in a `Resolved`."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from app.document.models import Sketch3DPartRef

Vec = tuple[float, float, float]

ORIGIN = "origin"  # always there, at 0, 0, 0, and never listed
AXES = "xyz"
MAX_LINES = 1000
# Two places nearer than this are one, mm.
SAME_PLACE = 1e-4


@dataclass
class Point3D:
    id: str
    x: float
    y: float
    z: float

    @property
    def at(self) -> Vec:
        return (self.x, self.y, self.z)


@dataclass
class Line3D:
    id: str
    a: str
    b: str
    construction: bool = False


@dataclass
class Bend3D:
    point_id: str
    radius: float


@dataclass
class Relation3D:
    id: str
    kind: str
    points: list[str] = field(default_factory=list)
    lines: list[str] = field(default_factory=list)
    axes: str = ""
    part: Sketch3DPartRef | None = None
    inferred: bool = False


@dataclass
class Size3D:
    id: str
    kind: str
    points: list[str] = field(default_factory=list)
    lines: list[str] = field(default_factory=list)
    axis: str = ""
    plane: str = ""
    part: Sketch3DPartRef | None = None
    value: float = 0.0
    label: str | None = None


@dataclass
class Sketch3D:
    points: list[Point3D] = field(default_factory=list)
    lines: list[Line3D] = field(default_factory=list)
    bends: list[Bend3D] = field(default_factory=list)
    relations: list[Relation3D] = field(default_factory=list)
    sizes: list[Size3D] = field(default_factory=list)


Item = Relation3D | Size3D


# What a `part` reference resolved to, in the part's own frame.


@dataclass(frozen=True)
class PlaneAt:
    point: Vec
    normal: Vec


@dataclass(frozen=True)
class EdgeAt:
    point: Vec
    direction: Vec


@dataclass(frozen=True)
class PointAt:
    point: Vec


# By relation or size id. A relation whose reference is lost is simply not here (see `solver.solve`).
Resolved = dict[str, PlaneAt | EdgeAt | PointAt]


class Sketch3DError(Exception):
    """A refusal. `detail` is the body of the 422 answer: its `type` is one of the agreed ones."""

    def __init__(self, type_: str, **more: object):
        self.detail: dict[str, object] = {"type": type_, **more}
        # Beside `already_implied`: every size of the edit that says nothing new, with what it is. They can all go at once. Not in the answer.
        self.implied_sizes: dict[str, float] = {}
        super().__init__(str(self.detail))

    @property
    def type(self) -> str:
        return str(self.detail["type"])


def sub(p: Vec, q: Vec) -> Vec:
    return (p[0] - q[0], p[1] - q[1], p[2] - q[2])


def add(p: Vec, q: Vec) -> Vec:
    return (p[0] + q[0], p[1] + q[1], p[2] + q[2])


def times(p: Vec, k: float) -> Vec:
    return (p[0] * k, p[1] * k, p[2] * k)


def dot(p: Vec, q: Vec) -> float:
    return p[0] * q[0] + p[1] * q[1] + p[2] * q[2]


def cross(p: Vec, q: Vec) -> Vec:
    return (p[1] * q[2] - p[2] * q[1], p[2] * q[0] - p[0] * q[2], p[0] * q[1] - p[1] * q[0])


def norm(p: Vec) -> float:
    return math.sqrt(p[0] * p[0] + p[1] * p[1] + p[2] * p[2])
