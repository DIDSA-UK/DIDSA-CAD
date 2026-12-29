"""The size a made plane (`CreatePlaneFeature`) is drawn and picked at: `(min_x, min_y, max_x, max_y)` in mm along the plane's own `x_axis` and
`y_axis`, from its `origin` (docs/bug-report-2026-12-29-worker-briefs.md, brief C). The plane itself has no end: no body, sketch, mirror or
mate looks at this.

The size is picked once, when the plane is made, and does not follow the part after that."""

from __future__ import annotations

import logging
import math
from typing import Iterable

from fastapi import HTTPException
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.gp import gp_Ax3, gp_Dir, gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Shape

from app.document.create_plane import resolve_create_plane_from_bodies, resolve_point_ref_position
from app.document.extrude import rebuild_steps, resolve_subshape_from_bodies
from app.document.models import CreatePlaneFeature, Part, PlaneType, ResolvedPlane, Sketch3DFeature, SketchFeature, SubShapeRef
from app.document.plane_geometry import basis_point, world_point_to_basis
from app.document.sketch_lines import drawn_sketch_edges

logger = logging.getLogger(__name__)

# The numbers to tune.
MARGIN = 0.10  # added on every side of what the plane is fitted to, as a part of that rectangle's longer side
SQUARE_TO_LINE_SHARE = 0.25  # the side of a plane square to a line, edge or curve, as a part of the part's largest dimension
EMPTY_PART_SIZE = 20.0  # mm: the side when the part has nothing to measure
LEAST_FITTED_SIDE = 1.0  # mm: no fitted plane is smaller, either way
LEAST_SIDE = 0.1  # mm: nor is one that was sized by hand

_DECIMALS = 6  # a picked size is rounded to this many: OCCT's boxes carry a tolerance of 1e-7

Extent = tuple[float, float, float, float]


def checked_extent(values: Iterable[float]) -> Extent:
    """`values` as an extent, or a 422 in words."""
    numbers = tuple(float(value) for value in values)
    if len(numbers) != 4 or not all(math.isfinite(value) for value in numbers):
        raise _refused("The size of a plane is four numbers: its least x and y, and its greatest x and y.")
    min_x, min_y, max_x, max_y = numbers
    # The difference of two finite numbers may still not be one. The last part lets through a side of 0.1 that comes out just under it.
    if not all(math.isfinite(side) and side >= LEAST_SIDE - 1e-9 for side in (max_x - min_x, max_y - min_y)):
        raise _refused(f"Each side of a plane must be at least {LEAST_SIDE} mm long.")
    return numbers


def _refused(message: str) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "invalid_plane_extent", "message": message})


def saved_extent(values: object) -> Extent | None:
    """An extent read from a file; None (so worked out again) for one that is no good."""
    try:
        return checked_extent(values)  # type: ignore[arg-type]
    except (HTTPException, TypeError, ValueError):
        return None


def fitted_extent(
    part: Part, feature: CreatePlaneFeature, resolved: ResolvedPlane, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str] = frozenset()
) -> Extent:
    """The size that suits `feature`, which stands at `resolved`. `bodies` and `excluded`: the part as it is just before the plane. Never
    fails: a plane that cannot be measured for gets `EMPTY_PART_SIZE`."""
    try:
        box = _fitted(part, feature, resolved, bodies, excluded)
        extent = _at_least(box, LEAST_FITTED_SIDE)
        if all(math.isfinite(value) for value in extent):
            return tuple(round(value, _DECIMALS) for value in extent)
        logger.warning("No finite size for the plane %s", feature.id)
    except (HTTPException, RuntimeError, ValueError, KeyError):  # RuntimeError: OCCT
        logger.warning("No size for the plane %s", feature.id, exc_info=True)
    return _square(EMPTY_PART_SIZE)


def _fitted(part: Part, feature: CreatePlaneFeature, resolved: ResolvedPlane, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> Extent:
    if feature.plane_type in (PlaneType.OFFSET_FACE, PlaneType.MIDPLANE, PlaneType.PARALLEL_TO_FACE_THROUGH_VERTEX):
        return _from_planes(part, feature, resolved, bodies, excluded)
    side = _square_side(part, feature, bodies, excluded)
    if feature.plane_type == PlaneType.THREE_POINTS:
        points = [resolve_point_ref_position(part, bodies, ref, excluded) for ref in feature.point_refs]
        return _at_least(_with_margin(_round_points(resolved, points)), side)
    return _square(side)


def _from_planes(part: Part, feature: CreatePlaneFeature, resolved: ResolvedPlane, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> Extent:
    """Round the faces and the vertex, and the made planes as large as they are. An origin plane has no size of its own: with nothing but
    those, round the part."""
    faces = [ref.face_ref for ref in feature.face_refs if ref.face_ref is not None]
    planes = [part.get_feature(ref.plane_feature_id) for ref in feature.face_refs if ref.plane_feature_id is not None]
    if not faces and not planes:
        box = _round_part(part, feature, resolved, bodies, excluded)
        return _square(EMPTY_PART_SIZE) if box is None else _with_margin(box)

    measured: list[SubShapeRef] = faces if feature.vertex_ref is None else [*faces, feature.vertex_ref]
    box = _round_shapes(resolved, (resolve_subshape_from_bodies(bodies, ref) for ref in measured))
    if box is not None and faces:
        box = _with_margin(box)
    for plane in planes:
        at = resolve_create_plane_from_bodies(part, plane, bodies, excluded)
        # None: from an older file, and not answered yet.
        min_x, min_y, max_x, max_y = plane.extent or fitted_extent(part, plane, at, bodies, excluded)
        box = _union(box, _round_points(resolved, [basis_point(at, x, y) for x in (min_x, max_x) for y in (min_y, max_y)]))
    if box is None:
        raise ValueError("nothing to measure")
    return box


def _square_side(part: Part, feature: CreatePlaneFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> float:
    """Of a plane with nothing but a direction and a place to go by."""
    box = _box(gp_Trsf(), _shapes_of_part(part, feature, bodies, excluded))
    if box is None:
        return EMPTY_PART_SIZE
    low, high = box
    return SQUARE_TO_LINE_SHARE * max(high.X() - low.X(), high.Y() - low.Y(), high.Z() - low.Z())


def _round_part(part: Part, feature: CreatePlaneFeature, resolved: ResolvedPlane, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> Extent | None:
    return _round_shapes(resolved, _shapes_of_part(part, feature, bodies, excluded))


def _shapes_of_part(part: Part, feature: CreatePlaneFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> Iterable[TopoDS_Shape]:
    """The Bodies, and the lines of every sketch before the plane (a frame may be a 3D sketch and nothing else)."""
    yield from bodies.values()
    sketches = []
    for other in part.features:
        if other.id == feature.id:
            break
        if isinstance(other, (SketchFeature, Sketch3DFeature)) and other.id not in excluded:
            sketches.append(other)
    if not sketches:
        return
    # Each sketch against the Bodies it was drawn on. From the checkpoint chain, which the part's mesh needs too, so this builds nothing twice.
    steps = rebuild_steps(part, frozenset())
    for sketch in sketches:
        before = steps[sketch.id][0] if sketch.id in steps else bodies
        try:
            edges = list(drawn_sketch_edges(part, sketch, before, excluded))
        except (HTTPException, RuntimeError, ValueError, KeyError):  # one bad sketch must not take the size away
            logger.warning("Sketch %s of Part %s cannot be measured", sketch.id, part.id, exc_info=True)
            continue
        yield from edges


def _box(to_frame: gp_Trsf, shapes: Iterable[TopoDS_Shape]) -> tuple[gp_Pnt, gp_Pnt] | None:
    """The box round `shapes`, moved by `to_frame` first: a box round the moved shape is tight, the moved corners of its old box are not."""
    location = TopLoc_Location(to_frame)
    box = Bnd_Box()
    for shape in shapes:
        brepbndlib.Add(shape.Moved(location), box, False)  # False: not its triangles, so the size does not depend on what was drawn before
    return None if box.IsVoid() else (box.CornerMin(), box.CornerMax())


def _round_shapes(resolved: ResolvedPlane, shapes: Iterable[TopoDS_Shape]) -> Extent | None:
    x_axis, y_axis = gp_Vec(*resolved.x_axis), gp_Vec(*resolved.y_axis)
    # Not `resolved.normal`: the axes of an origin plane may be left-handed with it, and here only x and y are read.
    frame = gp_Ax3(gp_Pnt(*resolved.origin), gp_Dir(x_axis.Crossed(y_axis)), gp_Dir(x_axis))
    to_plane = gp_Trsf()
    to_plane.SetTransformation(frame)
    box = _box(to_plane, shapes)
    if box is None:
        return None
    low, high = box
    return (low.X(), low.Y(), high.X(), high.Y())


def _round_points(resolved: ResolvedPlane, points: Iterable[tuple[float, float, float]]) -> Extent:
    xs, ys = zip(*(world_point_to_basis(resolved, point) for point in points))
    return (min(xs), min(ys), max(xs), max(ys))


def _square(side: float) -> Extent:
    half = side / 2
    return (-half, -half, half, half)


def _with_margin(box: Extent) -> Extent:
    min_x, min_y, max_x, max_y = box
    margin = MARGIN * max(max_x - min_x, max_y - min_y)
    return (min_x - margin, min_y - margin, max_x + margin, max_y + margin)


def _at_least(box: Extent, side: float) -> Extent:
    """`box`, each side shorter than `side` made that long about its middle."""
    min_x, min_y, max_x, max_y = box
    more_x, more_y = max(0.0, side - (max_x - min_x)) / 2, max(0.0, side - (max_y - min_y)) / 2
    return (min_x - more_x, min_y - more_y, max_x + more_x, max_y + more_y)


def _union(a: Extent | None, b: Extent) -> Extent:
    return b if a is None else (min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))
