"""Wraps OCCT's font-to-BRep text conversion for the Text sketch tool (see
docs/sketcher-overhaul-scope.md section 6.2.6).

`OCC.Core.Addons.text_to_brep`/`register_font` are the only entry points
into this - `OCC.Core.Font` (the module the underlying `Font_BRepFont`/
`Font_BRepTextBuilder` classes themselves live in) is not exposed by this
project's pinned `pythonocc-core=7.9.3=novtk*` build, confirmed by direct
on-device testing, but the higher-level `Addons` wrapper (`pythonocc-core`'s
own `src/Addons/Font3d.cpp` convenience layer) is, and produces real,
correctly-formed geometry: empirically confirmed that a single `text_to_brep`
call already returns one Face per glyph with its own holes fully punched
(e.g. "o" -> one Face with 2 wires, an outer ring and its inner counter).

Two things that conversion does NOT do, both of which once gave misshapen
letters: it does not merge outlines that overlap (so the bundled font files
must have none - see `app.sketch.text_fonts`), and in its "composite curve"
mode it joins a whole outline into one B-spline with corners in it, which
OCCT then samples, integrates and cuts wrongly (see `text_to_shape`).

This is the one file in `app.sketch` that imports OCCT at all - see
`app.sketch.text_fonts`'s own docstring for why the font allowlist itself
lives in a separate, OCCT-free module instead of here.
"""

import math
from functools import lru_cache
from pathlib import Path

from OCC.Core.Addons import Font_FA_Regular, register_font, text_to_brep
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRepTools import breptools
from OCC.Core.GCPnts import GCPnts_UniformDeflection
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_WIRE
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Face, TopoDS_Shape, TopoDS_Wire, topods

from app.sketch.text_fonts import FONT_ALLOWLIST

_FONTS_DIR = Path(__file__).parent / "fonts"

# GCPnts_UniformDeflection's max chordal deviation: a share of the text's
# size, so that small lettering is as smooth as large, and never more than
# the second value (sketch units). Only affects nesting/containment classification and the client's
# own preview rendering - never the actual extruded solid's geometry,
# which `app.document.extrude.wire_for_profile` builds from this module's
# exact (non-tessellated) wires instead.
_DEFLECTION_PER_SIZE = 0.002
_MAX_DEFLECTION = 0.05

_registered_fonts: set[str] = set()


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


def _ensure_registered(font: str) -> None:
    if font in _registered_fonts:
        return
    font_path = _FONTS_DIR / FONT_ALLOWLIST[font]
    register_font(str(font_path), Font_FA_Regular)
    _registered_fonts.add(font)


def text_to_shape(content: str, font: str, size: float) -> TopoDS_Shape:
    """The raw `TopoDS_Shape` (a Compound of Faces, one per glyph, each
    already holed where the glyph needs it - see this module's own
    docstring) OCCT builds for `content` rendered in `font` at `size`
    (sketch units, same convention as every other entity's own
    coordinates) - derived from these inputs alone and never persisted (see
    `TextEntity`'s own docstring). The last few are kept in memory and
    SHARED between callers, so never change one in place: transform a copy.

    Each line and curve of an outline is its own Edge (`text_to_brep`'s last
    argument, `isCompositeCurve`, is False). True made each outline a single
    B-spline Edge with its corners inside it. OCCT's algorithms expect a
    smooth curve per Edge, so sampling cut corners off (an "I" lost a fifth
    of its area), volumes were wrong by up to half, and some Boss / Cut
    operations failed.

    Lies flat in the caller's local XY plane at Z=0, with the first
    glyph's own baseline origin at local (0, 0) - `app.sketch.profile.
    _text_profile`/`app.document.extrude.wire_for_profile` place this
    relative to the TextEntity's own anchor Point and rotation, exactly
    like every other entity's local-to-world placement.
    """
    if font not in FONT_ALLOWLIST:
        raise ValueError(f"Unknown font: {font!r}")
    if not content:
        raise ValueError("Text content cannot be empty")
    if size <= 0:
        raise ValueError("Text size must be positive")
    return _cached_shape(content, font, size)


@lru_cache(maxsize=64)
def _cached_shape(content: str, font: str, size: float) -> TopoDS_Shape:
    """Extruding asks for the same text once per outline (`text_contour_wire`), hence the cache."""
    _ensure_registered(font)
    return text_to_brep(content, font, Font_FA_Regular, size, False)


def _tessellate_wire(wire: TopoDS_Wire, size: float) -> list[tuple[float, float]]:
    """`wire` as a polygon: each of its edges discretized to within a
    deflection set by `size` via `GCPnts_UniformDeflection` - more points
    where the curve bends, fewer along straight stretches.

    The edges are taken in the order the wire holds them, each along its own
    curve: that is the order the font draws them in, end to start, all the
    way round (checked for every character of every bundled font). Not
    `BRepTools_WireExplorer`, the usual way to walk a wire: it stops at the
    first point the outline comes back to, which left one arm of Rajdhani's
    "*". Z is always 0 for this module's own shapes (see `text_to_shape`'s
    docstring), so only (x, y) is kept."""
    deflection = min(_MAX_DEFLECTION, size * _DEFLECTION_PER_SIZE)
    points: list[tuple[float, float]] = []
    edge_explorer = TopExp_Explorer(wire, TopAbs_EDGE)
    while edge_explorer.More():
        curve = BRepAdaptor_Curve(topods.Edge(edge_explorer.Current()))
        discretizer = GCPnts_UniformDeflection(curve, deflection)
        if discretizer.IsDone():
            for i in range(1, discretizer.NbPoints()):  # not the last point: it is the next edge's first
                point = discretizer.Value(i)
                points.append((point.X(), point.Y()))
        edge_explorer.Next()
    return points


def _bbox_key(shape: TopoDS_Shape) -> tuple[float, float, float, float]:
    box = Bnd_Box()
    brepbndlib.Add(shape, box)
    x_min, y_min, _, x_max, y_max, _ = box.Get()
    return (round(x_min, 4), round(y_min, 4), round(x_max, 4), round(y_max, 4))


def _ordered_faces(shape: TopoDS_Shape) -> list[TopoDS_Face]:
    """The glyph Faces of `shape` in a canonical order (by bounding box, left to right then bottom to top).
    OCCT's own Compound order is NOT stable between two `text_to_shape` calls for a font whose glyphs have overlapping
    contours (Roboto: several Faces per letter, the one carrying the hole at a different index on different calls),
    and `text_to_polygons` / `text_contour_wire` run in different calls but index into the same walk - so both go
    through this order, never the raw explorer's."""
    faces: list[TopoDS_Face] = []
    face_explorer = TopExp_Explorer(shape, TopAbs_FACE)
    while face_explorer.More():
        faces.append(topods.Face(face_explorer.Current()))
        face_explorer.Next()
    return sorted(faces, key=_bbox_key)


def _ordered_hole_wires(face: TopoDS_Face, outer_wire: TopoDS_Wire) -> list[TopoDS_Wire]:
    """Every wire of `face` except its outer one, in the same canonical (bounding box) order for the same reason."""
    holes: list[TopoDS_Wire] = []
    wire_explorer = TopExp_Explorer(face, TopAbs_WIRE)
    while wire_explorer.More():
        wire = topods.Wire(wire_explorer.Current())
        if not wire.IsSame(outer_wire):
            holes.append(wire)
        wire_explorer.Next()
    return sorted(holes, key=_bbox_key)


def text_to_polygons(
    content: str, font: str, size: float
) -> list[tuple[list[tuple[float, float]], list[list[tuple[float, float]]]]]:
    """One `(outer, holes)` pair per glyph Face in `text_to_shape`'s own
    output - `outer` and each of `holes` a tessellated `(x, y)` polygon
    (see `_tessellate_wire`) in the same local coordinate space
    `text_to_shape` itself uses. A pure-Python return type (no OCCT
    objects cross this function's boundary) - used by both
    `app.sketch.profile._text_profile` (nesting/containment
    classification against other sketch geometry - never for the actual
    extruded solid, which needs the exact, non-tessellated curve; see
    `text_to_shape`'s own docstring) and the preview-outline endpoint
    (client rendering, which only ever needs an approximation to draw).

    Confirmed by direct on-device testing that OCCT's own font-to-BRep
    conversion already resolves each glyph's own hole nesting correctly
    (e.g. "o" -> one Face, 2 wires: one outer ring, one inner counter) -
    `BRepTools.OuterWire` identifies which of a Face's wires is the outer
    one; every other wire on that Face is one of its holes.
    """
    shape = text_to_shape(content, font, size)
    contours: list[tuple[list[tuple[float, float]], list[list[tuple[float, float]]]]] = []
    for face in _ordered_faces(shape):
        outer_wire = breptools.OuterWire(face)
        outer = _tessellate_wire(outer_wire, size)
        holes = [_tessellate_wire(wire, size) for wire in _ordered_hole_wires(face, outer_wire)]
        contours.append((outer, holes))
    return contours


def text_contour_wire(
    content: str, font: str, size: float, contour_index: int, hole_index: int | None
) -> TopoDS_Wire:
    """The EXACT (non-tessellated) outer wire of glyph contour
    `contour_index` (`hole_index=None`), or its `hole_index`-th hole wire -
    walks `text_to_shape`'s result to the requested Face/wire by index,
    mirroring `text_to_polygons`'s own face/wire walk exactly so the two can never disagree about ordering (both go through
    `_ordered_faces` / `_ordered_hole_wires`).
    Used by `app.document.extrude.wire_for_profile` to build the actual
    extruded solid's geometry from the real curve - `text_to_polygons`'s
    own tessellated version exists only for nesting classification/
    preview rendering (see that function's own docstring), never for the
    solid itself, so the two must stay independently derivable from the
    same inputs rather than one being reconstructed from the other's
    (lossy) tessellation.
    """
    shape = text_to_shape(content, font, size)
    face = _ordered_faces(shape)[contour_index]
    outer_wire = breptools.OuterWire(face)
    if hole_index is None:
        return outer_wire
    holes = _ordered_hole_wires(face, outer_wire)
    if hole_index < len(holes):
        return holes[hole_index]
    raise IndexError(f"No hole {hole_index} on text contour {contour_index}")
