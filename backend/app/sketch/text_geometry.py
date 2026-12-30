"""Makes OCCT Faces, wires and polygons of the letters of a sketch Text. What the letters are and where they go is `app.sketch.text_layout`'s.

This is the one file in `app.sketch` that imports OCCT at all - see
`app.sketch.text_fonts`'s own docstring for why the fonts live in a
separate, OCCT-free module instead of here.

Two rules that letters come out misshapen without:
- Each line and curve of an outline is its own Edge. OCCT's algorithms expect a smooth curve per Edge: with a whole outline in one, corners
  inside it, sampling cut corners off, volumes were wrong by up to half, and some Boss / Cut operations failed.
- Faces do not overlap. Letters that do (tight spacing, kerning, some pairs of some fonts) are joined while they are still flat.
"""

import logging
import math
from dataclasses import dataclass
from functools import lru_cache

from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Fuse
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge, BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakeVertex
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepTools import breptools
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.GCPnts import GCPnts_UniformDeflection
from OCC.Core.Geom import Geom_BezierCurve
from OCC.Core.ShapeUpgrade import ShapeUpgrade_UnifySameDomain
from OCC.Core.TColgp import TColgp_Array1OfPnt
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_REVERSED, TopAbs_VERTEX, TopAbs_WIRE
from OCC.Core.TopExp import TopExp_Explorer, topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape, TopTools_ListOfShape
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Edge, TopoDS_Face, TopoDS_Shape, TopoDS_Wire, topods
from OCC.Core.gp import gp_Pln, gp_Pnt

from app.sketch.text_layout import Outline, Point2, Segment, TextStyle, lay_out

logger = logging.getLogger(__name__)

# GCPnts_UniformDeflection's max chordal deviation: a share of the text's
# size, so that small lettering is as smooth as large, and never more than
# the second value (sketch units). Only affects nesting/containment classification and the client's
# own preview rendering - never the actual extruded solid's geometry,
# which `app.document.extrude.wire_for_profile` builds from this module's
# exact (non-tessellated) wires instead.
_DEFLECTION_PER_SIZE = 0.002
_MAX_DEFLECTION = 0.05

# Faces this near each other (mm) touch, as far as OCCT can tell, and are joined.
_TOUCHING = 1e-6

# Directions to look for a gap between two letters in: a letter on a curve leans, so its neighbour is often inside the box round it.
_GAP_DIRECTIONS = tuple((math.cos(k * math.pi / 12), math.sin(k * math.pi / 12)) for k in range(12))

# An outer polygon and its holes.
Contour = tuple[list[Point2], list[list[Point2]]]


def place_local_point(
    anchor_x: float, anchor_y: float, rotation_degrees: float, local_x: float, local_y: float
) -> tuple[float, float]:
    """One `(local_x, local_y)` point from `text_to_shape`'s own local
    coordinate space (see that function's own docstring), rotated by
    `rotation_degrees` and translated to `(anchor_x, anchor_y)` - the
    plain 2D rotate-then-translate every entity here uses, shared so
    `app.sketch.profile._text_profile` (nesting/containment math) and
    the preview-outline endpoint (client rendering) never disagree with
    each other about where a Text entity's own glyph geometry actually
    sits in sketch-local space. `app.document.extrude.
    _text_world_transform` composes this same rotation with a Sketch's
    plane basis for the real 3D world-space placement, rather than
    calling this - a pure-2D helper has no plane basis to embed into.
    """
    rotation = math.radians(rotation_degrees)
    cos_r, sin_r = math.cos(rotation), math.sin(rotation)
    return (
        anchor_x + local_x * cos_r - local_y * sin_r,
        anchor_y + local_x * sin_r + local_y * cos_r,
    )


@dataclass(frozen=True)
class _Letters:
    """`shape` holds the Faces. `contours`: each Face's outer wire and its hole wires, in the order everything here counts them in."""

    shape: TopoDS_Shape
    contours: tuple[tuple[TopoDS_Wire, tuple[TopoDS_Wire, ...]], ...]


def text_to_shape(style: TextStyle) -> TopoDS_Shape:
    """The text as a Compound of Faces, one for each separate piece of a letter ("i" is two) or of letters that run into each other, with its
    holes. Derived from `style` alone and never persisted (see `TextEntity`'s own docstring). The last few are kept in memory and
    SHARED between callers, so never change one in place: transform a copy.

    Lies flat in the caller's local XY plane at Z=0, with the Text's anchor
    at local (0, 0) - `app.sketch.profile.
    _text_profile`/`app.document.extrude.wire_for_profile` place this
    relative to the TextEntity's own anchor Point and rotation, exactly
    like every other entity's local-to-world placement.

    Raises ValueError where `lay_out` does. A character no font has is left out.
    """
    return _letters(style).shape


@lru_cache(maxsize=64)
def _letters(style: TextStyle) -> _Letters:
    """Extruding asks for the same text once per outline (`text_contour_wire`), hence the cache."""
    faces = _join_overlapping([face for outlines in lay_out(style).letters for face in _letter_faces(outlines)])
    builder, compound = BRep_Builder(), TopoDS_Compound()
    builder.MakeCompound(compound)
    # Left to right, then bottom to top. Joining gives no order of its own to rely on.
    contours = []
    for face in sorted(faces, key=_bbox_key):
        builder.Add(compound, face)
        outer = breptools.OuterWire(face)
        holes = [topods.Wire(wire) for wire in _explore(face, TopAbs_WIRE) if not wire.IsSame(outer)]
        contours.append((outer, tuple(sorted(holes, key=_bbox_key))))
    return _Letters(compound, tuple(contours))


def _explore(shape: TopoDS_Shape, kind) -> list[TopoDS_Shape]:
    found = []
    explorer = TopExp_Explorer(shape, kind)
    while explorer.More():
        found.append(explorer.Current())
        explorer.Next()
    return found


# --- From outlines to Faces ---


def _letter_faces(outlines: tuple[Outline, ...]) -> list[tuple[TopoDS_Face, Outline]]:
    """One glyph's Faces, each with the outline round it. Outlines nest: one with nothing round it is filled, and one inside others is a hole if it runs the other way round to
    them (the "non-zero" rule fonts are drawn by). Which way that is differs, even within a font: Fira Sans Italic's "0" is the reverse of its
    "o". A hole belongs to the smallest filled outline round it. Filled outlines may overlap here: `_join_overlapping` sees to it."""
    pieces = []
    for outline in outlines:
        polygon = _rough_polygon(outline)
        area = _signed_area(polygon)
        if area:
            pieces.append(_Piece(outline, polygon, area))
    filled: list[tuple[_Piece, list[_Piece]]] = []
    for piece in sorted(pieces, key=lambda piece: -abs(piece.area)):
        around = [other for other in pieces if abs(other.area) > abs(piece.area) and _is_inside(piece.polygon, other.polygon)]
        turns = sum(math.copysign(1, other.area) for other in around)
        if turns * piece.area < 0:
            # By falling area, so the last one round it is the smallest.
            [*_, holes] = [holes for owner, holes in filled if owner in around]
            holes.append(piece)
        else:
            filled.append((piece, []))

    faces = []
    for piece, holes in filled:
        maker = BRepBuilderAPI_MakeFace(gp_Pln(), piece.wire(anticlockwise=True))
        for hole in holes:
            maker.Add(hole.wire(anticlockwise=False))
        faces.append((maker.Face(), piece.outline))
    return faces


@dataclass(frozen=True, eq=False)
class _Piece:
    """One outline of a glyph. `area` is negative if it runs clockwise."""

    outline: Outline
    polygon: list[Point2]
    area: float

    def wire(self, *, anticlockwise: bool) -> TopoDS_Wire:
        if (self.area > 0) == anticlockwise:
            return _outline_wire(self.outline)
        return _outline_wire(tuple(segment[::-1] for segment in reversed(self.outline)))


def _rough_polygon(outline: Outline) -> list[Point2]:
    """Good enough to see which way an outline runs and what is inside it."""
    points: list[Point2] = []
    for segment in outline:
        points.append(segment[0])
        if len(segment) > 2:
            points.extend(_point_on(segment, t) for t in (0.25, 0.5, 0.75))
    return points


def _point_on(segment: Segment, t: float) -> Point2:
    while len(segment) > 1:
        segment = tuple((x0 + (x1 - x0) * t, y0 + (y1 - y0) * t) for (x0, y0), (x1, y1) in zip(segment, segment[1:]))
    return segment[0]


def _signed_area(polygon: list[Point2]) -> float:
    return sum(x0 * y1 - x1 * y0 for (x0, y0), (x1, y1) in zip(polygon, polygon[1:] + polygon[:1])) / 2


def _is_inside(polygon: list[Point2], around: list[Point2]) -> bool:
    """By most of its points: a hole may touch the outline round it."""
    return sum(_contains(around, point) for point in polygon) * 2 > len(polygon)


def _contains(polygon: list[Point2], point: Point2) -> bool:
    x, y = point
    inside = False
    for (x0, y0), (x1, y1) in zip(polygon, polygon[1:] + polygon[:1]):
        if (y0 > y) != (y1 > y) and x < x0 + (y - y0) * (x1 - x0) / (y1 - y0):
            inside = not inside
    return inside


def _outline_wire(outline: Outline) -> TopoDS_Wire:
    vertices = [BRepBuilderAPI_MakeVertex(gp_Pnt(*segment[0], 0.0)).Vertex() for segment in outline]
    builder, wire = BRep_Builder(), TopoDS_Wire()
    builder.MakeWire(wire)
    for segment, start, end in zip(outline, vertices, vertices[1:] + vertices[:1]):
        if len(segment) == 2:
            edge = BRepBuilderAPI_MakeEdge(start, end).Edge()
        else:
            poles = TColgp_Array1OfPnt(1, len(segment))
            for i, (x, y) in enumerate(segment, start=1):
                poles.SetValue(i, gp_Pnt(x, y, 0.0))
            edge = BRepBuilderAPI_MakeEdge(Geom_BezierCurve(poles), start, end).Edge()
        builder.Add(wire, edge)
    wire.Closed(True)
    return wire


def _bbox(shape: TopoDS_Shape) -> tuple[float, float, float, float]:
    box = Bnd_Box()
    brepbndlib.Add(shape, box)
    x_min, y_min, _, x_max, y_max, _ = box.Get()
    return x_min, y_min, x_max, y_max


def _bbox_key(shape: TopoDS_Shape) -> tuple[float, float, float, float]:
    return tuple(round(value, 4) for value in _bbox(shape))


# --- Letters that overlap ---


def _spans(outline: Outline) -> list[tuple[float, float]]:
    """How far `outline` reaches in each of `_GAP_DIRECTIONS`, the first being x. A curve stays within its control points."""
    points = [point for segment in outline for point in segment[:-1]]
    along = [[x * dx + y * dy for x, y in points] for dx, dy in _GAP_DIRECTIONS]
    return [(min(values), max(values)) for values in along]


def _join_overlapping(outlined_faces: list[tuple[TopoDS_Face, Outline]]) -> list[TopoDS_Face]:
    """The faces, those that touch or overlap made into one. The others are returned as they are."""
    faces = [face for face, _ in outlined_faces]
    group_of = list(range(len(faces)))

    def group(i: int) -> int:
        while group_of[i] != i:
            i = group_of[i]
        return i

    spans = [_spans(outline) for _, outline in outlined_faces]
    by_left = sorted(range(len(faces)), key=lambda i: spans[i][0])
    for position, i in enumerate(by_left):
        for j in by_left[position + 1 :]:
            if spans[j][0][0] > spans[i][0][1] + _TOUCHING:
                break  # and so is every one after it
            if group(i) == group(j) or any(a0 > b1 + _TOUCHING or b0 > a1 + _TOUCHING for (a0, a1), (b0, b1) in zip(spans[i], spans[j])):
                continue
            distance = BRepExtrema_DistShapeShape(faces[i], faces[j])
            if distance.IsDone() and distance.Value() < _TOUCHING:
                group_of[group(j)] = group(i)

    groups: dict[int, list[TopoDS_Face]] = {}
    for i, face in enumerate(faces):
        groups.setdefault(group(i), []).append(face)
    return [face for members in groups.values() for face in (_joined(members) if len(members) > 1 else members)]


def _joined(faces: list[TopoDS_Face]) -> list[TopoDS_Face]:
    first, others = TopTools_ListOfShape(), TopTools_ListOfShape()
    first.Append(faces[0])
    for face in faces[1:]:
        others.Append(face)
    fuse = BRepAlgoAPI_Fuse()
    fuse.SetArguments(first)
    fuse.SetTools(others)
    fuse.Build()
    if not fuse.IsDone() or fuse.HasErrors():
        logger.warning("Letters that overlap could not be joined")
        return faces
    unify = ShapeUpgrade_UnifySameDomain(fuse.Shape(), True, True, False)
    unify.Build()
    return [topods.Face(face) for face in _explore(unify.Shape(), TopAbs_FACE)]


# --- From wires to polygons ---


def _tessellate_wire(wire: TopoDS_Wire, size: float) -> list[Point2]:
    """`wire` as a polygon: each of its edges discretized to within a
    deflection set by `size` via `GCPnts_UniformDeflection` - more points
    where the curve bends, fewer along straight stretches.
    Z is always 0 for this module's own shapes (see `text_to_shape`'s
    docstring), so only (x, y) is kept."""
    deflection = min(_MAX_DEFLECTION, size * _DEFLECTION_PER_SIZE)
    points: list[Point2] = []
    for edge in _edges_end_to_end(wire):
        discretizer = GCPnts_UniformDeflection(BRepAdaptor_Curve(edge), deflection)
        if discretizer.IsDone():
            along = [discretizer.Value(i) for i in range(1, discretizer.NbPoints() + 1)]
            if edge.Orientation() == TopAbs_REVERSED:
                along.reverse()
            points.extend((point.X(), point.Y()) for point in along[:-1])  # the last is the next edge's first
    return points


def _edges_end_to_end(wire: TopoDS_Wire) -> list[TopoDS_Edge]:
    """The edges of `wire`, each starting where the one before it ends. Joined letters hold theirs in no such order. Not
    `BRepTools_WireExplorer`, the usual way to walk a wire: it stops at the first point the outline comes back to, and an outline may touch
    itself. So: walk until stuck, which is back at the start, and put in the loops left out where they branch off (Hierholzer)."""
    vertices = TopTools_IndexedMapOfShape()
    topexp.MapShapes(wire, TopAbs_VERTEX, vertices)
    leaving: dict[int, list[tuple[TopoDS_Edge, int]]] = {}
    edges = [topods.Edge(edge) for edge in _explore(wire, TopAbs_EDGE)]
    for edge in reversed(edges):  # `pop` takes the last, so the walk begins as the wire does
        start = vertices.FindIndex(topexp.FirstVertex(edge, True))
        leaving.setdefault(start, []).append((edge, vertices.FindIndex(topexp.LastVertex(edge, True))))

    path: list[TopoDS_Edge] = []
    walk: list[tuple[TopoDS_Edge | None, int]] = [(None, vertices.FindIndex(topexp.FirstVertex(edges[0], True)))]
    while walk:
        edge, at = walk[-1]
        if leaving.get(at):
            walk.append(leaving[at].pop())
        else:
            walk.pop()
            if edge is not None:
                path.append(edge)
    path.reverse()
    return path


def text_to_polygons(style: TextStyle) -> list[Contour]:
    """One `(outer, holes)` pair per Face in `text_to_shape`'s own
    output - `outer` and each of `holes` a tessellated `(x, y)` polygon
    (see `_tessellate_wire`) in the same local coordinate space
    `text_to_shape` itself uses. A pure-Python return type (no OCCT
    objects cross this function's boundary) - used by both
    `app.sketch.profile._text_profile` (nesting/containment
    classification against other sketch geometry - never for the actual
    extruded solid, which needs the exact, non-tessellated curve; see
    `text_contour_wire`) and the preview-outline endpoint
    (client rendering, which only ever needs an approximation to draw).
    """
    return [
        (_tessellate_wire(outer, style.size), [_tessellate_wire(hole, style.size) for hole in holes]) for outer, holes in _letters(style).contours
    ]


def text_contour_wire(style: TextStyle, contour_index: int, hole_index: int | None) -> TopoDS_Wire:
    """The EXACT (non-tessellated) outer wire of contour
    `contour_index` (`hole_index=None`), or its `hole_index`-th hole wire,
    counted as `text_to_polygons` counts them (both read `_letters`).
    Used by `app.document.extrude.wire_for_profile` to build the actual
    extruded solid's geometry from the real curve - `text_to_polygons`'s
    own tessellated version exists only for nesting classification/
    preview rendering, never for the solid itself. Shared, as `text_to_shape`'s result is: transform a copy.
    """
    outer, holes = _letters(style).contours[contour_index]
    return outer if hole_index is None else holes[hole_index]
