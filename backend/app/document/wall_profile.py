"""The cross-section of a thin wall for one Sketch profile: what Extrude and Sweep share (docs/extrude-scope.md, brief A). It turns a
Sketch's chain or profile into the wires and the side `app.document.thin_profile` works with.

Side 1 of an open line is the left of its **earliest-drawn** entity, start to end, in the Sketch's own x and y. It is worked out on
the Sketch, never from the wire: a wire may run the other way (a line added at the first one's start, an arc walked backwards), and a
flipped Sketch is a mirror image."""

import math

from OCC.Core.gp import gp_Pln, gp_Pnt, gp_Vec
from OCC.Core.TopoDS import TopoDS_Face

from app.document.extrude import basis_normal, basis_point_to_world, wire_for_profile
from app.document.loft import wire_for_open_chain
from app.document.models import ResolvedPlane, ThicknessDirection
from app.document.thin_profile import ThinProfileError, WallSide, wall_section_closed, wall_section_open
from app.sketch.models import Arc, EllipseArc, Sketch, Spline
from app.sketch.profile import OpenChain, Profile

_OPPOSITE = {
    ThicknessDirection.OUTWARD: ThicknessDirection.INWARD,
    ThicknessDirection.INWARD: ThicknessDirection.OUTWARD,
    ThicknessDirection.SYMMETRIC: ThicknessDirection.SYMMETRIC,
}


def _point_and_tangent(sketch: Sketch, entity) -> tuple[tuple[float, float], tuple[float, float]]:
    """A point inside `entity` and its direction of travel there, start to end, in the Sketch's x and y. Arcs run counter-clockwise."""
    points = sketch.points
    if isinstance(entity, Arc):
        center, start, end = (points[i] for i in (entity.center_point_id, entity.start_point_id, entity.end_point_id))
        first = math.atan2(start.y - center.y, start.x - center.x)
        sweep = (math.atan2(end.y - center.y, end.x - center.x) - first) % (2 * math.pi)
        angle, radius = first + sweep / 2, entity.radius(points)
        return (center.x + radius * math.cos(angle), center.y + radius * math.sin(angle)), (-math.sin(angle), math.cos(angle))
    if isinstance(entity, EllipseArc):
        center, rotation = points[entity.center_point_id], entity.rotation(points)
        major, minor = entity.major_radius(points), entity.minor_radius(points)
        first = entity.local_angle(points, entity.start_point_id)
        angle = first + ((entity.local_angle(points, entity.end_point_id) - first) % (2 * math.pi)) / 2
        cos_r, sin_r = math.cos(rotation), math.sin(rotation)
        u, v = major * math.cos(angle), minor * math.sin(angle)
        du, dv = -major * math.sin(angle), minor * math.cos(angle)
        return (center.x + u * cos_r - v * sin_r, center.y + u * sin_r + v * cos_r), (du * cos_r - dv * sin_r, du * sin_r + dv * cos_r)
    if isinstance(entity, Spline):
        p = [(points[i].x, points[i].y) for i in entity.segments()[0]]
        for t in (0.5, 0.4, 0.6):
            s = 1 - t
            weights = (s**3, 3 * s * s * t, 3 * s * t * t, t**3)
            slopes = (-3 * s * s, 3 * s * s - 6 * s * t, 6 * s * t - 3 * t * t, 3 * t * t)
            at = tuple(sum(w * q[axis] for w, q in zip(weights, p)) for axis in (0, 1))
            along = tuple(sum(w * q[axis] for w, q in zip(slopes, p)) for axis in (0, 1))
            if math.hypot(*along) > 1e-9:
                return at, along
        raise ThinProfileError("offset_failed")
    start_id, end_id = entity.endpoint_point_ids()
    start, end = points[start_id], points[end_id]
    return ((start.x + end.x) / 2, (start.y + end.y) / 2), (end.x - start.x, end.y - start.y)


def open_chain_side(sketch: Sketch, chain: OpenChain, basis: ResolvedPlane) -> WallSide:
    """Side 1 of `chain` in world space: see the module docstring. `sketch.entities` is in the order they were drawn, also after a
    save (`native_format` writes them in order)."""
    in_chain = set(chain.line_ids)
    earliest = next(entity for entity_id, entity in sketch.entities.items() if entity_id in in_chain)
    (x, y), (dx, dy) = _point_and_tangent(sketch, earliest)
    length = math.hypot(dx, dy)
    if length < 1e-12:
        raise ThinProfileError("offset_failed")
    at = basis_point_to_world(basis, x, y)
    toward = gp_Vec(at, basis_point_to_world(basis, x - dy / length, y + dx / length))
    return WallSide(at, toward.Normalized())


def sketch_gp_plane(basis: ResolvedPlane) -> gp_Pln:
    ox, oy, oz = basis.origin
    return gp_Pln(gp_Pnt(ox, oy, oz), basis_normal(basis))


def open_wall_section(
    sketch: Sketch, chain: OpenChain, basis: ResolvedPlane, thickness: float, direction: ThicknessDirection
) -> TopoDS_Face:
    """The wall along an open chain (`sketch` already expanded): `OUTWARD` = Side 1, `INWARD` = Side 2. A negative `thickness`, which
    only a sketch that was closed when it was set can have, counts as positive."""
    try:
        wire = wire_for_open_chain(sketch, chain, basis)
    except RuntimeError:  # a line shrunk to nothing by a later edit
        raise ThinProfileError("offset_failed") from None
    return wall_section_open(wire, abs(thickness), direction, sketch_gp_plane(basis), open_chain_side(sketch, chain, basis))


def closed_wall_section(
    sketch: Sketch, profile: Profile, basis: ResolvedPlane, thickness: float, direction: ThicknessDirection, *, is_hole: bool = False
) -> TopoDS_Face:
    """The wall along one closed loop's outer wire. For a hole, outward from the material is into the hole. A negative `thickness`
    turns `OUTWARD` round and nothing else, as `extrude._thin_wall_solid_for_direction`."""
    if thickness < 0 and direction == ThicknessDirection.OUTWARD:
        direction = ThicknessDirection.INWARD
    if is_hole:
        direction = _OPPOSITE[direction]
    try:
        wire = wire_for_profile(sketch, profile, basis)
    except RuntimeError:
        raise ThinProfileError("offset_failed") from None
    return wall_section_closed(wire, abs(thickness), direction, sketch_gp_plane(basis))


__all__ = ["closed_wall_section", "open_chain_side", "open_wall_section", "sketch_gp_plane"]
