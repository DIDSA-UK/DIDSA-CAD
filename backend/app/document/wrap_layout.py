"""Where a sketch lands on a round face: the numbers of a Wrap, with no OCCT (`app.document.wrap` builds the shapes).

Three sets of coordinates:

- the sketch's own `(x, y)`;
- *flat* `(p, q)`, mm: the unrolled face. `p` goes round the face from the middle line of the side the sketch lands on, `q` along it from
  the height of the sketch's origin. From the sketch to flat is a rigid move (a turn, a shift, perhaps a mirror), so sizes are kept;
- *angles* `(u, v)`: `u` in radians round the axis from that middle line, `v` the kernel's second parameter of the face (mm along a
  cylinder or a cone, radians on a sphere or a ring). `u = p * ku`, `v = v0 + q * kv`: the stretch is the same everywhere, true at the
  height of the sketch's origin (or, where the face does not reach that height, of a place in its middle).

`up` is always away from the axis (on a ring, from the middle circle of its tube), whichever side the material is on."""

import math
from collections.abc import Callable
from dataclasses import dataclass
from enum import Enum

from app.document.models import ResolvedPlane

Vec = tuple[float, float, float]

CLOSEST_TO_AXIS_DEGREES = 45.0  # how near the sketch's normal may come to the face's axis
THROUGH_AXIS = 0.1  # a sketch plane this near the axis, as a part of the radius, lies on neither side
POLE_MARGIN = math.radians(10.0)


class WrapLayoutError(ValueError):
    """`code` is the `detail.type` of the refusal (`app.document.wrap`)."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


class RoundKind(str, Enum):
    CYLINDER = "cylinder"
    CONE = "cone"
    SPHERE = "sphere"
    TORUS = "torus"


@dataclass(frozen=True)
class RoundFace:
    """A round face without its edges. `point` is on the axis: anywhere for a cylinder, where the radius is `radius` for a cone, the centre
    for a sphere and a ring. `half_angle` is a cone's, positive when it widens along `axis`. `ring_radius` is a ring's large radius, and
    `radius` its small one."""

    kind: RoundKind
    point: Vec
    axis: Vec  # a unit vector; a sphere has none, and the sketch's own y direction is used
    radius: float
    half_angle: float = 0.0
    ring_radius: float = 0.0


def _dot(a: Vec, b: Vec) -> float:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _cross(a: Vec, b: Vec) -> Vec:
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def _add(a: Vec, b: Vec, times: float = 1.0) -> Vec:
    return (a[0] + b[0] * times, a[1] + b[1] * times, a[2] + b[2] * times)


def _unit(a: Vec) -> Vec:
    size = math.sqrt(_dot(a, a))
    return (a[0] / size, a[1] / size, a[2] / size)


@dataclass(frozen=True)
class WrapLayout:
    """See the module's text. `origin` is where the face's own frame stands (on the axis at the height of the sketch's origin for a
    cylinder and a cone, the centre for a sphere and a ring), `axis` points the way the sketch does (up), `middle` is the direction from
    the axis to the middle line, `radius` the cylinder's, the cone's at `origin`, the sphere's, or the ring's small one.
    `matrix` is `(a, b, c, d, e, f)`: `p = a x + b y + e`, `q = c x + d y + f`."""

    kind: RoundKind
    origin: Vec
    axis: Vec
    middle: Vec
    radius: float
    half_angle: float
    ring_radius: float
    v0: float
    ku: float
    kv: float
    matrix: tuple[float, float, float, float, float, float]

    @property
    def period(self) -> float:
        """Once round, in flat mm."""
        return 2 * math.pi / self.ku

    @property
    def tube_period(self) -> float | None:
        """Once round a ring's tube, in flat mm; None for the other faces."""
        return 2 * math.pi / abs(self.kv) if self.kind == RoundKind.TORUS else None

    def to_flat(self, x: float, y: float) -> tuple[float, float]:
        a, b, c, d, e, f = self.matrix
        return a * x + b * y + e, c * x + d * y + f

    def to_sketch(self, p: float, q: float) -> tuple[float, float]:
        a, b, c, d, e, f = self.matrix
        p, q = p - e, q - f
        return a * p + c * q, b * p + d * q  # the inverse of a rigid move is its transpose

    def angles(self, p: float, q: float) -> tuple[float, float]:
        return p * self.ku, self.v0 + q * self.kv

    def direction(self, u: float) -> Vec:
        """From the axis towards the angle `u`."""
        return _add(tuple(c * math.cos(u) for c in self.middle), _cross(self.axis, self.middle), math.sin(u))

    def point(self, p: float, q: float, up: float = 0.0) -> tuple[Vec, Vec]:
        """The place `up` mm above the face at flat `(p, q)`, and the unit direction of up there."""
        u, v = self.angles(p, q)
        around = self.direction(u)
        if self.kind in (RoundKind.CYLINDER, RoundKind.CONE):
            slope = self.half_angle
            normal = _add(tuple(c * math.cos(slope) for c in around), self.axis, -math.sin(slope))
            on_face = _add(_add(self.origin, around, self.radius + v * math.sin(slope)), self.axis, v * math.cos(slope))
        else:
            normal = _add(tuple(c * math.cos(v) for c in around), self.axis, math.sin(v))
            on_face = _add(_add(self.origin, around, self.ring_radius), normal, self.radius)
        return _add(on_face, normal, up), normal

    def flat_of(self, point: Vec) -> tuple[float, float]:
        """The flat `(p, q)` under a place in space, for a sphere; `p` within half a turn of the middle line."""
        from_origin = _add(point, self.origin, -1.0)
        height = _dot(from_origin, self.axis)
        forward, right = _dot(from_origin, self.middle), _dot(from_origin, _cross(self.axis, self.middle))
        return math.atan2(right, forward) / self.ku, (math.atan2(height, math.hypot(forward, right)) - self.v0) / self.kv

    def up_of(self, point: Vec) -> float:
        """How far above the face a place in space is (the inverse of `point`, height only)."""
        from_origin = _add(point, self.origin, -1.0)
        height = _dot(from_origin, self.axis)
        out = math.sqrt(max(_dot(from_origin, from_origin) - height**2, 0.0))
        if self.kind in (RoundKind.CYLINDER, RoundKind.CONE):
            return (out - self.radius) * math.cos(self.half_angle) - height * math.sin(self.half_angle)
        return math.hypot(out - self.ring_radius, height) - self.radius

    def room_inwards(self, q_low: float, q_high: float) -> float:
        """How far below the face everything between two heights can go before it reaches the axis, or a ring's middle circle."""
        if self.kind == RoundKind.CONE:
            return min(self.cone_radius(q_low), self.cone_radius(q_high)) / math.cos(self.half_angle)
        return self.radius

    def room_outwards(self, q_low: float, q_high: float) -> float:
        """The same above the face. Only the hole in the middle of a ring ends."""
        if self.kind != RoundKind.TORUS:
            return math.inf
        inmost = min(math.cos(v) for v in self._tube_angles(q_low, q_high))
        return math.inf if inmost >= 0 else self.ring_radius / -inmost - self.radius

    def cone_radius(self, q: float) -> float:
        return self.radius + q * math.sin(self.half_angle)

    def is_past_the_end(self, q_low: float, q_high: float) -> bool:
        """Whether something between two heights reaches a cone's tip, or comes too near a sphere's pole."""
        if self.kind == RoundKind.CONE:
            return min(self.cone_radius(q_low), self.cone_radius(q_high)) <= 1e-3 * self.radius
        if self.kind == RoundKind.SPHERE:
            return max(abs(self.angles(0, q)[1]) for q in (q_low, q_high)) > math.pi / 2 - POLE_MARGIN + 1e-9
        return False

    def _tube_angles(self, q_low: float, q_high: float) -> list[float]:
        """The two ends in `v`, and the inside of the ring (an odd half turn) if it is between them."""
        low, high = sorted(self.angles(0, q)[1] for q in (q_low, q_high))
        inside = math.pi * (2 * math.ceil((low / math.pi - 1) / 2) + 1)
        return [low, high] + ([inside] if inside <= high else [])

    def thickness_weight(self, q: float, low: float, high: float) -> float:
        """The volume between `low` and `high` mm above the face, over one square mm of flat at the height `q`."""
        _, v = self.angles(0, q)
        if self.kind in (RoundKind.CYLINDER, RoundKind.CONE):
            per_angle = self.cone_radius(q) * (high - low) + math.cos(self.half_angle) * (high**2 - low**2) / 2
        else:
            r1, r2 = self.radius + low, self.radius + high
            per_angle = self.ring_radius * (r2**2 - r1**2) / 2 + math.cos(v) * (r2**3 - r1**3) / 3
        return per_angle * self.ku * abs(self.kv)


def _has_face_at(face: RoundFace, half_angle: float, height: float) -> bool:
    """Whether sizes can be true at `height`, measured up the axis from `face.point`."""
    if face.kind == RoundKind.CONE:
        return face.radius + height * math.tan(half_angle) > 1e-9
    if face.kind == RoundKind.SPHERE:
        return abs(height) < face.radius * math.cos(POLE_MARGIN)
    return face.kind == RoundKind.CYLINDER or abs(height) < face.radius * (1 - 1e-9)


def lay_out(
    face: RoundFace,
    plane: ResolvedPlane,
    *,
    other_side: bool = False,
    turn_degrees: float = 0.0,
    mirrored: bool = False,
    covers_height: Callable[[Vec, float], bool] | None = None,
    level_with: Vec | None = None,
) -> WrapLayout:
    """Where the sketch on `plane` lands on `face` (docs/wrap-worker-briefs.md, "Where it lands").

    `covers_height(axis, v)` says whether the real face reaches the angle `v` of a ring's tube, measured up `axis`: a ring has two places at
    one height, and the outer one is used unless only the inner one is there. `level_with` is a place on the face whose height stands in for
    that of the sketch's origin when there is no face at the origin's height (above a ball, past the tip of a cone); without it that is refused."""
    x_axis, y_axis = (_unit(plane.x_axis), _unit(plane.y_axis))
    normal = _unit(plane.normal)
    axis = y_axis if face.kind == RoundKind.SPHERE else _unit(face.axis)
    if abs(_dot(normal, axis)) > math.cos(math.radians(CLOSEST_TO_AXIS_DEGREES)) + 1e-9:
        raise WrapLayoutError("wrap_sketch_not_along_axis")
    # Up is the sketch's: its y, or its x when the axis lies across the sketch.
    rise = _dot(axis, y_axis)
    if (rise if abs(rise) > 1e-9 else _dot(axis, x_axis)) < 0:
        axis = tuple(-c for c in axis)
    half_angle = face.half_angle if _dot(axis, face.axis) > 0 or face.kind != RoundKind.CONE else -face.half_angle

    forward = _unit(_add(normal, axis, -_dot(normal, axis)))
    across = _cross(axis, forward)  # in the sketch's plane, square to the axis
    from_axis = _add(plane.origin, face.point, -1.0)
    height = _dot(from_axis, axis)
    offset = _dot(from_axis, forward)

    if level_with is not None and not _has_face_at(face, half_angle, height):
        origin_height, height = height, _dot(_add(level_with, face.point, -1.0), axis)
        if face.kind == RoundKind.SPHERE and not _has_face_at(face, half_angle, height):
            height = 0.0
    else:
        origin_height = height

    radius, v0, origin = face.radius, 0.0, face.point
    if face.kind in (RoundKind.CYLINDER, RoundKind.CONE):
        radius += height * math.tan(half_angle)
        if radius <= 1e-9:
            raise WrapLayoutError("wrap_past_the_end")
        origin = _add(face.point, axis, height)
        ku, kv = 1 / radius, 1.0
    else:
        if abs(height) >= face.radius * (1 - 1e-9):
            raise WrapLayoutError("wrap_past_the_end" if face.kind == RoundKind.SPHERE else "wrap_misses_face")
        v0, kv = math.asin(height / face.radius), 1 / face.radius
        if face.kind == RoundKind.TORUS and covers_height is not None and not covers_height(axis, v0) and covers_height(axis, math.pi - v0):
            v0, kv = math.pi - v0, -kv  # on the inside of a ring the kernel's angle falls as you go up
        out_to_face = face.ring_radius + face.radius * math.cos(v0)
        if out_to_face <= 1e-9:  # a ring that closes its own hole
            raise WrapLayoutError("wrap_face_not_supported")
        ku = 1 / out_to_face

    side = 1.0 if abs(offset) < THROUGH_AXIS / ku or offset > 0 else -1.0
    if other_side:
        side = -side
    middle = tuple(side * c for c in forward)
    along = _unit(_add(axis, normal, -_dot(axis, normal)))  # the way up, in the sketch's plane
    # Pressed straight on: across the sketch stays across in space, on the far side as well.
    flip = -1.0 if mirrored else 1.0
    matrix = (
        side * flip * _dot(x_axis, across),
        side * _dot(y_axis, across),
        flip * _dot(x_axis, along),
        _dot(y_axis, along),
        side * _dot(from_axis, across) + math.radians(turn_degrees) / ku,
        (origin_height - height) / _dot(along, axis),
    )
    return WrapLayout(face.kind, origin, axis, middle, radius, half_angle, face.ring_radius, v0, ku, kv, matrix)
