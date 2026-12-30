"""The sketch's part origin and world axis lines (docs/origin-scope.md section 5, session O2).

Every sketch of a Part has one pinned origin Point at the **part origin projected onto the sketch plane** (owner decision D4), and one locked
construction Line for every **world axis parallel to the plane** (D6), from the origin Point to a pinned tip Point. The sketch's frame does not change:
`SketchFeature.origin` (Pick origin) and the anchor plane, alignment, flip and turns still say where the sheet's (0, 0) and u / v axes are
(`create_plane.basis_for_sketch`); only where the origin Point and the tips sit, in those local coordinates, follows from the frame.

`place_part_origin` is the first step of every refresh (`create_plane.refresh_external_references`), which runs on every sketch, not only those with
external references; the refresh's part-5 re-solve then carries whatever is constrained to the origin Point or an axis Line, while free geometry keeps
its local coordinates and so moves with the frame.

The axis Line is stored as a segment `AXIS_LINE_LENGTH` long but means the whole axis: clients draw it edge to edge (D2), and the backend's trim /
extend / split reach it anywhere along it (`Sketch.trim_or_extend_line` and friends). Its tip is an implementation detail (never drawn, picked,
snapped to, numbered or merged)."""

from __future__ import annotations

import math
import uuid

from app.document.models import Part, ResolvedPlane
from app.sketch.models import Line, Sketch

# The world axes, in the order the lines are made.
WORLD_AXES: tuple[tuple[str, tuple[float, float, float]], ...] = (("x", (1.0, 0.0, 0.0)), ("y", (0.0, 1.0, 0.0)), ("z", (0.0, 0.0, 1.0)))
# How far the tip is from the origin Point (mm). Only a direction is meant, so any length works for the solver; 10 mm keeps the tips inside the
# extent most sketches already have, which sets the freedom probes' nudge (part 1's calibration bounds it to 0.02-0.05 mm whatever the extent).
AXIS_LINE_LENGTH = 10.0
# An axis is parallel to the plane when |dot(axis, normal)| is below this: a Line is made. A plane built from a face of a revolved or patterned body is
# parallel only to float precision, so 1e-9 would miss it (scope 5.1).
ADD_TOLERANCE = 1e-6
# A Line is retired only when |dot(axis, normal)| reaches this (looser), so it does not come and go on round-off.
RETIRE_TOLERANCE = 1e-4
# The reason a used axis Line that stopped being parallel reports (`world_axis_lines.<axis>` in the feature's lost references).
AXIS_NOT_PARALLEL = "axis_not_parallel"


def _dot(a, b) -> float:
    return sum(p * q for p, q in zip(a, b))


def projected_origin(basis: ResolvedPlane) -> tuple[float, float]:
    """The part origin (0, 0, 0) projected onto `basis`'s plane, in its local coordinates: `(dot(-O, x), dot(-O, y))`."""
    return (-_dot(basis.origin, basis.x_axis) + 0.0, -_dot(basis.origin, basis.y_axis) + 0.0)  # + 0.0: never -0.0 in a file


def parallel_axes(normal, tolerance: float = ADD_TOLERANCE) -> list[str]:
    """The world axes parallel to a plane with this unit `normal`."""
    return [axis for axis, direction in WORLD_AXES if abs(_dot(direction, normal)) < tolerance]


def axis_is_lost(axis: str, normal) -> bool:
    """Whether a kept axis Line no longer stands for an axis of the plane (it was kept because something uses it)."""
    direction = dict(WORLD_AXES)[axis]
    return abs(_dot(direction, normal)) >= RETIRE_TOLERANCE


def lost_axes(sketch: Sketch, normal) -> list[str]:
    """The axes whose Line `sketch` keeps although they are not parallel to its plane (with this `normal`) any more, in axis order."""
    return [axis for axis, _ in WORLD_AXES if sketch.world_axis_lines.get(axis) in sketch.world_axis_line_ids and axis_is_lost(axis, normal)]


def axis_line_in_use(sketch: Sketch, line_id: str, referenced_by_features: set[str] | frozenset[str] = frozenset()) -> bool:
    """Whether anything refers to axis Line `line_id` (or its tip): a constraint naming the tip (every constraint on the Line names both its ends; one
    on the origin alone does not count), a Text that follows it, a 2D pattern or mirror about it or of it (the routes refuse an axis as a source; a file may still hold one),
    a reference dimension, or a Part feature or Mate (`referenced_by_features`: the ids of this sketch that features or mates name,
    `graph.sketch_ids_referenced_by_features`)."""
    line = sketch.entities.get(line_id)
    if not isinstance(line, Line):
        return False
    tip_id = line.end_point_id
    if line_id in referenced_by_features or tip_id in referenced_by_features:
        return True
    if any(tip_id in constraint.point_ids() for constraint in sketch.constraints.values()):
        return True
    if any(line_id in text.path_entity_ids for text in sketch.texts()):
        return True
    for instance in sketch.mirror_instances.values():
        if instance.mirror_line_id == line_id or line_id in instance.source_entity_ids:
            return True
    for instance in sketch.pattern_instances.values():
        if line_id in instance.source_entity_ids:
            return True
        for direction in (getattr(instance, "direction_1", None), getattr(instance, "direction_2", None)):
            if direction is not None and getattr(direction, "line_id", None) == line_id:
                return True
    for dimension in sketch.reference_dimensions.values():
        if any(ref_id in (line_id, tip_id) for _type, ref_id in dimension.refs):
            return True
    return any(
        line_id in sketch._entity_defining_point_ids(entity) or tip_id in sketch._entity_defining_point_ids(entity)
        for entity_id, entity in sketch.entities.items()
        if entity_id != line_id
    )


def place_part_origin(sketch: Sketch, basis: ResolvedPlane, referenced_by_features: set[str] | frozenset[str] | None = None) -> list[str]:
    """Places `sketch`'s origin Point at the projected part origin and makes, places or retires its world axis Lines for the frame `basis`
    (`create_plane.basis_for_sketch`). Returns the axes whose Line is kept although it is no longer parallel (lost: something uses it), in axis order.

    - The origin Point (made when missing: `Sketch.origin_point`) goes to `projected_origin(basis)`.
    - Every world axis parallel to the plane (`ADD_TOLERANCE`) gets a construction Line from the origin Point to a tip `AXIS_LINE_LENGTH` along the axis's
      in-plane direction, made when missing; an existing Line's tip is moved there.
    - An axis Line whose axis is no longer parallel (`RETIRE_TOLERANCE`) is removed with its tip when nothing uses it (`axis_line_in_use`); when something
      does, it is kept as it was (its tip moves with the origin Point, so the Line keeps its direction and length) and the axis is returned.

    `referenced_by_features` is the set of this sketch's ids that Part features or mates name; only needed to decide whether a Line may be retired, so
    it is asked lazily (None: worked out from the document when needed)."""
    origin = sketch.origin_point()
    u0, v0 = projected_origin(basis)
    shift = (u0 - origin.x, v0 - origin.y)
    origin.x, origin.y = u0, v0
    lost: list[str] = []
    for axis, direction in WORLD_AXES:
        along_normal = abs(_dot(direction, basis.normal))
        line_id = sketch.world_axis_lines.get(axis)
        line = sketch.entities.get(line_id) if line_id is not None else None
        if not isinstance(line, Line) or line.start_point_id != origin.id or line.end_point_id not in sketch.points:
            # Missing (or not one of ours any more): forget it; it is made again below when the axis is parallel.
            sketch.world_axis_lines.pop(axis, None)
            line = None
        if line is None:
            if along_normal >= ADD_TOLERANCE:
                continue
            tip = sketch.add_point(u0, v0)
            line = Line(id=str(uuid.uuid4()), start_point_id=origin.id, end_point_id=tip.id, construction=True)
            sketch.entities[line.id] = line
            sketch.world_axis_lines[axis] = line.id
        elif along_normal >= RETIRE_TOLERANCE:
            if referenced_by_features is None:
                from app.document.graph import sketch_ids_referenced_by_features

                referenced_by_features = sketch_ids_referenced_by_features(sketch.id)
            if axis_line_in_use(sketch, line.id, referenced_by_features):
                # Kept as it was: its tip goes with the origin Point it starts from, so the Line keeps its direction and length.
                tip = sketch.points[line.end_point_id]
                tip.x, tip.y = tip.x + shift[0] + 0.0, tip.y + shift[1] + 0.0
                lost.append(axis)
                continue
            del sketch.entities[line.id]
            del sketch.points[line.end_point_id]
            del sketch.world_axis_lines[axis]
            continue
        dx, dy = _dot(direction, basis.x_axis), _dot(direction, basis.y_axis)
        length = math.hypot(dx, dy) or 1.0
        tip = sketch.points[line.end_point_id]
        tip.x, tip.y = u0 + AXIS_LINE_LENGTH * dx / length + 0.0, v0 + AXIS_LINE_LENGTH * dy / length + 0.0
    # Keep the dict in axis order whatever order the Lines were made in (it is written to files).
    sketch.world_axis_lines = {axis: sketch.world_axis_lines[axis] for axis, _ in WORLD_AXES if axis in sketch.world_axis_lines}
    return lost


def basis_for_sketch_or_none(part: Part, sketch: Sketch, bodies, excluded_feature_ids) -> ResolvedPlane | None:
    """`create_plane.basis_for_sketch`, or None when the frame cannot be worked out (the origin geometry then stays where it is)."""
    from fastapi import HTTPException

    from app.document.create_plane import basis_for_sketch

    try:
        return basis_for_sketch(part, sketch, bodies, excluded_feature_ids)
    except HTTPException:
        return None
