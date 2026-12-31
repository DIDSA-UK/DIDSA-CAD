"""OCCT geometry construction for ExtrudeFeature (Boss/Cut) - the Extrude
module described in the project brief's section 4.3, kept separate from
app.document.router the same way app.document.mesh's tessellation logic is.

Knows nothing about Sketch internals beyond what app.sketch already exposes
publicly (Profile, detect_profile, Sketch.points/entities) - mirrors the
brief's "Knows nothing about Sketch internals" requirement for Extrude.
"""

import contextlib
import contextvars
import copy
import dataclasses
import logging
import math
from collections.abc import Callable

from fastapi import HTTPException
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRep import BRep_Builder, BRep_Tool
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
from OCC.Core.BRepBuilderAPI import (
    BRepBuilderAPI_MakeEdge,
    BRepBuilderAPI_MakeFace,
    BRepBuilderAPI_MakePolygon,
    BRepBuilderAPI_MakeWire,
    BRepBuilderAPI_Transform,
)
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepLib import breplib
from OCC.Core.BRepOffsetAPI import BRepOffsetAPI_DraftAngle
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCC.Core.Geom import Geom_BezierCurve
from OCC.Core.GeomAbs import GeomAbs_BSplineSurface, GeomAbs_Circle, GeomAbs_Ellipse
from OCC.Core.gp import gp_Ax1, gp_Ax2, gp_Circ, gp_Dir, gp_Elips, gp_Pln, gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.GProp import GProp_GProps
from OCC.Core.ShapeAnalysis import ShapeAnalysis_Edge
from OCC.Core.ShapeUpgrade import ShapeUpgrade_ShapeConvertToBezier, ShapeUpgrade_UnifySameDomain
from OCC.Core.TColgp import TColgp_Array1OfPnt
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_REVERSED, TopAbs_SOLID, TopAbs_VERTEX
from OCC.Core.TopExp import TopExp_Explorer, topexp
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Edge, TopoDS_Face, TopoDS_Shape, TopoDS_Vertex, TopoDS_Wire, topods
from OCC.Core.TopTools import TopTools_IndexedDataMapOfShapeListOfShape, TopTools_IndexedMapOfShape, TopTools_ListOfShape

from app.document import body_cache, reference_history
from app.document.extrude_end import UpToFaceMisses, far_distance, trim_to_face
from app.document.reference_history import ReShapeHistory
from app.document.graph import (
    CycleError,
    _axis_dependency,
    _plane_ref_dependency,
    base_feature_id,
    build_feature_graph,
    topological_order,
)
from app.document.part_bodies import Copy, PartBodies
from app.document.shell_ops import thicken_capped_solid_to_solid, thicken_shell_to_solid
from app.document.plane_geometry import (
    resolve_planar_ellipse,
    is_mirrored_basis,
    resolve_ccw_arc_endpoints,
    resolve_planar_circle,
    world_point_to_basis,
)
from app.document.models import (
    BevelGearFeature,
    BevelGearType,
    BevelPairFeature,
    BooleanFeature,
    ChamferFeature,
    CurveFeature,
    DeleteBodyFeature,
    DeleteFaceFeature,
    ExtrudeEnd,
    ExtrudeFeature,
    ExtrudeSide,
    ExtrudeType,
    FabricationFeature,
    Feature,
    FillSurfaceFeature,
    FilletFeature,
    GearChainFeature,
    GearFeature,
    GearType,
    ImportFeature,
    KnitSurfaceFeature,
    ScaleBodyFeature,
    LoftFeature,
    LoftMode,
    LoftSurfaceFeature,
    MergeFeature,
    MergeMode,
    MirrorFeature,
    MoveBodyFeature,
    MoveFaceFeature,
    OffsetSurfaceFeature,
    Part,
    PatternFeature,
    PlanarSurfaceFeature,
    RigidTransform,
    PlaneRef,
    PlanetaryGearFeature,
    RackFeature,
    Sketch3DFeature,
    SpringFeature,
    WrapFeature,
    WrapOutput,
    RackType,
    ResolvedPlane,
    RevolveFeature,
    RevolveMode,
    RevolveSurfaceFeature,
    RuledSurfaceFeature,
    ShellFeature,
    SketchFeature,
    SolidFromSurfacesFeature,
    SplitFeature,
    SubShapeRef,
    SubShapeType,
    SurfaceFeature,
    SweepFeature,
    SweepMode,
    SweptSurfaceFeature,
    ThickenFeature,
    ThicknessDirection,
)
from app.sketch.models import (
    Arc,
    Circle,
    Ellipse,
    EllipseArc,
    Line,
    Sketch,
    SketchEntityRef,
    SketchEntityType,
    Spline,
    TextEntity,
)
from app.sketch.profile import OpenChainStatus, Profile, ProfileStatus, detect_open_chain, detect_profile, with_islands
from app.sketch.store import get_sketch_or_404, resolve_sketch_entity
from app.sketch.text_geometry import text_contour_wire
from app.sketch.text_path import PlacedText, placed_text

logger = logging.getLogger(__name__)

# C1/C2: an ExtrudeFeature's backing Sketch is extrudable whenever its
# Profile detection reports a usable boundary - a single nested profile
# (holes folded in) or a MultiProfile of disjoint outer profiles (each with
# its own holes). Every other status (NO_LOOP, BRANCH, INVALID_NESTING) has
# nothing extrudable to offer.
#
# Prompt F: public (no leading underscore) since app.document.revolve needs
# the identical set for its own Profile-usability check - a RevolveFeature's
# backing Sketch is "revolvable" under exactly the same condition an
# ExtrudeFeature's is "extrudable" under.
EXTRUDABLE_STATUSES = frozenset({ProfileStatus.CLOSED_LOOP, ProfileStatus.MULTIPLE_LOOPS})


def basis_normal(basis: ResolvedPlane) -> gp_Dir:
    x, y, z = basis.normal
    return gp_Dir(x, y, z)


def arc_axis(basis: ResolvedPlane, center_x: float, center_y: float) -> gp_Ax2:
    """The `gp_Ax2` an Arc's `gp_Circ` is built against - unlike Circle's
    own `axis` (built with the 2-argument `gp_Ax2(point, normal)`, whose X
    reference direction OCCT picks arbitrarily, harmless there since a full
    circle's edge construction never reads it), an Arc's edge is trimmed
    between two points via `BRepBuilderAPI_MakeEdge(gp_Circ, P1, P2)`,
    which *does* pick one of the circle's two possible arcs based on that
    reference direction (the trim always runs from P1 to P2 in the
    direction of increasing parameter/angle). Passing the sketch plane's
    own real local +X axis as the explicit 3rd argument pins that
    parametrization to exactly "standard CCW in the sketch's own local
    (x, y) coordinates" - the same convention the Arc class docstring
    documents and the client's 2D rendering must also use - rather than
    leaving it to whatever direction OCCT happens to auto-select.

    On a *mirrored* Sketch (`app.document.plane_geometry.apply_orientation`'s
    `flip`), `basis.x_axis` is itself negated - deliberately still used
    here as-is, not "corrected" back to a right-handed reference: a mirror
    transform is *supposed* to reverse apparent CCW/CW, and passing the
    real (possibly left-handed) `x_axis` straight through is what lets
    that reversal actually happen. See [wire_for_profile]'s own Arc branch
    for the other half of this - it swaps which Point is passed as P1 vs
    P2 whenever the basis is mirrored, which is the piece that actually
    needed fixing (confirmed by direct numeric simulation, not just
    reasoning about it - an earlier attempt at "fixing" *this* function
    instead, by deriving a canonicalized right-handed reference direction,
    produced the exact same wrong result the original code did)."""
    x, y, z = basis.x_axis
    return gp_Ax2(basis_point_to_world(basis, center_x, center_y), basis_normal(basis), gp_Dir(x, y, z))


def _ellipse_axis(basis: ResolvedPlane, center_x: float, center_y: float, rotation: float) -> gp_Ax2:
    """The `gp_Ax2` an Ellipse's `gp_Elips` is built against - `gp_Elips`
    always places its major axis along the `gp_Ax2`'s own X reference
    direction, so (mirroring `arc_axis`'s identical reasoning) that
    reference direction must be pinned explicitly rather than left to
    OCCT's arbitrary default: the sketch plane's own local +X axis,
    rotated in-plane by the Ellipse's own `rotation()` (the angle from
    local +X to its major-axis Point), giving a deterministic major-axis
    direction that matches the Ellipse class's own convention and the
    client's 2D rendering. Unlike Arc, a full (untrimmed) ellipse has no
    CCW-vs-CW ambiguity for [wire_for_profile] to get backwards on a
    mirrored Sketch - `gp_Elips`'s own major-axis line is direction-
    symmetric, so this never needed the swap-based fix Arc did."""
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    cos_r, sin_r = math.cos(rotation), math.sin(rotation)
    dx, dy, dz = xx * cos_r + yx * sin_r, xy * cos_r + yy * sin_r, xz * cos_r + yz * sin_r
    return gp_Ax2(basis_point_to_world(basis, center_x, center_y), basis_normal(basis), gp_Dir(dx, dy, dz))


def basis_point_to_world(basis: ResolvedPlane, x: float, y: float) -> gp_Pnt:
    """C3: `basis`'s local (x, y) -> world-space embedding - generalizes the
    fixed-plane-only `sketch_point_to_world` this replaces (see
    app.document.plane_geometry.sketch_basis_for_plane/_basis_point, the
    pure-Python twin of this function, which this must stay in sync with)
    to any `ResolvedPlane`, fixed or (C3) custom. A fixed plane's own
    `ResolvedPlane` (from `sketch_basis_for_plane`) reproduces the exact
    same world point the old per-`Plane`-enum dict lookup did, so every
    existing fixed-plane Sketch/Extrude is unaffected by this
    generalization."""
    ox, oy, oz = basis.origin
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    return gp_Pnt(ox + x * xx + y * yx, oy + x * xy + y * yy, oz + x * xz + y * yz)


def _text_world_transform(text: PlacedText, basis: ResolvedPlane) -> gp_Trsf:
    """The local (`text_to_shape`'s own space, the anchor at its origin) -> world
    transform for `text`'s own geometry: first rotated in-plane by
    `text.rotation_degrees` and translated to its anchor Point (both in
    the sketch's own local (x, y) space, mirroring `_ellipse_axis`'s
    identical "rotate the basis's own in-plane axes" composition), then
    embedded in world space via `basis` - composed directly into one 3x4
    affine matrix (`gp_Trsf.SetValues`) rather than two chained
    `BRepBuilderAPI_Transform` calls, avoiding a second full-shape copy.
    `text_to_shape`'s own shapes always lie flat at local Z=0, so this transform's Z-column
    coefficients (`basis.normal`) never actually get exercised by any
    coordinate this is applied to - included anyway to keep the matrix a
    genuine orthonormal 3D transform, not a degenerate 2D-only one.
    """
    rotation = math.radians(text.rotation_degrees)
    cos_r, sin_r = math.cos(rotation), math.sin(rotation)
    xx, xy, xz = basis.x_axis
    yx, yy, yz = basis.y_axis
    nx, ny, nz = basis.normal
    # The world-space direction local +x/+y each map along, after the
    # in-plane rotation - same composition _ellipse_axis uses for its own
    # rotated major-axis direction.
    x_prime = (cos_r * xx + sin_r * yx, cos_r * xy + sin_r * yy, cos_r * xz + sin_r * yz)
    y_prime = (-sin_r * xx + cos_r * yx, -sin_r * xy + cos_r * yy, -sin_r * xz + cos_r * yz)
    translation = basis_point_to_world(basis, text.x, text.y)

    trsf = gp_Trsf()
    trsf.SetValues(
        x_prime[0], y_prime[0], nx, translation.X(),
        x_prime[1], y_prime[1], ny, translation.Y(),
        x_prime[2], y_prime[2], nz, translation.Z(),
    )
    return trsf


def wire_for_profile(sketch: Sketch, profile: Profile, basis: ResolvedPlane):
    """A Profile is a standalone Circle/Ellipse/Text contour (see
    app.sketch.profile._circle_profile/_ellipse_profile/_text_profile,
    which all pack the owning entity's own id into `line_ids` rather than
    a Line chain), a pure Line-chain polygon (the common case), or a
    Line/Arc/Spline-chain mixing straight and curved segments (e.g. a
    rounded-corner rectangle) - each needs a different OCCT wire
    construction.

    On-device feedback: public (no leading underscore) since
    `app.document.sweep` also needs a bare outer wire (not the full
    `face_for_profile` face) - `BRepOffsetAPI_MakePipeShell.Add` rejects a
    `TopoDS_Face` outright (`BRepFill_Section: bad shape type of section`),
    it only accepts a Wire/Edge/Vertex as one swept "section"."""
    if len(profile.line_ids) == 1 and isinstance(sketch.entities.get(profile.line_ids[0]), Circle):
        circle = sketch.entities[profile.line_ids[0]]
        center = sketch.points[circle.center_point_id]
        radius = circle.radius(sketch.points)
        axis = gp_Ax2(basis_point_to_world(basis, center.x, center.y), basis_normal(basis))
        edge = BRepBuilderAPI_MakeEdge(gp_Circ(axis, radius)).Edge()
        return BRepBuilderAPI_MakeWire(edge).Wire()

    if len(profile.line_ids) == 1 and isinstance(sketch.entities.get(profile.line_ids[0]), Ellipse):
        ellipse = sketch.entities[profile.line_ids[0]]
        center = sketch.points[ellipse.center_point_id]
        major_radius = ellipse.major_radius(sketch.points)
        rotation = ellipse.rotation(sketch.points)
        axis = _ellipse_axis(basis, center.x, center.y, rotation)
        # gp_Elips requires MajorRadius >= MinorRadius - Ellipse.major_
        # radius/minor_radius derive which axis is actually longer from
        # their live distances (see that method's own doc comment), so
        # this holds no matter which of the two DistanceConstraints was
        # last edited past the other's length, not just at creation time.
        edge = BRepBuilderAPI_MakeEdge(gp_Elips(axis, major_radius, ellipse.minor_radius(sketch.points))).Edge()
        return BRepBuilderAPI_MakeWire(edge).Wire()

    if len(profile.line_ids) == 1 and isinstance(sketch.entities.get(profile.line_ids[0]), TextEntity):
        # A Text contour's own boundary (`profile.text_vertices`) is only
        # a coarse tessellation, used for profile.py's nesting/containment
        # classification, never for the actual solid - the real wire is
        # the EXACT curve `app.sketch.text_geometry.text_contour_wire`
        # makes from the font's own outlines (see that function's own
        # docstring for why it can't just be
        # reconstructed from the tessellation), placed in world space via
        # `_text_world_transform` (see that function's own doc comment).
        text = placed_text(sketch, sketch.entities[profile.line_ids[0]])
        local_wire = text_contour_wire(text.style, profile.text_contour_index, profile.text_hole_index)
        transform = _text_world_transform(text, basis)
        return topods.Wire(BRepBuilderAPI_Transform(local_wire, transform, True).Shape())

    if not any(
        isinstance(sketch.entities.get(entity_id), (Arc, EllipseArc, Spline)) for entity_id in profile.line_ids
    ):
        polygon = BRepBuilderAPI_MakePolygon()
        for point_id in profile.point_ids:
            point = sketch.points[point_id]
            polygon.Add(basis_point_to_world(basis, point.x, point.y))
        polygon.Close()
        return polygon.Wire()

    # A Line/Arc/Spline-mixed chain: BRepBuilderAPI_MakePolygon has no
    # notion of a curved segment at all, so each hop is built as its own
    # edge(s) (straight for a Line, a trimmed circular arc for an Arc, one
    # cubic Bezier edge per internal segment for a Spline) and stitched
    # together via BRepBuilderAPI_MakeWire, which matches shared vertices
    # regardless of each edge's own parametric direction - so an Arc edge
    # is always built from its own canonical start->end Points (see the
    # Arc class docstring's CCW convention), never from
    # `point_ids[i]`/`point_ids[i+1]` order, which depends on which
    # direction profile.py's graph walk happened to trace this loop in and
    # would otherwise risk picking the circle's *other* (wrong) arc
    # between the same two points. A Spline's own internal through-points
    # (everything between its first and last) never appear in
    # `profile.point_ids` at all - only the two ends profile.py's walk
    # treats as this hop's connection points do - so its own `segments()`
    # (in the Spline's own through_point_ids order) is walked directly,
    # reversed when the walk traced it back-to-front (mirroring Arc's own
    # "never infer direction from point_ids order" reasoning).
    wire_maker = BRepBuilderAPI_MakeWire()
    point_count = len(profile.point_ids)
    for i in range(point_count):
        entity = sketch.entities[profile.line_ids[i]]
        if isinstance(entity, Arc):
            center = sketch.points[entity.center_point_id]
            radius = entity.radius(sketch.points)
            axis = arc_axis(basis, center.x, center.y)
            start = sketch.points[entity.start_point_id]
            end = sketch.points[entity.end_point_id]
            # Bug fix (on-device feedback: a Slot's own semicircular
            # end-cap Arcs came out concave instead of convex, and a
            # Trim/Extend-closed Arc+Line loop extruded the wrong,
            # excluded side - both only on a *mirrored* Sketch): a mirror
            # transform genuinely does reverse apparent CCW/CW for
            # anything embedded through it, which `arc_axis` (passing the
            # real, possibly left-handed `basis.x_axis` straight to OCCT)
            # already correctly allows for - what still needs to flip in
            # step with it is *which* Point plays P1 vs P2 for
            # `BRepBuilderAPI_MakeEdge(gp_Circ, P1, P2)`'s own "CCW from
            # P1 to P2" trim, matching how the same mirror reverses the
            # Arc's own local `start` -> `end` sweep once embedded in
            # world space. Confirmed by direct numeric simulation (see
            # `is_mirrored_basis`'s own doc comment) - not by reasoning
            # about it, since an earlier fix attempt (adjusting the axis's
            # own reference direction instead of swapping P1/P2) turned
            # out to reproduce the exact same wrong arc the original bug
            # did.
            p1, p2 = (end, start) if is_mirrored_basis(basis) else (start, end)
            edge = BRepBuilderAPI_MakeEdge(
                gp_Circ(axis, radius),
                basis_point_to_world(basis, p1.x, p1.y),
                basis_point_to_world(basis, p2.x, p2.y),
            ).Edge()
            wire_maker.Add(edge)
        elif isinstance(entity, EllipseArc):
            # The elliptical analogue of the Arc branch immediately above -
            # `BRepBuilderAPI_MakeEdge(gp_Elips, P1, P2)` is a real OCCT
            # overload (OCCT trims an ellipse between two points on it the
            # same way it trims a circle: CCW from P1 to P2 in the curve's
            # own increasing-parameter direction), so this mirrors that
            # branch's structure exactly, swapping gp_Circ/radius for
            # gp_Elips/major+minor radius and `arc_axis` for `_ellipse_axis`
            # (which needs the EllipseArc's own rotation too, unlike a
            # circle's axis). The same mirrored-basis P1/P2 swap is applied
            # here by direct analogy to Arc's own fix, on the reasoning that
            # OCCT's CCW-from-P1-trim convention is a general property of
            # how it parametrizes *any* closed conic curve (gp_Circ and
            # gp_Elips alike), not something specific to circles - but
            # unlike Arc's own fix, this has not been independently
            # re-confirmed by direct numeric simulation against real OCCT
            # (no pythonocc-core install available in this environment - see
            # this feature's own PR description) and should be treated as
            # reasoned-but-unverified until exercised on-device against a
            # mirrored Sketch containing a partial ellipse.
            center = sketch.points[entity.center_point_id]
            major_radius = entity.major_radius(sketch.points)
            minor_radius = entity.minor_radius(sketch.points)
            rotation = entity.rotation(sketch.points)
            axis = _ellipse_axis(basis, center.x, center.y, rotation)
            start = sketch.points[entity.start_point_id]
            end = sketch.points[entity.end_point_id]
            p1, p2 = (end, start) if is_mirrored_basis(basis) else (start, end)
            edge = BRepBuilderAPI_MakeEdge(
                gp_Elips(axis, major_radius, minor_radius),
                basis_point_to_world(basis, p1.x, p1.y),
                basis_point_to_world(basis, p2.x, p2.y),
            ).Edge()
            wire_maker.Add(edge)
        elif isinstance(entity, Spline):
            segments = entity.segments()
            if profile.point_ids[i] == entity.through_point_ids[-1]:
                segments = [(p3, p2, p1, p0) for (p0, p1, p2, p3) in reversed(segments)]
            for p0_id, p1_id, p2_id, p3_id in segments:
                poles = TColgp_Array1OfPnt(1, 4)
                for index, point_id in enumerate((p0_id, p1_id, p2_id, p3_id), start=1):
                    point = sketch.points[point_id]
                    poles.SetValue(index, basis_point_to_world(basis, point.x, point.y))
                curve = Geom_BezierCurve(poles)
                wire_maker.Add(BRepBuilderAPI_MakeEdge(curve).Edge())
        else:
            a = sketch.points[profile.point_ids[i]]
            b = sketch.points[profile.point_ids[(i + 1) % point_count]]
            edge = BRepBuilderAPI_MakeEdge(
                basis_point_to_world(basis, a.x, a.y),
                basis_point_to_world(basis, b.x, b.y),
            ).Edge()
            wire_maker.Add(edge)
    return wire_maker.Wire()


def _wire_normal(wire: TopoDS_Wire) -> gp_Dir:
    """The outward normal of the planar face `wire` alone would bound, used
    only to compare relative winding direction between an outer wire and a
    candidate inner (hole) wire (see `face_for_profile`) - not a
    meaningful normal on its own once wires are combined into one face.

    `BRepBuilderAPI_MakeFace.Add` does not reorient wires for you: the
    caller is responsible for making sure each inner wire winds the
    opposite way around from the outer one. `wire_for_profile` gives no
    such guarantee (a Line-chain loop's winding direction is whatever
    order `profile.py`'s graph walk happened to trace it in, and a Circle's
    is fixed by `plane_normal`), so rather than trying to reason about
    winding direction analytically, this asks OCCT directly: build a
    standalone face from just this one wire and read back its actual
    surface normal (correcting for TopAbs_REVERSED, which flips a face's
    effective normal without changing its underlying surface).
    """
    face = BRepBuilderAPI_MakeFace(wire).Face()
    normal = BRepAdaptor_Surface(face, True).Plane().Axis().Direction()
    if face.Orientation() == TopAbs_REVERSED:
        normal = normal.Reversed()
    return normal


def face_for_profile(sketch: Sketch, profile: Profile, basis: ResolvedPlane):
    """Builds `profile`'s face, punching a hole for each of its
    `inner_loops` (C1) via `BRepBuilderAPI_MakeFace.Add` - the standard
    OCCT idiom for a face-with-holes (BRepBuilderAPI_MakeFace(outerWire)
    then .Add(innerWire) per inner boundary, before the face is passed to
    BRepPrimAPI_MakePrism). Each inner wire is reversed relative to the
    outer one first (see `_wire_normal`) since `.Add` does not do this
    itself and Add-ing a hole wire with the same winding as the outer
    produces an invalid/doubled face instead of a hole.

    Prompt F: public (no leading underscore) since app.document.revolve also
    builds a face-with-holes from a Profile before passing it to
    `BRepPrimAPI_MakeRevol`, the same shape `_prism_for_profile` below
    already needs before `BRepPrimAPI_MakePrism`."""
    outer_wire = wire_for_profile(sketch, profile, basis)
    face_maker = BRepBuilderAPI_MakeFace(outer_wire)
    if profile.inner_loops:
        outer_normal = _wire_normal(outer_wire)
        for inner_loop in profile.inner_loops:
            inner_wire = wire_for_profile(sketch, inner_loop, basis)
            if _wire_normal(inner_wire).Dot(outer_normal) > 0:
                inner_wire = inner_wire.Reversed()
            face_maker.Add(inner_wire)
    return face_maker.Face()


# Workstream 12 (docs/ai-modelling/12-provenance-edge-selectors.md): a
# small, real-world-coordinate tolerance for matching a sketch Point's own
# known world position (via `basis_point_to_world`) against a face's real
# OCCT vertex/edge positions - loose enough to absorb ordinary floating-
# point noise from OCCT's own construction/transform, tight enough to
# never conflate two genuinely distinct profile points.
_PROVENANCE_TOLERANCE = 1e-6


def _profile_boundary_shapes(
    sketch: Sketch, profile: Profile, basis: ResolvedPlane, face, transform: gp_Trsf | None = None
) -> tuple[dict[str, TopoDS_Vertex], dict[str, TopoDS_Edge]]:
    """Workstream 12: matches `face`'s own vertices/edges - re-explored
    directly from `face` itself, never a separately-held wire reference
    (`.Generated()`/`.Modified()` silently return nothing otherwise,
    confirmed by that workstream's own spike) - back to the sketch Point/
    Line ids that placed them, purely by real-world coordinate. `transform`,
    if given, is applied to each sketch point's own world position before
    matching (needed for Extrude, whose actual prism face is `face` moved
    to `start_distance` first - see `_prism_for_profile`; Revolve/Sweep
    pass None, since their own face/wire is used exactly as `face_for_
    profile`/`wire_for_profile` built it, with no further transform).
    `face` itself may be a Face, Wire, or any other `TopoDS_Shape` -
    `TopExp_Explorer` doesn't care, and Sweep passes a bare Wire here (see
    `resolve_sweep_from_bodies`).

    A single Line/Arc/Spline hop's own edge is identified purely by its two
    named endpoint coordinates (via `profile.point_ids[i]`/`point_ids[i+1]`
    wrapping around - see `Profile`'s own docstring for this loop
    convention), never by which `wire_for_profile` construction branch
    built it - this is why one matching routine covers the polygon-fast-
    path and the mixed Line/Arc/Spline path identically, with no need to
    track per-branch construction details. A Spline's own interior
    through-points never appear in `profile.point_ids` at all, so they're
    simply never matched - only each hop's two connection endpoints are,
    exactly the granularity a `sketch_point`/`sketch_line` plan step can
    name anyway.

    Empty for a single-entity profile (Circle/Ellipse/Text) - there is no
    per-hop line/point to distinguish, and the AI-plan schema's
    `sketch_line_ref`/`sketch_point_ref` can never name one of those entity
    types' own sub-parts anyway (they only ever name a `sketch_point`/
    `sketch_line` step). Applies per loop: `profile`'s own outer loop and each
    of its `inner_loops` (holes) are matched independently."""
    def world_point(point_id: str) -> gp_Pnt:
        point = sketch.points[point_id]
        pnt = basis_point_to_world(basis, point.x, point.y)
        return pnt.Transformed(transform) if transform is not None else pnt

    face_vertices: list[TopoDS_Vertex] = []
    explorer = TopExp_Explorer(face, TopAbs_VERTEX)
    while explorer.More():
        face_vertices.append(topods.Vertex(explorer.Current()))
        explorer.Next()

    face_edges: list[TopoDS_Edge] = []
    explorer = TopExp_Explorer(face, TopAbs_EDGE)
    while explorer.More():
        face_edges.append(topods.Edge(explorer.Current()))
        explorer.Next()

    def edge_endpoints(edge: TopoDS_Edge) -> tuple[gp_Pnt, gp_Pnt]:
        v1, v2 = TopoDS_Vertex(), TopoDS_Vertex()
        topexp.Vertices(edge, v1, v2)
        return BRep_Tool.Pnt(v1), BRep_Tool.Pnt(v2)

    point_to_vertex: dict[str, TopoDS_Vertex] = {}
    line_to_edge: dict[str, TopoDS_Edge] = {}

    # The outer loop and every hole loop (`profile.inner_loops`, e.g. the
    # inner rectangle of a hollow section drawn in the same Sketch) are
    # matched identically - a hole's own corner points/lines are just as
    # nameable by an `edge_from_sketch_point`/`edge_from_sketch_line` plan
    # selector as the outer loop's.
    for loop in (profile, *profile.inner_loops):
        if len(loop.line_ids) == 1 and isinstance(sketch.entities.get(loop.line_ids[0]), (Circle, Ellipse, TextEntity)):
            continue
        point_ids = loop.point_ids
        point_world = {point_id: world_point(point_id) for point_id in point_ids}

        for point_id, target in point_world.items():
            for vertex in face_vertices:
                if BRep_Tool.Pnt(vertex).Distance(target) < _PROVENANCE_TOLERANCE:
                    point_to_vertex[point_id] = vertex
                    break

        count = len(point_ids)
        for i, line_id in enumerate(loop.line_ids):
            p1 = point_world[point_ids[i]]
            p2 = point_world[point_ids[(i + 1) % count]]
            for edge in face_edges:
                e1, e2 = edge_endpoints(edge)
                if (e1.Distance(p1) < _PROVENANCE_TOLERANCE and e2.Distance(p2) < _PROVENANCE_TOLERANCE) or (
                    e1.Distance(p2) < _PROVENANCE_TOLERANCE and e2.Distance(p1) < _PROVENANCE_TOLERANCE
                ):
                    line_to_edge[line_id] = edge
                    break

    return point_to_vertex, line_to_edge


def _rounded_point(pnt: gp_Pnt) -> tuple[float, float, float]:
    return (round(pnt.X(), 6), round(pnt.Y(), 6), round(pnt.Z(), 6))


def edge_vertex_key_set(edge: TopoDS_Edge) -> frozenset[tuple[float, float, float]]:
    """The rounded real-world coordinates of `edge`'s two endpoints, as a
    frozenset - a shape-independent identity for a straight lateral edge
    (two different `TopoDS_Shape` objects built from the same underlying
    geometry, e.g. a Body before and after a later Fillet/Chamfer modifies
    an *unrelated* part of it, agree on this even though `topexp.MapShapes`'
    own per-shape edge *index* for that same edge is not guaranteed to -
    see `app.document.ai_plan_edges._resolve_provenance_selector`'s own
    doc comment for why that distinction matters. No leading underscore -
    used across module boundaries (`app.document.ai_plan_edges`), unlike
    `_rounded_point` above, which stays module-private."""
    v1, v2 = TopoDS_Vertex(), TopoDS_Vertex()
    topexp.Vertices(edge, v1, v2)
    return frozenset({_rounded_point(BRep_Tool.Pnt(v1)), _rounded_point(BRep_Tool.Pnt(v2))})


def _far_edge_in_lateral_face(lateral_face, queried_edge: TopoDS_Edge) -> TopoDS_Edge | None:
    """Workstream 12: the one edge of `lateral_face` (a `.Generated(queried_
    edge)` result - always 4 edges for a straight profile edge swept into a
    lateral wall) that shares no vertex with `queried_edge` itself -
    confirmed by that workstream's own spike as a purely topological (no
    vector-direction math) way to pick the "far" counterpart, which
    generalizes to Revolve's curved lateral faces too."""
    queried_keys = edge_vertex_key_set(queried_edge)
    explorer = TopExp_Explorer(lateral_face, TopAbs_EDGE)
    while explorer.More():
        candidate = topods.Edge(explorer.Current())
        if edge_vertex_key_set(candidate).isdisjoint(queried_keys):
            return candidate
        explorer.Next()
    return None


def _edge_index(edge_map: TopTools_IndexedMapOfShape, edge: TopoDS_Edge) -> int | None:
    """The 0-based index `app.document.ai_plan_edges`/`SubShapeRef` already
    use, or `None` if `edge` isn't found in `edge_map` at all (defensive
    only - shouldn't happen for an edge that came from the same shape
    `edge_map` was built from)."""
    index = edge_map.FindIndex(edge)
    return (index - 1) if index > 0 else None


EdgeProvenanceEntry = tuple[int, frozenset[tuple[float, float, float]]]


def _edge_provenance_from_builder(
    builder, point_to_vertex: dict[str, TopoDS_Vertex], line_to_edge: dict[str, TopoDS_Edge], final_shape: TopoDS_Shape
) -> dict[str, dict[str, EdgeProvenanceEntry]] | None:
    """Workstream 12: `{"points": {...}, "lines_near": {...}, "lines_far":
    {...}}`, each mapping a real sketch entity id to an `EdgeProvenanceEntry`
    - a 0-based real edge index into `final_shape`'s own `topexp.MapShapes`
    scheme (the same one `app.document.ai_plan_edges` already uses), paired
    with that same edge's own `edge_vertex_key_set` real-world-coordinate
    identity - built by querying `.Generated()`/`.Modified()` on `builder`
    (the exact live object that just constructed `final_shape` - see this
    module's own spike findings, `docs/ai-modelling/12-provenance-edge-
    selectors.md`, for why `.Generated()` returns nothing for a shape not
    literally the one the builder was given). Returns `None` if nothing at
    all resolved (every point/line failed to match - not expected in
    practice, defensive only).

    Bug fix (on-device feedback, "fillets consistently failing to find
    their target edges"): the coordinate half of each entry exists because
    the index half is only ever valid against `final_shape` itself - the
    *pristine*, just-built Extrude/Revolve/Sweep body, computed once and
    cached (`_record_feature_edge_provenance` below) for reuse by every
    later Fillet/Chamfer step that targets the same Body via `edges.of`.
    `app.document.ai_plan_edges._resolve_provenance_selector` needs to
    resolve against that Body's *current* shape, which for the second (and
    every later) Fillet/Chamfer step in a chain is no longer `final_shape`
    at all - it's already been rebuilt by the prior Fillet/Chamfer's own
    `BRepFilletAPI_MakeFillet`/`BRepFilletAPI_MakeChamfer`. Confirmed by an
    on-device spike that `topexp.MapShapes`' own edge-index ordering is not
    preserved by that rebuild even for edges the prior operation never
    touched (an untouched corner's own lateral edge silently moved from
    index 13 to a real-but-unrelated edge on re-resolution) - so a caller
    trusting the cached index verbatim against a Body a prior Fillet/
    Chamfer already modified can silently target the wrong edge (or, if the
    wrong edge can't take the requested radius, fail with a confusing
    `fillet_failed`/`chamfer_failed`) instead of the intended corner. Real-
    world coordinates, unlike a `topexp.MapShapes` index, are stable across
    that rebuild for any edge the prior operation didn't itself touch (the
    same spike confirmed the original edge is still findable, just at a
    different index) - so the resolver re-locates the edge by this anchor
    against the Body's own live topology at resolution time instead of
    trusting the index directly, falling back to the index only as the
    initial candidate to check as a cheap fast path."""
    edge_map = TopTools_IndexedMapOfShape()
    topexp.MapShapes(final_shape, TopAbs_EDGE, edge_map)

    points: dict[str, EdgeProvenanceEntry] = {}
    for point_id, vertex in point_to_vertex.items():
        for generated in builder.Generated(vertex):
            if generated.ShapeType() == TopAbs_EDGE:
                edge = topods.Edge(generated)
                index = _edge_index(edge_map, edge)
                if index is not None:
                    points[point_id] = (index, edge_vertex_key_set(edge))
            break

    lines_near: dict[str, EdgeProvenanceEntry] = {}
    lines_far: dict[str, EdgeProvenanceEntry] = {}
    for line_id, edge in line_to_edge.items():
        near_index = _edge_index(edge_map, edge)
        if near_index is not None:
            lines_near[line_id] = (near_index, edge_vertex_key_set(edge))
        for generated in builder.Generated(edge):
            if generated.ShapeType() == TopAbs_FACE:
                far_edge = _far_edge_in_lateral_face(generated, edge)
                if far_edge is not None:
                    far_index = _edge_index(edge_map, far_edge)
                    if far_index is not None:
                        lines_far[line_id] = (far_index, edge_vertex_key_set(far_edge))
            break

    if not points and not lines_near and not lines_far:
        return None
    return {"points": points, "lines_near": lines_near, "lines_far": lines_far}


# Workstream 12: a part-scoped cache of the real edge-index provenance an
# ExtrudeFeature/RevolveFeature/SweepFeature's own construction produced
# the last time `_solid_for_extrude_feature`/`resolve_revolve_from_bodies`/
# `resolve_sweep_from_bodies` actually ran its step - read back by `app.
# document.ai_plan_edges`'s `EDGE_FROM_SKETCH_POINT`/`EDGE_FROM_SKETCH_LINE`
# selectors. Deliberately mirrors `_feature_warnings_cache` below exactly
# (a separate dict, not an addition to `body_cache._CheckpointChain`'s own
# snapshots) - see that cache's own docstring for the full "piggyback on
# body_cache's invalidation for free" reasoning, which applies identically
# here even though the two caches serve different consumers.
_feature_edge_provenance_cache: dict[str, dict[str, dict[str, dict[str, EdgeProvenanceEntry]]]] = {}


def clear_feature_edge_provenance_cache() -> None:
    """Mirrors `clear_feature_warnings_cache` exactly - called from the
    same place (`app.document.store.replace_document`) for the same
    reason."""
    _feature_edge_provenance_cache.clear()


def _record_feature_edge_provenance(
    part: Part, feature_id: str, provenance: dict[str, dict[str, EdgeProvenanceEntry]], excluded_feature_ids: frozenset[str]
) -> None:
    """Mirrors `_record_feature_warnings` exactly, including its own
    `excluded_feature_ids` guard (see that function's own doc comment) - a
    rollback preview's or a create/update entry point's own self-exclusion
    validation must never overwrite this cache's "real current state"
    entry."""
    if excluded_feature_ids:
        return
    _feature_edge_provenance_cache.setdefault(part.id, {})[feature_id] = provenance


def cached_feature_edge_provenance(part: Part, feature_id: str) -> dict[str, dict[str, EdgeProvenanceEntry]] | None:
    """The edge-index provenance most recently recorded for `feature_id`,
    or `None` if never recorded - no matching profile shape, a
    MultiProfile/fused/cut/`target_body_ids`-non-empty case (see each
    construction site's own "only the common single-profile, no-target
    case" comment), or this Feature's step genuinely hasn't run since the
    last `clear_feature_edge_provenance_cache()`. Callers should call
    `compute_part_bodies(part)` first, same as `cached_feature_warnings`
    already documents. Each entry's index is only valid against the exact
    pristine shape this Feature's own construction last produced - a caller
    resolving against a Body a later Fillet/Chamfer has since modified must
    re-locate the edge by the entry's own coordinate anchor instead of
    trusting the index directly (see `_edge_provenance_from_builder`'s own
    doc comment)."""
    return _feature_edge_provenance_cache.get(part.id, {}).get(feature_id)


def _thin_extrude_failed(feature_id: str, reason: str | None = None) -> HTTPException:
    """A structurally-valid thin Extrude (a real profile, a nonzero
    thickness) that OCCT nonetheless couldn't thicken into a solid -
    mirrors `app.document.loft._loft_failed`'s own "resolvable parameters,
    unresolvable geometry" distinction. `reason` (`too_thick`, `overlaps`,
    `offset_failed`) for the walls `thin_profile` builds: an open line, or a
    direction."""
    detail = {"type": "thin_extrude_failed", "feature_id": feature_id}
    if reason is not None:
        detail["reason"] = reason
    return HTTPException(status_code=422, detail=detail)


# The errors that are about one Extrude only, so that a rebuild leaves it out with a warning instead of failing the whole Part.
_OWN_FAILURES = frozenset(
    {
        "invalid_profile_ref",
        "direction_in_sketch_plane",
        "draft_not_supported",
        "draft_multi_profile",
        "invalid_end",
        "through_all_needs_cut",
        "up_to_face_misses",
    }
)
# The same for a Sweep.
_SWEEP_FAILURES = frozenset({"invalid_path_ref", "disconnected_path", "sweep_failed", "thin_sweep_failed", "invalid_profile_ref"})
# And for a Wrap (`app.document.wrap`).
_WRAP_FAILURES = frozenset(
    {
        "wrap_face_not_supported",
        "wrap_sketch_not_along_axis",
        "wrap_overlaps_itself",
        "wrap_too_deep",
        "wrap_past_the_end",
        "wrap_misses_face",
        "wrap_failed",
        "invalid_profile_ref",
    }
)
_LEFT_OUT_BECAUSE = {
    "no_usable_profile": "Its sketch no longer has a closed shape",
    "no_usable_profile_thin": "Its sketch no longer has a closed shape or one single open line",
    "invalid_profile_ref": "A shape it was made from is no longer in the sketch",
    "draft_multi_profile": "Its sketch now has several shapes, and draft works with one",
    "direction_in_sketch_plane": "Its direction now lies in the sketch plane",
    "thin_extrude_failed": "Its wall no longer fits",
    "missing_reference": "The face, plane or edge it uses is lost",
    "missing_plane": "The plane it stops at is gone",
    "up_to_face_misses": "The face it stops at no longer covers the whole profile",
    "invalid_path_ref": "Its path is lost",
    "disconnected_path": "Its path is no longer in one piece",
    "thin_sweep_failed": "Its wall no longer fits",
    "wrap_face_not_supported": "The face it is on is no longer round",
    "wrap_sketch_not_along_axis": "Its sketch now faces along the axis of the face",
    "wrap_overlaps_itself": "It now runs into itself",
    "wrap_too_deep": "Its height now reaches the middle of the face",
    "wrap_past_the_end": "It now reaches the tip of the cone or a pole of the sphere",
    "wrap_misses_face": "Its sketch no longer lands on the face",
}


def _left_out_warning(feature: ExtrudeFeature | SweepFeature | WrapFeature, code: str) -> str:
    """The one warning of an Extrude, Sweep or Wrap that a rebuild leaves out. `no_usable_profile` is no error: the Sketch has nothing to use."""
    thin = code == "no_usable_profile" and not isinstance(feature, WrapFeature) and feature.thickness is not None
    sentence = _LEFT_OUT_BECAUSE.get(f"{code}_thin" if thin else code, "It can no longer be built")
    return f"{code}: {sentence}, so this {feature.type.capitalize()} is left out."


class OwnReferenceUnresolved(HTTPException):
    """An Extrude's `direction_ref` or `end_ref`, or a Sweep's path edge or curve, that no longer resolves: the same answer to a create or an update as the error it wraps, but
    a rebuild can tell it from the `missing_reference` of the Sketch's own plane, which must fail the whole request."""


def draft_not_supported(with_: str) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "draft_not_supported", "with": with_})


# A direction closer to the Sketch plane than this gives no usable solid.
_MIN_DIRECTION_ANGLE = math.radians(1.0)


def _extrude_direction(
    part: Part,
    feature: ExtrudeFeature,
    basis: ResolvedPlane,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> gp_Dir:
    """The unit direction the distances run along: the Sketch's normal, or `direction_ref`, turned round when it points against it."""
    from app.document.origin_refs import axis_ref_direction

    normal = basis_normal(basis)
    if feature.direction_ref is None:
        return normal
    try:
        direction = axis_ref_direction(part, bodies_so_far, feature.direction_ref, excluded_feature_ids)
    except OwnReferenceUnresolved:
        raise
    except HTTPException as error:
        raise OwnReferenceUnresolved(status_code=error.status_code, detail=error.detail) from None
    along_normal = direction.Dot(normal)
    if abs(along_normal) < math.sin(_MIN_DIRECTION_ANGLE):
        raise HTTPException(status_code=422, detail={"type": "direction_in_sketch_plane"})
    return direction if along_normal > 0 else direction.Reversed()


def invalid_end(reason: str) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "invalid_end", "reason": reason})


def refuse_impossible_end(
    extrude_type: ExtrudeType, end_type: ExtrudeEnd, end_side: ExtrudeSide, end_ref: PlaneRef | None, draft_angle: float | None
) -> None:
    """Which end choices go together (docs/extrude-scope.md, P2 and P3). For the router, and for a file that was written by hand."""
    if (end_ref is not None) != (end_type == ExtrudeEnd.UP_TO_FACE):
        raise invalid_end("not_wanted" if end_ref is not None else "missing")
    if end_type == ExtrudeEnd.DISTANCE:
        return
    if end_type == ExtrudeEnd.UP_TO_FACE and end_side == ExtrudeSide.BOTH:
        raise invalid_end("both_sides")
    if end_type == ExtrudeEnd.THROUGH_ALL and extrude_type != ExtrudeType.CUT:
        raise HTTPException(status_code=422, detail={"type": "through_all_needs_cut"})
    if draft_angle is not None:
        raise draft_not_supported(end_type.value)


def _moved_along(section: TopoDS_Shape, direction: gp_Dir, distance: float) -> TopoDS_Shape:
    move = gp_Trsf()
    move.SetTranslation(gp_Vec(direction).Multiplied(distance))
    return BRepBuilderAPI_Transform(section, move, True).Shape()


# What makes the solid of one flat cross-section lying in the Sketch plane.
_Push = Callable[[TopoDS_Shape], TopoDS_Shape]


def _push_between(direction: gp_Dir, start: float, end: float) -> _Push:
    along = gp_Vec(direction).Multiplied(end - start)
    return lambda section: BRepPrimAPI_MakePrism(_moved_along(section, direction, start), along).Shape()


def _end_face(
    part: Part, ref: PlaneRef, bodies_so_far: dict[str, TopoDS_Shape], excluded_feature_ids: frozenset[str]
) -> TopoDS_Face:
    """The face to stop at, flat or curved. A plane is a small face on it: `trim_to_face` carries a flat face on by itself."""
    from app.document.create_plane import resolve_plane_ref

    try:
        if ref.face_ref is not None:
            return topods.Face(resolve_subshape_from_bodies(bodies_so_far, ref.face_ref))
        plane = resolve_plane_ref(part, bodies_so_far, ref, excluded_feature_ids)
    except OwnReferenceUnresolved:
        raise
    except HTTPException as error:
        raise OwnReferenceUnresolved(status_code=error.status_code, detail=error.detail) from None
    return BRepBuilderAPI_MakeFace(gp_Pln(gp_Pnt(*plane.origin), gp_Dir(*plane.normal)), -1.0, 1.0, -1.0, 1.0).Face()


def _push_for(
    part: Part,
    feature: ExtrudeFeature,
    basis: ResolvedPlane,
    direction: gp_Dir,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> _Push:
    """How far `feature` goes: between its two distances, or as its `end_type` says, worked out on the Bodies as they are at its turn."""
    refuse_impossible_end(feature.extrude_type, feature.end_type, feature.end_side, feature.end_ref, feature.draft_angle)
    start = feature.start_distance
    if feature.end_type == ExtrudeEnd.DISTANCE:
        return _push_between(direction, start, feature.end_distance)

    forwards, backwards = direction, direction.Reversed()
    if feature.end_type == ExtrudeEnd.THROUGH_ALL:
        targets = [bodies_so_far[body_id] for body_id in feature.target_body_ids if body_id in bodies_so_far]
        in_sketch = gp_Pnt(*basis.origin)

        def past_all(way: gp_Dir) -> float:
            return far_distance(targets, in_sketch, basis_normal(basis), way)

        if feature.end_side == ExtrudeSide.BOTH:
            return _push_between(direction, -past_all(backwards), past_all(forwards))
        if feature.end_side == ExtrudeSide.NEGATIVE:
            # A start beyond the Bodies still leaves something to push: the cut then removes nothing, as a typed distance there does.
            return _push_between(direction, min(-past_all(backwards), start - 1.0), start)
        return _push_between(direction, start, max(past_all(forwards), start + 1.0))

    travel = backwards if feature.end_side == ExtrudeSide.NEGATIVE else forwards
    target = _end_face(part, feature.end_ref, bodies_so_far, excluded_feature_ids)

    def up_to_face(section: TopoDS_Shape) -> TopoDS_Shape:
        try:
            return trim_to_face(topods.Face(_moved_along(section, direction, start)), travel, target)
        except UpToFaceMisses:
            raise HTTPException(status_code=422, detail={"type": "up_to_face_misses", "feature_id": feature.id}) from None

    return up_to_face


def _closed_wall_prisms(
    sketch: Sketch, profiles: list[Profile], feature: ExtrudeFeature, basis: ResolvedPlane, push: _Push
) -> TopoDS_Shape:
    """A closed thin Extrude along a direction, up to something, or of a shape with a hole: the wall is measured in the Sketch (P5), so it is
    its flat cross-section, pushed. Every selected profile gets a wall, and so does each of its holes. Walls that touch are refused."""
    from app.document.thin_profile import ThinProfileError, refuse_touching_sections
    from app.document.wall_profile import closed_wall_section

    thickness, side = feature.thickness, feature.thickness_direction
    sections = []
    try:
        for profile in with_islands(profiles):
            sections.append(closed_wall_section(sketch, profile, basis, thickness, side))
            sections += [closed_wall_section(sketch, hole, basis, thickness, side, is_hole=True) for hole in profile.inner_loops]
        refuse_touching_sections(sections)
    except ThinProfileError as error:
        raise _thin_extrude_failed(feature.id, error.reason) from None
    return _one_or_compound([push(section) for section in sections])


def _open_wall_prism(
    sketch: Sketch, unexpanded: Sketch, feature: ExtrudeFeature, basis: ResolvedPlane, push: _Push
) -> TopoDS_Shape | None:
    """A thin Extrude of a Sketch with no closed profile: the wall along its one open chain, or None when there is not exactly one."""
    from app.document.thin_profile import ThinProfileError
    from app.document.wall_profile import open_wall_section

    found = detect_open_chain(unexpanded)
    if found.status != OpenChainStatus.SINGLE_CHAIN:
        return None
    try:
        section = open_wall_section(sketch, found.chain, basis, feature.thickness, feature.thickness_direction)
    except ThinProfileError as error:
        raise _thin_extrude_failed(feature.id, error.reason) from None
    return push(section)


def _one_or_compound(solids: list[TopoDS_Shape]) -> TopoDS_Shape:
    if len(solids) == 1:
        return solids[0]
    builder = BRep_Builder()
    compound = TopoDS_Compound()
    builder.MakeCompound(compound)
    for solid in solids:
        builder.Add(compound, solid)
    return compound


def _thin_wall_solid_for_direction(
    capped_solid: TopoDS_Shape,
    closing_faces: TopTools_ListOfShape,
    thickness: float,
    direction: ThicknessDirection,
) -> TopoDS_Shape | None:
    """On-device feedback ("add option to thicken in, out or from the
    middle"): resolves `ThicknessDirection` against `thicken_capped_solid_
    to_solid`'s existing single-direction, signed-thickness call. `capped_
    solid` must be a genuinely closed solid (real end caps - see
    `_prism_for_profile`'s own doc comment for why it's built from the
    profile's FACE, not just its wire) with `closing_faces` naming its two
    end caps, so OCCT has explicit, unambiguous instructions for where the
    thin wall's own top/bottom rim should stay flat.

    `OUTWARD` passes `thickness` through completely unchanged - this is
    deliberate, not a simplification: `OUTWARD` is this field's default
    (`ThicknessDirection.OUTWARD`, both on `ExtrudeFeature` and wherever a
    Part saved before this field existed loads it), so a pre-existing thin
    Extrude's already-working, already-signed `thickness` value must keep
    producing the exact same solid it always has - not have its sign
    silently reinterpreted the day this field shipped. `INWARD` negates
    the *magnitude* (`-abs(thickness)`) rather than just flipping
    `thickness`'s own sign - confirmed against a real OCCT kernel (30x30
    square, 5mm wall): `MakeThickSolidByJoin`'s signed `Offset` does grow
    the wall inward for a negative value here, matching this module's own
    prior (until now unconfirmed) assumption - so choosing `INWARD` in the
    UI always means "inward" regardless of whatever sign the user happened
    to type.

    `SYMMETRIC` has no single-call equivalent: `MakeThickSolidByJoin` only
    ever offsets once, in one direction, by one magnitude - there is no
    "offset half each way" mode to ask OCCT for directly. Built instead
    from two independent half-thickness solids (one `+abs(thickness)/2`,
    one `-abs(thickness)/2`, i.e. one on each side of the sketched wire)
    unioned via `BRepAlgoAPI_Fuse` (`_run_fuse`) into the one wall centered
    on the wire, with `_fuse_result_is_sane` guarding the result the same
    way `_safe_fuse`'s own multi-target Boss-fuse chain does - confirmed
    against a real kernel this fuse *does* produce a single valid solid
    (30x30/5mm case: volume 12000.0, exactly the expected (35^2-25^2)*20),
    unlike the previous open-shell-based implementation, which silently
    produced zero solids for this exact direction (the reported "mid
    produced no solid at all").

    Returns `None` (never raises past a `ValueError` from `thicken_capped_
    solid_to_solid` itself, which callers already handle) if the
    `SYMMETRIC` fuse doesn't produce a valid result, so a caller can treat
    that the same as any other "OCCT couldn't build this" failure."""
    if direction == ThicknessDirection.SYMMETRIC:
        half = abs(thickness) / 2
        outward_half = thicken_capped_solid_to_solid(capped_solid, closing_faces, half)
        inward_half = thicken_capped_solid_to_solid(capped_solid, closing_faces, -half)
        vol_a, vol_b = _volume(outward_half), _volume(inward_half)
        fuse = _run_fuse(outward_half, inward_half)
        if not fuse.IsDone():
            return None
        solid = fuse.Shape()
        if not _fuse_result_is_sane(solid, vol_a, vol_b):
            return None
        return solid
    if direction == ThicknessDirection.INWARD:
        return thicken_capped_solid_to_solid(capped_solid, closing_faces, -abs(thickness))
    return thicken_capped_solid_to_solid(capped_solid, closing_faces, thickness)


def _draft_extrude_failed(feature_id: str) -> HTTPException:
    """A structurally-valid drafted Extrude (a single real profile, an angle
    inside (0, 90)) that OCCT nonetheless couldn't taper - e.g. an inward
    draft steep enough for opposite walls to cross before the far end, or a
    profile with a lateral face `BRepOffsetAPI_DraftAngle` can't taper at
    all (only planar/cylindrical/conical faces are supported - a spline or
    ellipse edge's prismed face is neither). Mirrors `_thin_extrude_failed`."""
    return HTTPException(
        status_code=422, detail={"type": "draft_extrude_failed", "feature_id": feature_id}
    )


def _draft_multi_profile(feature_id: str) -> HTTPException:
    """A drafted Extrude whose Sketch currently yields more than one outer
    profile - v1 restricts draft to a single profile (checked eagerly at the
    router by `_validate_draft_payload`; this is the resolve-time re-check
    for a Sketch that drifted into several loops after the fact)."""
    return HTTPException(
        status_code=422, detail={"type": "draft_multi_profile", "feature_id": feature_id}
    )


def _apply_draft(
    prism: BRepPrimAPI_MakePrism,
    pull_direction: gp_Dir,
    neutral_plane: gp_Pln,
    angle_degrees: float,
    outward: bool,
    feature_id: str,
) -> TopoDS_Shape:
    """Tapers every lateral (non-cap) face of `prism`'s solid by
    `angle_degrees` about `neutral_plane` (always the Sketch plane - the one
    cross-section that stays exactly true to the sketched profile).

    Confirmed against this sandbox's real pythonocc-core 7.9.0 kernel (20x20
    square prismed 20mm, 5 degrees): `BRepOffsetAPI_DraftAngle.Add(face,
    gp_Dir, angle, gp_Pln[, Flag=True])` takes the angle in RADIANS, and
    `pull_direction` names "the side of the neutral plane from which matter
    is removed if the angle is positive" - with `pull_direction` pointing
    away from the Sketch plane into the extruded material, a POSITIVE angle
    shrinks the far end (volume 8000 -> 6681.8) and a NEGATIVE one grows it
    (8000 -> 9481.5, exactly the 20->23.5 frustum; bbox +/-11.75 =
    10 + 20*tan(5deg)). So `outward` negates the angle - the opposite of the
    naive "outward = positive" guess. The same sign keeps hole walls
    consistent too: an inward draft shrinks the outer walls and widens an
    inner hole (both "remove material"), outward the reverse.

    Caps are recognised by `IsSame` against `prism.FirstShape()`/
    `LastShape()` - the same two faces the thin-wall branch passes as its
    `closing_faces`. `AddDone()` is checked after every `Add` (a subsequent
    `Add` after a failed one raises `Standard_ConstructionError`), and
    `IsDone()` before `Shape()` (an over-steep inward draft makes `Build`
    fail, and `Shape()` then raises rather than returning a null shape)."""
    shape = prism.Shape()
    first_cap, last_cap = prism.FirstShape(), prism.LastShape()
    angle_rad = math.radians(-angle_degrees if outward else angle_degrees)
    try:
        draft = BRepOffsetAPI_DraftAngle(shape)
        explorer = TopExp_Explorer(shape, TopAbs_FACE)
        while explorer.More():
            face = topods.Face(explorer.Current())
            if not face.IsSame(first_cap) and not face.IsSame(last_cap):
                draft.Add(face, pull_direction, angle_rad, neutral_plane)
                if not draft.AddDone():
                    raise _draft_extrude_failed(feature_id)
            explorer.Next()
        draft.Build()
        if not draft.IsDone():
            raise _draft_extrude_failed(feature_id)
        result = draft.Shape()
    except RuntimeError:
        raise _draft_extrude_failed(feature_id) from None
    if result.IsNull() or not BRepCheck_Analyzer(result).IsValid() or _volume(result) <= 0:
        raise _draft_extrude_failed(feature_id)
    return result


def _drafted_prism_for_face(
    face: TopoDS_Shape, feature: ExtrudeFeature, basis: ResolvedPlane
) -> TopoDS_Shape:
    """The drafted counterpart of `_prism_for_profile`'s straight prism.
    "Outward"/"inward" is always relative to the Sketch plane: outward means
    wider moving AWAY from it, whichever side of it the material is on - so
    the span is split at the Sketch plane and each side is drafted with its
    own pull direction (pointing away from the plane on that side):

    - `start_distance >= 0`: one prism on the normal side, pulled along +normal.
    - `end_distance <= 0`: one prism behind the plane, pulled along -normal.
    - straddling (`start < 0 < end`, e.g. a symmetric/mid-plane extrude):
      one drafted prism per side, fused - both ends then taper the same way
      (both wider for outward), matching standard CAD mid-plane-draft
      behavior rather than a single linear taper straight through the
      plane (which would make one end wider and the other narrower).

    A span that doesn't touch the Sketch plane (e.g. start 5, end 15) is
    still tapered about the Sketch plane, so its near end is already
    slightly scaled - consistent with "the Sketch plane is the neutral
    plane" regardless of offsets."""
    normal = basis_normal(basis)
    direction = gp_Vec(normal.X(), normal.Y(), normal.Z())
    ox, oy, oz = basis.origin
    neutral_plane = gp_Pln(gp_Pnt(ox, oy, oz), normal)

    def drafted_segment(seg_start: float, seg_end: float, pull: gp_Dir) -> TopoDS_Shape:
        transform = gp_Trsf()
        transform.SetTranslation(direction.Multiplied(seg_start))
        moved = BRepBuilderAPI_Transform(face, transform, True).Shape()
        prism = BRepPrimAPI_MakePrism(moved, direction.Multiplied(seg_end - seg_start))
        return _apply_draft(
            prism, pull, neutral_plane, feature.draft_angle, feature.draft_outward, feature.id
        )

    start, end = feature.start_distance, feature.end_distance
    if start >= 0:
        return drafted_segment(start, end, normal)
    if end <= 0:
        return drafted_segment(start, end, normal.Reversed())
    front = drafted_segment(0.0, end, normal)
    back = drafted_segment(start, 0.0, normal.Reversed())
    vol_front, vol_back = _volume(front), _volume(back)
    fuse = _run_fuse(front, back)
    if not fuse.IsDone():
        raise _draft_extrude_failed(feature.id)
    solid = fuse.Shape()
    if not _fuse_result_is_sane(solid, vol_front, vol_back):
        raise _draft_extrude_failed(feature.id)
    return _unify_same_domain(solid)


def _prism_for_profile(
    sketch: Sketch, profile: Profile, feature: ExtrudeFeature, basis: ResolvedPlane, along: gp_Dir
) -> tuple[TopoDS_Shape, dict[str, dict[str, EdgeProvenanceEntry]] | None]:
    """One profile's face, moved to `feature.start_distance` along `along`
    (the Sketch plane's normal, or `feature.direction_ref`'s direction) and swept the remaining span to
    `feature.end_distance` - the single-profile half of what used to be
    `_solid_for_extrude_feature` before C2 split it out so it can be
    called once per sub-profile of a MultiProfile. Also returns (Workstream
    12) this one profile's own edge-index provenance, or `None` if nothing
    resolved - the caller (`_solid_for_extrude_feature`) decides whether
    it's actually safe to record (only the single-profile, no-target
    case)."""
    direction = gp_Vec(along.X(), along.Y(), along.Z())

    # start_distance/end_distance are both signed offsets along `direction`
    # from the sketch plane - the solid spans literally from one to the
    # other, so the face is moved to start_distance first and the prism
    # then covers the remaining (end_distance - start_distance) span.
    start_transform = gp_Trsf()
    start_transform.SetTranslation(direction.Multiplied(feature.start_distance))
    prism_vector = direction.Multiplied(feature.end_distance - feature.start_distance)

    face = face_for_profile(sketch, profile, basis)
    moved_face = BRepBuilderAPI_Transform(face, start_transform, True).Shape()

    if feature.thickness is not None:
        # Thin extrude: prism the profile's own FACE (not just its wire)
        # into a genuinely closed, capped solid, then use OCCT's textbook
        # BRepOffsetAPI_MakeThickSolid idiom - "hollow this solid, giving
        # it wall thickness, by removing these named end-cap faces"
        # (`ClosingFaces=[first, last]`, via `thicken_capped_solid_to_
        # solid`) - so the tube's own top/bottom rim stays exactly flat at
        # [start_distance, end_distance]. Previously this branch prismed
        # only the WIRE into an already-open, cap-less shell and thickened
        # *that* with an empty ClosingFaces list, leaving OCCT no faces to
        # remove and no guidance for closing the free top/bottom rim -
        # confirmed against a real OCCT kernel to silently improvise a
        # rounded cap there, inflating the Z bounds ~3.5mm past the
        # intended range and corrupting the volume (a 30x30 square/5mm
        # wall/20mm-tall case came back as 6833 instead of 14000 for
        # OUTWARD, and produced no solid at all for SYMMETRIC/Mid - the
        # exact "bad geometry"/"no solid" defects reported from on-device
        # testing). No edge-index provenance is recorded for this branch -
        # a thin-walled solid's topology doesn't line up with the boundary
        # shapes provenance is built from (see `_profile_boundary_shapes`),
        # a narrow, acceptable limitation consistent with this function's
        # existing "only the common single-profile, no-target case"
        # provenance caveat.
        prism = BRepPrimAPI_MakePrism(moved_face, prism_vector)
        capped_solid = prism.Shape()
        closing_faces = TopTools_ListOfShape()
        closing_faces.Append(prism.FirstShape())
        closing_faces.Append(prism.LastShape())
        try:
            solid = _thin_wall_solid_for_direction(
                capped_solid, closing_faces, feature.thickness, feature.thickness_direction
            )
        except ValueError:
            raise _thin_extrude_failed(feature.id) from None
        if solid is None:
            raise _thin_extrude_failed(feature.id)
        return solid, None

    if feature.draft_angle is not None:
        # Extrude draft: tapered lateral walls about the Sketch plane (see
        # `_drafted_prism_for_face`). No edge-index provenance, for the same
        # "topology no longer lines up with `_profile_boundary_shapes`"
        # reason as the thin branch above - `BRepOffsetAPI_DraftAngle`
        # rebuilds every lateral face and edge.
        return _drafted_prism_for_face(face, feature, basis), None

    prism = BRepPrimAPI_MakePrism(moved_face, prism_vector)
    shape = prism.Shape()
    point_to_vertex, line_to_edge = _profile_boundary_shapes(sketch, profile, basis, moved_face, start_transform)
    provenance = _edge_provenance_from_builder(prism, point_to_vertex, line_to_edge, shape)
    return shape, provenance


def invalid_profile_ref(ref: SketchEntityRef) -> HTTPException:
    """Prompt G: the structured `invalid_profile_ref` error for a
    `profile_refs` anchor that cannot select a real outer profile - covers
    every way this can fail: the entity doesn't exist, isn't a Line/Circle/
    Arc (only those can anchor a profile - a Point can't), or exists but
    isn't part of any of `detect_profile`'s current outer profiles (it
    belongs to a hole, or to an unusable open-chain/branch component
    `detect_profile` already excluded). Public (no leading underscore) since
    `app.document.revolve` raises it too - a Revolve's Profile selection
    needs the identical check an Extrude's does.

    Mirrors `app.document.revolve._invalid_axis_ref`'s envelope shape
    exactly (422, a structured `detail` dict) - see that function's own
    doc comment for the general "structured, not generic missing_reference"
    reasoning."""
    return HTTPException(
        status_code=422,
        detail={
            "type": "invalid_profile_ref",
            "sketch_id": ref.sketch_id,
            "entity_type": ref.entity_type.value,
            "entity_id": ref.entity_id,
        },
    )


def select_profiles(candidates: list[Profile], profile_refs: list[SketchEntityRef]) -> list[Profile]:
    """Prompt G: filters `candidates` - every outer profile `detect_profile`
    currently reports for one Sketch (either the single CLOSED_LOOP
    `profile`, wrapped in a list, or MULTIPLE_LOOPS' own `loops`) - down to
    just the ones named by `profile_refs`, or returns `candidates` unchanged
    when `profile_refs` is empty (the default: use every detected outer
    profile, exactly `compute_part_bodies`'s pre-Prompt-G behaviour - a
    Sketch with a stray open chain or branch alongside a genuinely closed
    loop is no longer an error at all, see `detect_profile`'s own Prompt G
    update, and picking a subset of 2+ closed loops is now possible instead
    of always using all of them).

    Each `profile_refs` entry names one anchor entity (a Line, Circle, Arc,
    Ellipse, Spline, or Text) expected to belong to one or more of
    `candidates`' own `line_ids` - resolved via `app.sketch.store.
    resolve_sketch_entity`, then matched by scanning each candidate's
    `line_ids` (a Circle/Ellipse/Spline/Text profile's `line_ids` holds its
    own single owning entity id - see `app.sketch.profile._circle_profile`/
    `_ellipse_profile`/`_text_profile` - so the same membership check works
    uniformly across every profile shape). A Text entity is the only one
    that can own more than one top-level candidate at once (one per glyph
    contour), so referencing it selects every one of its own loops, not
    just the first. Fails closed with `invalid_profile_ref` (never a
    generic `missing_reference` or an uncaught lookup error) for every way
    an anchor can fail to select a real outer profile - see
    `invalid_profile_ref`'s own doc comment.

    Selected profiles are deduplicated (two refs naming the same loop select
    it once) and returned in `candidates`' own order, not `profile_refs`'
    order, so the resulting compound's sub-shape ordering never depends on
    the order the caller happened to list its picks in."""
    if not profile_refs:
        return candidates

    selected_indices: set[int] = set()
    texts_inside: list[tuple[SketchEntityRef, set[int]]] = []
    for ref in profile_refs:
        if ref.entity_type not in (
            SketchEntityType.LINE,
            SketchEntityType.CIRCLE,
            SketchEntityType.ARC,
            SketchEntityType.ELLIPSE,
            SketchEntityType.ELLIPSE_ARC,
            SketchEntityType.SPLINE,
            SketchEntityType.TEXT,
        ):
            raise invalid_profile_ref(ref)
        try:
            entity = resolve_sketch_entity(ref)
        except HTTPException:
            raise invalid_profile_ref(ref) from None
        if not isinstance(entity, (Line, Circle, Arc, Ellipse, EllipseArc, Spline, TextEntity)):
            raise invalid_profile_ref(ref)

        # A Text entity can own several top-level candidates at once (one
        # per glyph contour - see app.sketch.profile._text_profile), so
        # every matching candidate is selected here, not just the first -
        # every other entity type only ever owns exactly one, so this is
        # a no-op generalization for them (a set of one match either way).
        matched_indices = [i for i, candidate in enumerate(candidates) if entity.id in candidate.line_ids]
        if not matched_indices:
            around = {
                i
                for i, candidate in enumerate(candidates)
                if any(entity.id in loop.line_ids for loop in (*candidate.inner_loops, *candidate.islands))
            }
            if isinstance(entity, TextEntity) and around:
                texts_inside.append((ref, around))
                continue
            raise invalid_profile_ref(ref)
        selected_indices.update(matched_indices)

    # A Text moved into a shape since it was picked is part of that shape now, and built with it if the shape is picked too. The shape is not
    # taken because of the Text alone: nobody picked it. Over two shapes both have to be, or some of its letters would be missing unsaid.
    for ref, around in texts_inside:
        if not around <= selected_indices:
            raise invalid_profile_ref(ref)

    return [candidates[i] for i in sorted(selected_indices)]


def _solid_for_extrude_feature(
    feature: ExtrudeFeature,
    sketch_feature: SketchFeature,
    part: Part,
    bodies_so_far: dict[str, TopoDS_Shape],
    excluded_feature_ids: frozenset[str],
) -> TopoDS_Shape | None:
    """The real OCCT solid for one ExtrudeFeature, or None if its backing
    Sketch no longer has an extrudable profile - callers skip rather than
    error in that case, per the brief (a stale/edited-away profile
    shouldn't fail the whole mesh request).

    C2: a MultiProfile (status MULTIPLE_LOOPS, one sub-profile per disjoint
    outer loop, each already carrying its own C1 holes) produces one prism
    per sub-profile, combined into a single TopoDS_Compound - transparent
    to every caller of this function, which already only cares that it
    gets back one TopoDS_Shape.

    Prompt G: `feature.profile_refs`, if non-empty, narrows the MultiProfile
    case down to just the named outer profile(s) instead of always using
    every one detected (see `select_profiles`) - empty (the default)
    preserves the exact pre-Prompt-G "use all of them" behaviour.

    C3: `sketch_feature`'s own anchor plane (fixed, or a custom Plane via
    `sketch_feature.plane_feature_id`) is resolved via `app.document.
    create_plane.resolve_sketch_basis` - imported here, function-local
    rather than at module level, to break the circular import that would
    otherwise result (`create_plane.py` already imports `resolve_subshape`
    from this module at module level for its own OFFSET_FACE/MIDPLANE
    resolution). `bodies_so_far` is `compute_part_bodies`'s in-progress
    accumulator, not a fresh recompute - passed through so resolving a
    custom plane that itself depends on an earlier ExtrudeFeature's face
    (already processed by the time `compute_part_bodies`'s topological-order
    loop reaches this Feature) never triggers another top-level `compute_
    part_bodies` call, which would recurse forever."""
    from app.document.create_plane import resolve_sketch_basis

    sketch = unexpanded = get_sketch_or_404(sketch_feature.sketch_id)
    result = detect_profile(sketch)
    # Sketcher-roadmap Phase 7 (2D Pattern/Mirror): `detect_profile` already
    # expanded its own local `sketch` to resolve pattern/mirror instances'
    # synthetic point/entity ids for `result`'s own Profile(s) - that
    # reassignment is local to `detect_profile`'s own call frame, so this
    # `sketch` variable needs the identical expansion (same deterministic
    # ids, see `Sketch.expand_pattern_and_mirror_instances`'s own doc
    # comment) before `_prism_for_profile` below can resolve them too. A
    # no-instance Sketch gets back the exact same object, so this is a
    # no-op for every pre-Phase-7 sketch.
    sketch = sketch.expand_pattern_and_mirror_instances()
    if result.status not in EXTRUDABLE_STATUSES:
        if feature.thickness is not None:
            # docs/extrude-scope.md: a wall along the Sketch's one open chain.
            basis = resolve_sketch_basis(part, sketch_feature, bodies_so_far, excluded_feature_ids)
            along = _extrude_direction(part, feature, basis, bodies_so_far, excluded_feature_ids)
            push = _push_for(part, feature, basis, along, bodies_so_far, excluded_feature_ids)
            wall = _open_wall_prism(sketch, unexpanded, feature, basis, push)
            if wall is not None:
                return wall
        logger.warning(
            "Skipping ExtrudeFeature %s: sketch %s has no closed profile (status=%s)",
            feature.id,
            sketch.id,
            result.status.value,
        )
        return None

    basis = resolve_sketch_basis(part, sketch_feature, bodies_so_far, excluded_feature_ids)
    if result.status == ProfileStatus.CLOSED_LOOP:
        assert result.profile is not None
        candidates = [result.profile]
    else:
        candidates = result.loops
    profiles = select_profiles(candidates, feature.profile_refs)
    if feature.draft_angle is not None and len(profiles) > 1:
        raise _draft_multi_profile(feature.id)
    along = _extrude_direction(part, feature, basis, bodies_so_far, excluded_feature_ids)
    if feature.direction_ref is not None and feature.draft_angle is not None:
        raise draft_not_supported("direction")
    push = _push_for(part, feature, basis, along, bodies_so_far, excluded_feature_ids)
    to_a_distance = feature.end_type == ExtrudeEnd.DISTANCE
    if feature.thickness is not None and (
        feature.direction_ref is not None or not to_a_distance or any(profile.inner_loops for profile in profiles)
    ):
        return _closed_wall_prisms(sketch, profiles, feature, basis, push)
    if not to_a_distance:
        return _one_or_compound([push(face_for_profile(sketch, profile, basis)) for profile in with_islands(profiles)])
    prism_results = [_prism_for_profile(sketch, profile, feature, basis, along) for profile in with_islands(profiles)]
    solids = [shape for shape, _provenance in prism_results]

    if len(solids) == 1:
        # Workstream 12: only recorded for the common, unambiguous case - a
        # single-profile Boss with no target. A non-empty target_body_ids
        # fuses this raw prism into an existing Body (a real, separate
        # boolean operation `_apply_boss_or_cut` performs afterward,
        # outside this function's own return value) - that rebuilds
        # topology in a way these edge indices, computed against the raw
        # pre-fuse prism, would no longer match. A MultiProfile Boss (2+
        # solids, the `else` branch below) is excluded for the same
        # "indices computed against a shape that isn't the one actually
        # registered" reason - the compound built below is a different
        # shape from any one sub-profile's own raw prism.
        provenance = prism_results[0][1]
        if not feature.target_body_ids and provenance is not None:
            _record_feature_edge_provenance(part, feature.id, provenance, excluded_feature_ids)
        return solids[0]

    return _one_or_compound(solids)


def order_with(part: Part, feature: ExtrudeFeature | SweepFeature) -> list[str]:
    """The order a rebuild would take with the candidate `feature` in place of the stored one. 422 when there is none: it uses something that
    depends on itself, which would fail the whole Part."""
    edited = copy.copy(part)
    edited.features = [feature if f.id == feature.id else f for f in part.features]
    try:
        if isinstance(feature, SweepFeature) and any(ref.edge_ref is not None and base_feature_id(ref.edge_ref.body_id) == feature.id for ref in feature.path_refs):
            raise CycleError("a Sweep along its own edge")  # the graph drops an edge from a feature to itself
        return topological_order(build_feature_graph(edited))
    except CycleError:
        if isinstance(feature, SweepFeature):
            raise HTTPException(status_code=422, detail={"type": "invalid_path_ref", "reason": "depends_on_this_feature"}) from None
        if feature.end_ref is not None:
            edited.features = [copy.copy(f) for f in edited.features]
            edited.get_feature(feature.id).end_ref = None
            try:
                topological_order(build_feature_graph(edited))
            except CycleError:
                pass
            else:
                raise invalid_end("depends_on_this_feature") from None
        raise HTTPException(
            status_code=422, detail={"type": "invalid_direction_ref", "reason": "depends_on_this_feature"}
        ) from None


def refuse_loop(part: Part, candidate: Feature) -> None:
    """422 `depends_on_this_feature` when `candidate`, in place of the stored Feature of its id, would depend on something that depends on
    it. A 3D sketch can follow what was made before it and be used by what comes after, so an update of any Feature that takes a plane, an
    axis, a point or a path can close such a ring, and then nothing in the Part would build (docs/3d-sketch-worker-briefs.md, brief B).
    A Sweep, and an Extrude that is built before it is saved, have `order_with`, whose refusals name the field."""
    edited = copy.copy(part)
    edited.features = [candidate if f.id == candidate.id else f for f in part.features]
    try:
        topological_order(build_feature_graph(edited))
    except CycleError:
        raise HTTPException(status_code=422, detail={"type": "depends_on_this_feature", "feature_id": candidate.id}) from None


def _refuse_later_references(part: Part, feature: ExtrudeFeature) -> None:
    """422 `reference_not_upstream` for a `direction_ref` or `end_ref` made by something after this Extrude in the tree: the rebuild would run
    the Extrude after it, and what stands between them would lose its place. One that is already stored (a file, an update that sends it
    back) is let through. What is after a new Extrude is only known when it is inserted earlier (`insert_before`)."""
    from app.document.feature_insert import held_back_features

    stored = part.get_feature(feature.id)
    later = held_back_features(part) if stored is None else part.features[part.features.index(stored) + 1 :]
    whole = dataclasses.replace(part, features=[*part.features, *later]) if stored is None else part
    later_ids = {f.id for f in later}
    for field in ("direction_ref", "end_ref"):
        ref = getattr(feature, field)
        if ref is None or (stored is not None and ref == getattr(stored, field)):
            continue
        source = _axis_dependency(whole, ref) if field == "direction_ref" else _plane_ref_dependency(ref)
        if source in later_ids:
            raise HTTPException(status_code=422, detail={"type": "reference_not_upstream", "field": field})


def resolve_extrude(part: Part, feature: ExtrudeFeature) -> TopoDS_Shape | None:
    """Builds `feature`'s tool shape for the router, to refuse a wall or a direction that cannot be built before saving it (a plain Extrude is
    still saved without building). For an update `feature` is the candidate, and it is built on the bodies a rebuild would have at its
    turn: without itself and without what comes after it, which may stand on it or have changed the edge its direction follows. A
    direction or an end taken from something that depends on this very Extrude is refused (`order_with`), and so is one from later in the tree."""
    sketch_feature = part.get_feature(feature.sketch_feature_id)
    if not isinstance(sketch_feature, SketchFeature):
        raise HTTPException(status_code=400, detail="sketch_feature_id does not refer to a SketchFeature in this Part")
    if part.get_feature(feature.id) is None:
        _refuse_later_references(part, feature)
        return _solid_for_extrude_feature(feature, sketch_feature, part, compute_part_bodies(part), frozenset({feature.id}))
    order = order_with(part, feature)
    _refuse_later_references(part, feature)
    not_yet_run = frozenset(order[order.index(feature.id) :])
    bodies = compute_part_bodies(part, not_yet_run)
    return _solid_for_extrude_feature(feature, sketch_feature, part, bodies, not_yet_run)


def _explode_solids(shape: TopoDS_Shape) -> list[TopoDS_Shape]:
    """Every maximally-connected `TopoDS_SOLID` inside `shape`, in
    `TopExp_Explorer`'s deterministic visitation order - a bare solid
    (not wrapped in a compound) is returned as its own single-element
    list, same as the existing `test_extruding_two_disjoint_squares_
    produces_a_compound_of_two_solids` test already relies on
    `TopExp_Explorer(shape, TopAbs_SOLID)` to count."""
    explorer = TopExp_Explorer(shape, TopAbs_SOLID)
    solids: list[TopoDS_Shape] = []
    while explorer.More():
        solids.append(explorer.Current())
        explorer.Next()
    return solids


def _register_solids(bodies: dict[str, TopoDS_Shape], base_id: str, shape: TopoDS_Shape) -> None:
    """Splits `shape` into its maximally-connected solid components and
    (re)registers each as its own Body in `bodies`, keyed off `base_id` -
    a Body is always exactly one connected piece of material (this is an
    amendment to A1's original "one Feature = one Body" rule, made after
    on-device testing showed a single Boss over a multi-profile sketch
    with disjoint outer loops rendering/selecting as one Body spanning two
    unrelated-looking solids, which doesn't match mainstream CAD tool
    behaviour): a multi-profile Boss, or a Cut that severs a Body into
    disconnected pieces, now produces multiple Bodies from one operation,
    not one compound Body.

    `base_id` alone is used when there's exactly one connected solid (the
    common case) - this keeps every existing single-solid Body id exactly
    as it was before this amendment, no client-visible change for the
    vast majority of parts. N>1 pieces get `f"{base_id}#{i}"` suffixes, in
    `_explode_solids`'s deterministic order - see `base_feature_id` for
    how a composite id is resolved back to its owning Feature. Zero
    solids (e.g. a Cut that consumes a Body entirely) registers nothing -
    the Body simply stops existing, same as before this amendment."""
    solids = _explode_solids(shape)
    if len(solids) == 1:
        bodies[base_id] = solids[0]
    else:
        for i, solid in enumerate(solids):
            bodies[f"{base_id}#{i}"] = solid


def _register_solids_or_shape(bodies: dict[str, TopoDS_Shape], base_id: str, shape: TopoDS_Shape) -> None:
    """On-device feedback ("Create planar surface > pattern along z-axis
    produced no additional instances. Mirror about plane also produced no
    additional instances."): [_register_solids]'s own "zero solids
    registers nothing" contract (see its own doc comment) is correct for
    every solid-only operation (Boss/Cut, Merge, Scale/Move Body, etc.) but
    silently drops a Mirror/Pattern instance of a *Surface* source - a
    mirrored/patterned `TopoDS_Face`/`TopoDS_Shell` has zero `TopAbs_SOLID`
    sub-shapes by construction, not because anything went wrong (confirmed
    against a real kernel: transforming a planar face and running it
    through [_register_solids] yields an empty `bodies` dict).

    Mirror's/Pattern's own-instance registration is the only caller of
    this - every genuine surface-producing Feature (`SurfaceFeature`,
    `PlanarSurfaceFeature`, `RevolveSurfaceFeature`, etc.) already knows to
    register its own output directly (`bodies[feature.id] = shape`, no
    `_explode_solids` at all) since it never produces a Solid in the first
    place; Mirror/Pattern's own registration never got that same
    distinction when they were widened to accept Surface sources. Delegates
    to [_register_solids] unchanged whenever `shape` actually contains 1+
    solids (a mirrored/patterned solid Body, the common case, keeps its
    existing multi-solid-compound-splitting behaviour exactly as before);
    registers `shape` directly under `base_id` otherwise - a Surface has no
    "multiple solids in one compound" concept to explode, mirroring how the
    surface-producing Features above register their own single output."""
    if _explode_solids(shape):
        _register_solids(bodies, base_id, shape)
    else:
        bodies[base_id] = shape


def _boolean_op_failed(op: str, body_ids: list[str]) -> HTTPException:
    """A `BRepAlgoAPI_Fuse` call either raised a raw OCCT `RuntimeError`
    (the same class of failure `fillet.py`'s/`chamfer.py`'s own
    `_build_fillet`/`_build_chamfer` already guard against - see their own
    doc comments), reported `IsDone() == False`, produced a shape with zero
    `TopAbs_SOLID`s despite reporting success, or produced a result whose
    volume is less than one of its own operands' own volume (including
    negative, from a badly self-intersecting fragment set) - geometrically
    impossible for a legitimate union, since fusing two solids can only
    ever remove double-counted overlap volume, never eat into either
    operand's own unshared material.

    Root-caused directly against a real OCCT kernel (pythonocc-core 7.9.3)
    while investigating a Sweep+Fillet+Chamfer body silently losing material
    after Merge - several distinct, compounding defects, all confirmed
    against the *actual* production Sweep-around-an-Ellipse geometry (an
    earlier, hand-built approximation of that geometry turned out not to be
    faithful enough to reproduce most of them - its face volumes didn't even
    match the real Sweep's own output - always verify a fix against the
    real shape produced by the real code path, not a stand-in, before
    trusting it):

    1. `BRepAlgoAPI_Fuse` can silently return a corrupted result when one of
       its operand shapes (built via `BRepOffsetAPI_MakePipeShell`, i.e. any
       Sweep) has previously been used as an operand in an earlier, separate
       `BRepAlgoAPI_Fuse` call in the same process - confirmed NOT fixed by
       `SetFuzzyValue`, `SetRunParallel(False)`, `ShapeFix_Shape`,
       `BRepBuilderAPI_Sewing` + `ShapeUpgrade_ShapeDivideClosed`,
       deep-copying the operand, or a BREP round-trip (none decontaminate an
       already-used operand, pointing at process-global state inside OCCT's
       classic BOP implementation, not data cached on the shape itself).
       `SetNonDestructive(True)` (a documented OCCT flag controlling
       whether a Boolean operation may modify its own argument shapes in
       place) fixes this specific pattern - see `_run_fuse` - but is not
       sufficient on its own, see (3) below.

    2. Independent of (1) - reproducible with fresh, never-reused operands -
       `BRepAlgoAPI_Fuse`/`BRepAlgoAPI_Common` can badly misclassify two
       overlapping `MakePipeShell`-built solids over a wide, unpredictable
       band of overlap depths (confirmed against real geometry: correct at
       a 0.02-0.05 unit overlap's neighbours but zero-solid or negative-
       volume garbage at the overlap itself, then correct again from ~0.1
       upward on the same shape) - not a knife-edge coincidence, and not
       fixed by `SetFuzzyValue` at any tried tolerance either. Root-caused
       to the classic BOP algorithm's handling of `GeomAbs_BSplineSurface`
       faces (the surface type `BRepOffsetAPI_MakePipeShell` produces when
       sweeping a straight profile edge along a curved, non-circular path -
       see `sweep.py`; note this is *not* `GeomAbs_SurfaceOfExtrusion`,
       despite that being the more obviously-named candidate - confirmed by
       checking the actual `BRepAdaptor_Surface.GetType()` integer value
       against the real enum, not assumed) - confirmed fixed, matching an
       independent Monte Carlo point-classification volume estimate to
       within noise, by converting each operand's surfaces to Bezier
       patches (`ShapeUpgrade_ShapeConvertToBezier`) before fusing - see
       `_prepare_for_boolean`.

    3. A *third*, initially-surprising defect that a naive fix for (1)+(2)
       runs straight into: a two-tier `_safe_fuse` (try a cheap plain
       `SetNonDestructive` Fuse first, only pay for `_prepare_for_boolean`
       when that result already looks wrong) was tried and confirmed
       *broken* - the first (plain, wrong) Fuse call's own execution, even
       though it never touches its own operands (`SetNonDestructive`) and
       even though the second call uses entirely different (Bezier-
       converted) operand objects, still corrupts that *second* call's
       result, silently under-counting the true union volume by several
       percent rather than reporting a failure. A cheap "does this shape
       need Bezier conversion?" pre-check (e.g. scanning for
       `GeomAbs_BSplineSurface` faces) doesn't avoid this either - a
       Fillet/Chamfer's own post-processing can leave a shape with the same
       underlying misclassification-prone surfaces while still passing a
       naive face-type scan. The only pattern confirmed reliable across
       every real-geometry case tried is `_safe_fuse` making *exactly one*
       `BRepAlgoAPI_Fuse` call, always through `_prepare_for_boolean` -
       there is no cheap fast path here that doesn't reopen this exact
       failure mode. `_prepare_for_boolean`'s own cost is negligible for
       ordinary (planar/cylindrical) geometry - confirmed: ~4ms for a plain
       box pair - and only becomes expensive (seconds) for genuinely
       complex curved-surface geometry, so this is paid roughly in
       proportion to how much a given input actually needs it.

    A fourth, much narrower and still-unresolved failure remains even after
    all of the above: two copies of the same Sweep body overlapping by a
    very small fraction of their own size (near-total coincidence, not
    near-tangency) can still produce a zero or negative-volume result even
    through `_prepare_for_boolean`. This is the residual case `_safe_fuse`'s
    own volume/solid checks exist to catch and report as a clean 422 rather
    than let through as silently-wrong geometry - a structured error, not
    an uncaught exception surfacing as a 500, and critically not a
    silently-wrong result standing in for a real fuse."""
    return HTTPException(status_code=422, detail={"type": "boolean_op_failed", "op": op, "body_ids": sorted(body_ids)})


def _volume(shape: TopoDS_Shape) -> float:
    """Real OCCT volume (`GProp_GProps`/`brepgprop.VolumeProperties`) - the
    same pattern `test_stage_h_sweep.py`'s own `_occt_volume` test helper
    already established, promoted into production code here because
    `_safe_fuse`'s own volume-conservation check (see `_boolean_op_failed`'s
    doc comment) needs it at runtime, not just in tests."""
    props = GProp_GProps()
    brepgprop.VolumeProperties(shape, props)
    return props.Mass()


_FUSE_VOLUME_TOLERANCE = 1e-4


def _fuse_result_is_sane(shape: TopoDS_Shape, vol_a: float, vol_b: float) -> bool:
    """A fused result is only ever trustworthy if it has at least one real
    solid and a volume no smaller than either operand's own (see
    `_boolean_op_failed`'s own doc comment for exactly what this is
    guarding against, and why `IsDone()` alone isn't enough)."""
    if not _explode_solids(shape):
        return False
    return _volume(shape) >= max(vol_a, vol_b) * (1 - _FUSE_VOLUME_TOLERANCE)


def _run_fuse(a: TopoDS_Shape, b: TopoDS_Shape) -> BRepAlgoAPI_Fuse:
    """The actual `BRepAlgoAPI_Fuse(a, b)` call, always with
    `SetNonDestructive(True)` - see `_boolean_op_failed`'s own doc comment,
    fix (1), for why the bare constructor form is unsafe here."""
    fuse = BRepAlgoAPI_Fuse()
    fuse.SetNonDestructive(True)
    arguments = TopTools_ListOfShape()
    arguments.Append(a)
    tools = TopTools_ListOfShape()
    tools.Append(b)
    fuse.SetArguments(arguments)
    fuse.SetTools(tools)
    fuse.Build()
    return fuse


def _needs_bezier_preparation(shape: TopoDS_Shape) -> bool:
    """Whether `shape` has any `GeomAbs_BSplineSurface` face - the surface
    type `BRepOffsetAPI_MakePipeShell` produces when sweeping along a
    curved, non-circular path (see `sweep.py`), and the one confirmed to
    trigger the classic BOP misclassification `_prepare_for_boolean` fixes
    (see `_boolean_op_failed`'s own doc comment, fix (2)). Checked, not
    assumed, because an earlier version of this check compared against
    `GeomAbs_SurfaceOfExtrusion` (a more obviously-named but wrong guess -
    the real enum value is `GeomAbs_BSplineSurface`) and silently never
    matched anything.

    This gate matters for more than performance: confirmed directly against
    a real OCCT kernel that unconditionally Bezier-converting *every*
    `_safe_fuse` operand - including a plain box with only planar faces -
    replaces its native `Geom_Plane` surfaces with degree-1 Bezier surfaces
    that are still geometrically flat but no longer report as
    `GeomAbs_Plane` - breaking `mesh.py`'s own `face_is_planar` reporting
    and, in turn, `move_face.py`'s own planar-offset logic, which depends on
    it (reproduced: a Boss fused flush onto a base Body's face, later
    targeted by Move Face, started failing). Only ever convert an operand
    that actually has the problematic surface type in the first place."""
    explorer = TopExp_Explorer(shape, TopAbs_FACE)
    while explorer.More():
        if BRepAdaptor_Surface(explorer.Current(), True).GetType() == GeomAbs_BSplineSurface:
            return True
        explorer.Next()
    return False


def _prepare_for_boolean(shape: TopoDS_Shape) -> TopoDS_Shape:
    """Converts every one of `shape`'s surfaces to a Bezier patchwork - see
    `_boolean_op_failed`'s own doc comment, fixes (2) and (3), for why this
    (and not sewing/`ShapeUpgrade_ShapeDivideClosed`/tolerance tuning, all
    tried and confirmed not to fix this) is the real fix for the classic BOP
    algorithm's mishandling of `GeomAbs_BSplineSurface` faces. Only ever
    called on an operand `_needs_bezier_preparation` - see that function's
    own doc comment for why converting a shape that doesn't need it is not
    just wasted work but actively breaks other features that depend on a
    face's native surface type. Its own cost, when it does run, scales with
    how much conversion the input actually needs (confirmed negligible,
    ~4ms, for a plain box; confirmed expensive, seconds, for a genuine
    curved Sweep)."""
    converter = ShapeUpgrade_ShapeConvertToBezier(shape)
    converter.SetSurfaceConversion(True)
    converter.Set3dConversion(True)
    converter.Set2dConversion(True)
    converter.SetExtrusionMode(True)
    converter.SetPlaneMode(False)  # a plane is no trouble, and has to stay one: a sketch can be put on it
    converter.Perform()
    # The conversion replaces sub-shapes (new TShapes): report it, so a boolean on the converted operand can still be followed back to the caller's own shape.
    reference_history.note_operation(ReShapeHistory(converter.GetContext()))
    result = converter.Result()
    _repair_converted_edges(result, shape)
    return result


def _repair_converted_edges(shape: TopoDS_Shape, original: TopoDS_Shape) -> None:
    """`ShapeUpgrade_ShapeConvertToBezier` leaves its edges in two kinds of disorder, and every boolean on the converted shape then gives a
    solid `BRepCheck_Analyzer` calls broken. Mostly only the "same range" and "same parameter" flags are missing, and setting them is all it
    takes. A few edges run at another pace on the face than in space, with the flags set all the same: only on those is `breplib.SameParameter`
    used. On the whole shape it would do both, but it re-makes curves that are right, which moves the edges (1.3 parts in a million of a
    swept body's volume). Edges the conversion took over from `original` are left alone."""
    taken_over = TopTools_IndexedMapOfShape()
    topexp.MapShapes(original, TopAbs_EDGE, taken_over)
    faces_of_edge = TopTools_IndexedDataMapOfShapeListOfShape()
    topexp.MapShapesAndAncestors(shape, TopAbs_EDGE, TopAbs_FACE, faces_of_edge)
    builder, analysis = BRep_Builder(), ShapeAnalysis_Edge()

    def apart(edge: TopoDS_Edge, faces: list[TopoDS_Shape]) -> float:
        return max((analysis.CheckSameParameter(edge, topods.Face(face))[1] for face in faces), default=0.0)

    for i in range(1, faces_of_edge.Size() + 1):
        edge = topods.Edge(faces_of_edge.FindKey(i))
        if BRep_Tool.Degenerated(edge) or taken_over.Contains(edge):
            continue
        if not BRep_Tool.SameRange(edge):
            breplib.SameRange(edge, 1e-7)  # gives the edge's curves one range (a no-op when they have it), then sets the flag
            builder.SameRange(edge, True)
        faces = list(faces_of_edge.FindFromIndex(i))
        if apart(edge, faces) > BRep_Tool.Tolerance(edge):
            builder.SameParameter(edge, False)
            breplib.SameParameter(edge, 1e-6)
            builder.UpdateEdge(edge, apart(edge, faces))  # only ever widens it
            for vertex in (topexp.FirstVertex(edge), topexp.LastVertex(edge)):
                if not vertex.IsNull():
                    builder.UpdateVertex(vertex, BRep_Tool.Tolerance(edge))  # a vertex may not be tighter than its edges
        builder.SameParameter(edge, True)


def _safe_fuse(
    a: TopoDS_Shape, b: TopoDS_Shape, op: str, body_ids: list[str], *, convert_a: bool = True
) -> TopoDS_Shape:
    """`BRepAlgoAPI_Fuse(a, b).Shape()`, hardened against both confirmed
    failure modes - see `_boolean_op_failed`'s own doc comment for exactly
    what `_fuse_result_is_sane` is guarding against. Only ever used for a
    genuine Fuse (Boss's own multi-target fuse, Merge, Mirror/Pattern's
    `FUSE_INTO_ONE`) - unlike Cut, fusing two non-empty solids together can
    never legitimately produce zero solids or a result smaller than either
    operand, so `_fuse_result_is_sane`'s checks are safe here without the "a
    Cut may legitimately consume its whole target" carve-out
    `_register_solids`'s own doc comment documents for Cut specifically.

    Each operand is converted via `_prepare_for_boolean` only if
    `_needs_bezier_preparation` says it actually has the problematic
    surface type - see that function's own doc comment for why converting
    an operand that doesn't need it (e.g. a plain box) is actively harmful,
    not just wasted work. `a` is additionally gated on `convert_a` (default
    true): every call site follows the same accumulator convention - `a` is
    the *running* fuse result across a multi-target Boss-fuse/Merge/
    Mirror-Pattern chain, `b` is always a not-yet-fused-in-this-chain Body -
    so callers pass `convert_a=False` once `a` has itself already been
    produced by an earlier `_safe_fuse` call in the same chain. This
    distinction is load-bearing, not a minor optimization: converting an
    operand that is itself a `BRepAlgoAPI_Fuse` *result* was confirmed to
    make the *next* Fuse call outright fail (`IsDone() == False`) even when
    `_needs_bezier_preparation` would otherwise say yes (a fuse result
    inherits its inputs' surface types, so a Sweep-derived accumulator can
    keep testing positive after being fused). A single, one-shot Fuse (the
    common Merge-of-2-Bodies case, including the original reported repro)
    is unaffected either way, since neither operand has been fused yet.

    Known residual gap, accepted for now given how narrow it is: a Body
    that is itself the *stored* result of an earlier, separate Feature's
    own Merge/Boss-fuse (not the same accumulator chain, but still
    replayed within the same `compute_part_bodies` call, which reruns the
    entire Feature history) is passed here as a "fresh" `b` - if it also
    happens to test positive for `_needs_bezier_preparation` (inherited
    from a Sweep-derived ancestor) it still gets re-converted, and if the
    underlying misclassification bug this guards against turns out to also
    apply to re-converting *that* kind of already-fused shape, this
    specific case wouldn't be caught until it actually happens. Tracking
    every shape's full fuse-provenance across the whole computed Part, not
    just within one accumulator loop, would close this but wasn't
    justified without a concrete repro of it actually occurring."""
    vol_a, vol_b = _volume(a), _volume(b)
    a_prepared = _prepare_for_boolean(a) if convert_a and _needs_bezier_preparation(a) else a
    b_prepared = _prepare_for_boolean(b) if _needs_bezier_preparation(b) else b
    try:
        fuse = _run_fuse(a_prepared, b_prepared)
    except RuntimeError as exc:
        raise _boolean_op_failed(op, body_ids) from exc
    if not fuse.IsDone():
        raise _boolean_op_failed(op, body_ids)
    shape = fuse.Shape()
    if not _fuse_result_is_sane(shape, vol_a, vol_b):
        raise _boolean_op_failed(op, body_ids)
    reference_history.note_operation(fuse)  # any conversion above was reported first, so the chain conversion -> fuse still names the caller's sub-shapes
    return shape


def _expand_split_target_ids(bodies: dict[str, TopoDS_Shape], target_body_ids: list[str]) -> dict[str, str]:
    """The existing Bodies a Boss's `target_body_ids` name. An id that exists is used as it is. One that does not may have
    been split since the Boss was made: a fuse that leaves disconnected solids is stored as `<id>#0`, `<id>#1` (see
    `_register_solids`), so the id then names those pieces, in their stored order, and the Boss fuses into all of them
    (which also re-joins them if the new solid bridges them). Without this a later Boss whose target was split found no
    Body and started a new one, so every later rail tube of the owner's platform deck became its own Body.

    Returns {existing Body id: the id the Boss named} in order. The fused result is registered under the NAMED id, so
    pieces that are re-joined get back the id they had before the split (and pieces that stay apart become `<id>#0`,
    `<id>#1` again) instead of ids that grow a suffix per fuse. Ids that were never split, and ids that name nothing at
    all, behave as before. Duplicates are dropped."""
    expanded: dict[str, str] = {}
    for target_id in target_body_ids:
        if target_id in bodies:
            matches = [target_id]
        else:
            prefix = f"{target_id}#"
            matches = [body_id for body_id in bodies if body_id.startswith(prefix)]
        for body_id in matches:
            expanded.setdefault(body_id, target_id)
    return expanded


def _apply_boss_or_cut(
    bodies: dict[str, TopoDS_Shape],
    feature_id: str,
    feature_index: dict[str, int],
    is_cut: bool,
    target_body_ids: list[str],
    solid: TopoDS_Shape,
) -> None:
    """Prompt F: the Boss/Cut fuse-into-targets/cut-from-targets/register-
    solids dispatch, extracted from `compute_part_bodies`'s own
    `ExtrudeFeature` handling (previously inline there, the only Feature
    type that needed it) so `RevolveFeature`'s identical Boss/Cut parity
    (Prompt F's own explicit "Boss/Cut parity with Extrude from day one"
    decision) can share the exact same fuse/cut/merge-tiebreak/body-split
    logic rather than duplicating it - unlike Fillet/Chamfer's simpler
    single-Body in-place modify, this merge logic (multi-target fuse, the
    `feature_index`-based survivor tie-break, `_register_solids`' handling
    of a multi-solid result) is intricate enough that copy-pasting it a
    second time would be a real duplication-of-subtle-logic risk, not just
    boilerplate.

    `feature_id`/`is_cut`/`target_body_ids`/`solid` are whichever Feature
    (Extrude or Revolve) just produced `solid` - see each call site in
    `compute_part_bodies` below."""
    if not is_cut:
        named_by = _expand_split_target_ids(bodies, target_body_ids)
        target_ids = list(named_by)
        if target_body_ids and not target_ids:
            logger.warning(
                "Boss feature %s: none of its target_body_ids currently exist "
                "(likely hidden) - starting a new Body instead",
                feature_id,
            )
        if not target_ids:
            _register_solids(bodies, feature_id, solid)
            return

        merged = solid
        merged_is_fresh = True
        for target_id in target_ids:
            merged = _safe_fuse(merged, bodies[target_id], "boss_fuse", target_ids, convert_a=merged_is_fresh)
            merged_is_fresh = False

        survivor_id = named_by[min(target_ids, key=lambda tid: feature_index[base_feature_id(tid)])]
        if isinstance(bodies, PartBodies):
            bodies.join(survivor_id, target_ids)
        for target_id in target_ids:
            del bodies[target_id]
        _register_solids(bodies, survivor_id, merged)
    else:
        for target_id in target_body_ids:
            if target_id not in bodies:
                logger.warning(
                    "Skipping Cut feature %s: target body %s does not exist",
                    feature_id,
                    target_id,
                )
                continue
            try:
                cut_op = BRepAlgoAPI_Cut(bodies[target_id], solid)
            except RuntimeError as exc:
                raise _boolean_op_failed("cut", [target_id]) from exc
            if not cut_op.IsDone():
                raise _boolean_op_failed("cut", [target_id])
            cut_result = cut_op.Shape()
            reference_history.note_operation(cut_op)
            del bodies[target_id]
            _register_solids(bodies, target_id, cut_result)


def _fuse_realized_instances(
    bodies: dict[str, TopoDS_Shape],
    feature_index: dict[str, int],
    base_ids: list[str],
    realized_shapes: list[TopoDS_Shape],
    copied: list[list[Copy]] | None = None,
) -> None:
    """Pattern/Mirror scoping's Phase 5 (`docs/pattern-mirror-scope.md`
    §2.10/§4, `MergeMode.FUSE_INTO_ONE`), shared by both `MirrorFeature`'s
    and `PatternFeature`'s own `compute_part_bodies` branches below: fuses
    every already-transformed shape in `realized_shapes` (Mirror's own
    mirrored copies, or Pattern's own non-seed/non-skipped instances)
    together with every existing Body named in `base_ids` (Mirror's own
    `source_body_ids`; Pattern's single-entry seed) via repeated
    `BRepAlgoAPI_Fuse` - the exact same call `_apply_boss_or_cut`'s own
    multi-target fuse already uses, generalized here to fuse a *group of
    newly-realized shapes* into a *group of pre-existing Bodies* rather
    than one new solid into N targets.

    The surviving Body id mirrors `_apply_boss_or_cut`'s own tie-break
    exactly: whichever `base_ids` entry's owning Feature sorts lowest in
    `feature_index` (`base_feature_id`-resolved, so a `#N`-suffixed source
    id still resolves to its real owning Feature) - the fused result
    inherits an existing Body's identity rather than minting a brand-new
    one, same as a Boss fused into a target. Every other `base_ids` entry
    is deleted from `bodies`; the fused shape is (re)registered under the
    survivor id via `_register_solids`, so a fuse that happens to produce
    more than one disconnected solid still splits correctly, same as any
    other Boss/Cut result. `base_ids` is assumed already known to exist in
    `bodies` - both call sites only reach here after their own resolver
    already proved every source Body it names resolved successfully."""
    merged: TopoDS_Shape | None = None
    merged_is_fresh = True
    for shape in realized_shapes:
        if merged is None:
            merged = shape
        else:
            merged = _safe_fuse(merged, shape, "merge_fuse", base_ids, convert_a=merged_is_fresh)
            merged_is_fresh = False
    for base_id in base_ids:
        if merged is None:
            merged = bodies[base_id]
        else:
            merged = _safe_fuse(merged, bodies[base_id], "merge_fuse", base_ids, convert_a=merged_is_fresh)
            merged_is_fresh = False

    survivor_id = min(base_ids, key=lambda bid: feature_index[base_feature_id(bid)])
    inputs: list[tuple[Copy, frozenset[Copy], TopoDS_Shape]] = []  # what goes in: what it is, what is inside it, and its shape
    if isinstance(bodies, PartBodies):
        survivor_first = sorted(base_ids, key=lambda base_id: base_id != survivor_id)
        inputs = [(bodies.copy_of(base_id) or Copy(base_id), bodies.joined_into(base_id), bodies[base_id]) for base_id in survivor_first]
        inputs += [(made[0], frozenset(made[1:]), shape) for made, shape in zip(copied or [], realized_shapes)]
        bodies.join(survivor_id, base_ids)
        bodies.hold(survivor_id, [one for made in copied or [] for one in made])
    for base_id in base_ids:
        del bodies[base_id]
    _register_solids(bodies, survivor_id, merged)
    if isinstance(bodies, PartBodies) and survivor_id not in bodies:
        _tell_apart(bodies, survivor_id, inputs)


# What a Body is that only copies welded to each other make up: none of them, so nothing that the cut list counts.
_COPIES_WELDED = Copy("", (("", 0),))


def _tell_apart(bodies: PartBodies, survivor_id: str, inputs: list[tuple[Copy, frozenset[Copy], TopoDS_Shape]]) -> None:
    """A fuse of shapes that do not all touch leaves several Bodies, all under the survivor's id. Each gets its own entry of what went into
    it: a corner of a shape says which Body that is. One that a single shape went into is still what that was (a copy, a member)."""
    pieces = [body_id for body_id in bodies if body_id.startswith(f"{survivor_id}#")]
    boxes = {}
    for body_id in pieces:
        boxes[body_id] = Bnd_Box()
        brepbndlib.Add(bodies[body_id], boxes[body_id])
    into: dict[str, list[tuple[Copy, frozenset[Copy]]]] = {body_id: [] for body_id in pieces}
    for one, inside, shape in inputs:
        corners = TopExp_Explorer(shape, TopAbs_VERTEX)
        if not corners.More():
            continue
        corner = topods.Vertex(corners.Current())
        near = [body_id for body_id in pieces if not boxes[body_id].IsOut(BRep_Tool.Pnt(corner))]
        if len(near) > 1:
            near = [min(near, key=lambda body_id: BRepExtrema_DistShapeShape(corner, bodies[body_id]).Value())]
        if near:
            into[near[0]].append((one, inside))
    for body_id, of_it in into.items():
        if of_it:
            originals = [one for one, _ in of_it if not one.made_by]
            itself = originals[0] if originals else of_it[0][0] if len(of_it) == 1 else _COPIES_WELDED
            bodies.copies[body_id] = itself
            bodies.inside[body_id] = frozenset(one for one, _ in of_it).union(*(inside for _, inside in of_it)) - {itself}


def resolve_feature_tool_shape_as_it_ran(
    part: Part, feature_id: str, excluded_feature_ids: frozenset[str] = frozenset()
) -> tuple[TopoDS_Shape, list[str], bool] | None:
    """`resolve_feature_tool_shape` for an already-persisted Feature, resolved against the Part exactly as it stood right before that
    Feature ran (every Feature from it on excluded, as well as `excluded_feature_ids`), not against some later state of the Bodies:
    the tool shape re-derives the Feature's own upstream references (its Sketch's anchor Plane's `face_ref`, say), and a raw face index
    resolved against a Body the Feature itself has already cut can name a different face (see `graph.excluded_feature_ids_after`). The one
    place this snapshot is taken, for Pattern's and Mirror's tool Features and for which Feature made a face (`face_owner.py`)."""
    order = topological_order(build_feature_graph(part))  # not the list's: an Extrude may be edited to use a Body made after it
    not_yet_run = order[order.index(feature_id) :] if feature_id in order else ()
    tool_excluded = excluded_feature_ids | {feature_id} | frozenset(not_yet_run)
    tool_bodies = compute_part_bodies(part, tool_excluded)
    return resolve_feature_tool_shape(part, tool_bodies, feature_id, tool_excluded)


def resolve_feature_tool_shape(
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature_id: str,
    excluded_feature_ids: frozenset[str],
) -> tuple[TopoDS_Shape, list[str], bool] | None:
    """Pattern/Mirror scoping's Phase 8 (`docs/pattern-mirror-scope.md`
    §2.11/§4): the standalone, pre-boolean tool shape for an arbitrary
    upstream `ExtrudeFeature`/`RevolveFeature`/`SweepFeature`/`GearFeature`
    (`docs/gear-design/02-gear-feature.md`), factored out of
    `compute_part_bodies`'s own inline branches below so both that loop
    *and* `MirrorFeature`/`PatternFeature`'s new `tool_feature_id` path
    (`app.document.mirror.resolve_mirror_tool_feature_from_bodies`/
    `app.document.pattern.resolve_pattern_tool_feature_from_bodies`) can
    share the identical computation, rather than `compute_part_bodies`'s
    own inline solid-construction-then-`_apply_boss_or_cut` calls being the
    only way to ever get at one of these Feature types' own raw solid.
    Bug fix (LOD investigation §6): `_apply_feature_to_bodies`'s own
    GearFeature/BevelGearFeature/LoftFeature branches below no longer call
    through here - they call their own `resolve_X_from_bodies` directly
    instead, specifically so they can keep that call's own `warnings`
    (this function discards them, below, since Pattern/Mirror's
    `tool_feature_id` path has no use for them) for `_feature_warnings_
    cache` - this function still serves ExtrudeFeature/RevolveFeature/
    SweepFeature/RackFeature's own `_apply_feature_to_bodies` branches
    unchanged, and every Feature type unchanged for Pattern/Mirror's own
    `tool_feature_id` path.

    Returns `(tool_shape, target_body_ids, is_cut)` - `target_body_ids`/
    `is_cut` are simply that Feature's own fields (`target_body_ids`,
    `extrude_type == CUT`/`mode == CUT`/`gear_type == CUT`), returned
    alongside the shape so a caller resolving an *arbitrary* Feature id
    (Pattern/Mirror's new path, which doesn't already know which type or
    which mode it is) doesn't have to re-derive the same isinstance
    dispatch a second time. Returns `None` - never raises - when
    `feature_id` doesn't resolve to one of the qualifying types at all, or
    (mirroring each existing branch's own inline tolerance) when its own
    `sketch_feature_id` doesn't resolve to a real `SketchFeature`, or its
    backing Sketch currently has no extrudable/revolvable/sweepable
    profile - the exact same "skip, don't fail the whole request" cases
    `compute_part_bodies`'s own branches already handled inline before
    this extraction, unchanged in substance, just centralized. `GearFeature`
    is the one exception to the "return None, don't raise" tolerance -
    unlike the Sketch-profile-backed types, it has no equivalent "currently
    has nothing to build" state, so `resolve_gear_from_bodies` always
    raises a structured `HTTPException` for a failure rather than
    returning `None` (see that function's own docstring). Still raises
    `HTTPException` for the same structured geometry-failure errors
    `_solid_for_extrude_feature`/`resolve_revolve_from_bodies`/
    `resolve_sweep_from_bodies`/`resolve_gear_from_bodies` themselves
    always could (`invalid_profile_ref`, `revolve_failed`, `sweep_failed`,
    `invalid_path_ref`, `disconnected_path`, `invalid_gear_parameters`,
    `gear_failed`, ...) - callers keep their own pre-existing per-type
    tolerance policy for those unchanged (see each call site below)."""
    from app.document.bevel import resolve_bevel_gear_from_bodies
    from app.document.gear import resolve_gear_from_bodies
    from app.document.loft import resolve_loft_from_bodies
    from app.document.rack import resolve_rack_from_bodies
    from app.document.revolve import resolve_revolve_from_bodies
    from app.document.sweep import resolve_sweep_from_bodies

    feature = part.get_feature(feature_id)

    if isinstance(feature, ExtrudeFeature):
        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Tool feature %s: referenced sketch feature %s not found",
                feature_id,
                feature.sketch_feature_id,
            )
            return None
        solid = _solid_for_extrude_feature(feature, sketch_feature, part, bodies, excluded_feature_ids)
        if solid is None:
            return None
        return solid, feature.target_body_ids, feature.extrude_type == ExtrudeType.CUT

    if isinstance(feature, RevolveFeature):
        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Tool feature %s: referenced sketch feature %s not found",
                feature_id,
                feature.sketch_feature_id,
            )
            return None
        solid = resolve_revolve_from_bodies(feature, sketch_feature, part, bodies, excluded_feature_ids)
        if solid is None:
            return None
        return solid, feature.target_body_ids, feature.mode == RevolveMode.CUT

    if isinstance(feature, SweepFeature):
        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Tool feature %s: referenced sketch feature %s not found",
                feature_id,
                feature.sketch_feature_id,
            )
            return None
        solid = resolve_sweep_from_bodies(feature, sketch_feature, part, bodies, excluded_feature_ids)
        if solid is None:
            return None
        return solid, feature.target_body_ids, feature.mode == SweepMode.CUT

    if isinstance(feature, GearFeature):
        # docs/gear-design/02-gear-feature.md: unlike Extrude/Revolve/Sweep,
        # a GearFeature has no backing SketchFeature to look up first - it
        # builds straight from its own parameters (00-conventions.md's
        # "gear teeth are not Sketch entities" decision) - and it never
        # returns None the way the three profile-based branches above can
        # (resolve_gear_from_bodies raises a structured HTTPException for
        # every failure mode instead, since a GearFeature has no
        # equivalent "temporarily has nothing to build" state a missing
        # Sketch profile represents for the others).
        # Its own non-blocking root-fillet-fallback warnings (second return
        # value) aren't surfaced through this path - same "only the
        # router's create/update endpoints put them on the Feature's own
        # response" treatment as LoftFeature's identical `_warnings` just
        # below.
        solid, _warnings = resolve_gear_from_bodies(feature, part, bodies, excluded_feature_ids)
        return solid, feature.target_body_ids, feature.gear_type == GearType.CUT

    if isinstance(feature, RackFeature):
        # docs/gear-design/03-rack.md: same "no backing SketchFeature,
        # always raises a structured HTTPException rather than returning
        # None" shape as GearFeature just above.
        solid = resolve_rack_from_bodies(feature, part, bodies, excluded_feature_ids)
        return solid, feature.target_body_ids, feature.rack_type == RackType.CUT

    if isinstance(feature, BevelGearFeature):
        # docs/gear-design/10-bevel-gear.md: same "no backing SketchFeature,
        # always raises a structured HTTPException rather than returning
        # None" shape as GearFeature/RackFeature just above. Its own non-
        # blocking warnings (fold-risk, face-width, assembly sanity checks -
        # second return value) aren't surfaced through this path, same
        # "only the router's create/update endpoints put them on the
        # Feature's own response" treatment as GearFeature/LoftFeature.
        solid, _warnings = resolve_bevel_gear_from_bodies(feature, part, bodies, excluded_feature_ids)
        return solid, feature.target_body_ids, feature.bevel_type == BevelGearType.CUT

    if isinstance(feature, LoftFeature):
        # docs/gear-design/04-helical-herringbone-loft.md: like GearFeature/
        # RackFeature, always raises a structured HTTPException rather than
        # returning None (fewer than 2 resolvable sections has no
        # equivalent "temporarily has nothing to build" state). Its own
        # non-blocking self-intersection warnings (resolve_loft_from_
        # bodies' second return value) aren't surfaced through this path -
        # only the router's create/update endpoints (which call
        # app.document.loft.resolve_loft directly) put them on the
        # Feature's own response.
        solid, _warnings = resolve_loft_from_bodies(feature, part, bodies, excluded_feature_ids)
        return solid, feature.target_body_ids, feature.mode == LoftMode.CUT

    if isinstance(feature, SpringFeature):
        # Always a new Body of its own (no Boss-into / Cut); raises a structured 422 on failure.
        from app.document.spring import resolve_spring_from_bodies

        return resolve_spring_from_bodies(feature, part, bodies, excluded_feature_ids), [], False

    if isinstance(feature, WrapFeature):
        from app.document.wrap import resolve_wrap_tool_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning("Tool feature %s: referenced sketch feature %s not found", feature_id, feature.sketch_feature_id)
            return None
        solid = resolve_wrap_tool_from_bodies(feature, sketch_feature, part, bodies, excluded_feature_ids)
        if solid is None:
            return None
        return solid, [] if feature.output == WrapOutput.BODY else [feature.face_ref.body_id], feature.output == WrapOutput.ENGRAVE

    return None


# Bug fix (LOD investigation §6, docs/lod-strategy/00-status.md): a
# part-scoped cache of the non-blocking `warnings` a Gear/BevelGear/Loft/
# GearChain/BevelPair Feature's own real construction produced the last
# time `_apply_feature_to_bodies` actually ran its step for that Feature -
# read back by `app.document.router`'s `_X_feature_response` helpers for a
# plain `GET /parts/{id}/features` re-read, instead of those helpers calling
# straight back into `resolve_gear`/`resolve_loft`/etc (the create/update
# entry points, which always self-exclude their own Feature id and so force
# `compute_part_bodies` onto its always-uncached branch - see each helper's
# own docstring in router.py for the full bug history).
#
# Deliberately a *separate* dict here, not an addition to `body_cache.
# _CheckpointChain`'s own snapshots - keeps `body_cache.py`'s generic
# checkpoint-chain mechanism (part-agnostic, Feature-type-agnostic, no
# concept of "warnings" at all) completely untouched, while still piggy-
# backing on its exact invalidation behaviour for free: `_apply_feature_to_
# bodies` (and so the `_record_feature_warnings` call inside each branch
# below) only ever runs for a Feature `body_cache.compute_with_cache`
# decided actually needs (re)computing - a real change to that Feature, a
# change somewhere upstream of it, or this Part's first-ever call - so
# simply overwriting this cache's own entry every time that happens keeps
# it exactly as correct as the Body itself, with no separate invalidation
# logic of its own to get out of sync. A Feature whose step hasn't run
# since the last `clear_feature_warnings_cache()` (a fresh process, or a
# native import reusing this Part's id) has no entry yet - `cached_feature_
# warnings` returns `[]` for it, mirroring every `_X_feature_response`
# helper's own pre-existing "soft-fail to `[]`" convention for a
# currently-unresolvable Feature.
_feature_warnings_cache: dict[str, dict[str, list[str]]] = {}

# True while the coarse bodies are made: they have stand-in gears and unmerged faces, so what is left out of them may well be in the Part.
_coarse_pass: contextvars.ContextVar[bool] = contextvars.ContextVar("coarse_pass", default=False)


def clear_feature_warnings_cache() -> None:
    """Mirrors `app.document.body_cache.clear()` exactly - called from the
    same place (`app.document.store.replace_document`) for the same reason
    (a freshly-imported Part can reuse an id a stale entry here still
    references with completely different Feature content)."""
    _feature_warnings_cache.clear()


def _record_feature_warnings(
    part: Part, feature_id: str, warnings: list[str], excluded_feature_ids: frozenset[str]
) -> None:
    """Records `warnings` for later `cached_feature_warnings` lookup, UNLESS
    `excluded_feature_ids` is non-empty - a non-empty set means this
    particular `_apply_feature_to_bodies` call is either the B4 true-
    rollback preview (`GET /parts/{id}/mesh`'s own
    `rollback_excluded_feature_ids`, a temporary "as if these Features
    didn't exist" view - see `compute_part_bodies`'s own docstring) or a
    create/update entry point's self-exclusion validation
    (`resolve_gear`/`resolve_loft`/etc, `compute_part_bodies(part,
    {feature.id})`) - bodies built under either is deliberately NOT this
    Part's real current state, so the `warnings` a Feature happens to
    produce while it runs *within* one of those calls must never overwrite
    this cache's own "real current state" entry, or a later plain `GET
    /features` re-read could serve a rollback- or validation-specific
    result instead of the Feature's own true one. Every call actually
    reached from `compute_part_bodies`'s cached branch (`body_cache.
    compute_with_cache`) always has an empty `excluded_feature_ids` - see
    that function's own docstring - so this is a no-op restriction for the
    one call path this cache actually exists to serve."""
    if excluded_feature_ids or _coarse_pass.get():
        return
    _feature_warnings_cache.setdefault(part.id, {})[feature_id] = warnings


def cached_feature_warnings(part: Part, feature_id: str) -> list[str]:
    """The `warnings` `_apply_feature_to_bodies` most recently recorded for
    `feature_id` the last time its own step actually ran inside
    `compute_part_bodies`'s cached branch - `[]` if never recorded (see this
    module's own `_feature_warnings_cache` docstring above). Callers should
    call `compute_part_bodies(part)` (the ordinary cached call) first, same
    as `/mesh` already does - that guarantees a Part's first-ever call
    computes every Feature's step at least once, so this is only ever
    stale-empty for a genuinely currently-unresolvable Feature, never a
    "hasn't been computed yet" gap for an otherwise-healthy one."""
    return _feature_warnings_cache.get(part.id, {}).get(feature_id, [])


def _apply_feature_to_bodies_impl(
    feature: Feature,
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature_index: dict[str, int],
    excluded_feature_ids: frozenset[str],
) -> None:
    """The per-Feature-type dispatch `compute_part_bodies` calls once per
    Feature id in its own topological order, mutating `bodies` in place -
    split out from that function (which now only handles topological
    ordering, the `excluded_feature_ids` exclusion check, and - since the
    herringbone/complex-gear timeout investigation - checkpoint-chain
    caching via `app.document.body_cache`) so its own per-step boundary is
    a real function call `body_cache.compute_with_cache` can snapshot
    around, not just a bare `continue` inside a big shared loop.

    Boss: fuses its new solid into every Body named in
    `feature.target_body_ids`. If that list is empty, the solid becomes a
    brand-new Body (or Bodies - see `_register_solids`) identified by
    `feature.id`. If it names 2+ existing Bodies, they are all fused
    together with the new solid - the merge result keeps whichever named
    id belongs to the Feature that appears earliest in `part.features` (a
    single, deterministic tie-break; see `base_feature_id`).

    Cut: subtracts its solid from every Body named in
    `feature.target_body_ids` (never empty by the time recompute runs - see
    app.document.router._validate_target_body_ids). A named Body that
    doesn't currently exist (e.g. excluded via `excluded_feature_ids`, or
    genuinely deleted) is skipped for that Body only (logged, not raised) -
    mirrors the old "Cut with nothing to cut from" skip behaviour.

    Amendment to A1's original rule: every Boss/Cut result (new, fused, or
    cut) is decomposed into its maximally-connected solid components (see
    `_register_solids`) before being (re)registered - a Body is always one
    connected piece of material, so a multi-profile Boss with disjoint
    outer loops, or a Cut that severs a Body into disconnected pieces,
    produces multiple Bodies from that one operation, not one compound
    Body. The common single-solid case is entirely unaffected (same ids as
    before this amendment).

    Prompt D: a `FilletFeature` modifies a Body already in `bodies` in
    place (see `app.document.fillet.resolve_fillet_from_bodies`), rather
    than adding or replacing an entry the way Boss/Cut do - `bodies[body_id]`
    is simply reassigned to the post-fillet shape, keeping the same key. A
    Fillet that can't currently be resolved (its edges span more than one
    Body, its own topology drifted since creation, or the fillet geometry
    itself fails) is skipped with a warning rather than raising - the same
    resilience `compute_part_bodies` already gives a Cut naming a Body that
    no longer exists, since this function computes the *whole* Part's
    Bodies unconditionally for every `/mesh` fetch and one bad Fillet
    shouldn't take down every other Body's response. The router's own
    create/update endpoints validate a Fillet eagerly instead (see
    `app.document.fillet.resolve_fillet`), so a genuinely invalid Fillet is
    normally never persisted in the first place - this fallback only ever
    matters for topology drift after the fact.

    Prompt E: `ChamferFeature` gets the identical branch, one entry down -
    same in-place `bodies[body_id]` reassignment, same skip-with-warning
    resilience, same "router validates eagerly, this is only the topology-
    drift fallback" reasoning - see `app.document.chamfer.
    resolve_chamfer_from_bodies`.

    Prompt F: `RevolveFeature` gets the identical Boss/Cut handling
    `ExtrudeFeature` does (see `_apply_boss_or_cut`, shared by both
    branches) - a Revolve's raw solid comes from `app.document.revolve.
    resolve_revolve_from_bodies` instead of `_solid_for_extrude_feature`,
    but is then fused/cut/registered into `bodies` by the exact same code
    path. Same resilience convention as Fillet/Chamfer: a Revolve that can't
    currently be resolved (unresolvable axis, revolve geometry failure) is
    skipped with a warning rather than raising - the router's own create/
    update endpoints validate a Revolve eagerly instead (see
    `app.document.revolve.resolve_revolve`), so this fallback only ever
    matters for topology drift after the fact.

    `SweepFeature` gets the identical Boss/Cut handling one branch further
    down - a Sweep's raw solid comes from `app.document.sweep.resolve_
    sweep_from_bodies` instead, same resilience convention (unresolvable
    path/disconnected path/sweep geometry failure is skipped with a
    warning rather than raising - the router's own create/update endpoints
    validate a Sweep eagerly instead, see `app.document.sweep.
    resolve_sweep`).

    Boolean family, first entry: `MergeFeature` fuses every Body named in
    `body_ids` together via the shared `_fuse_realized_instances` helper
    (an empty `realized_shapes` list - see that branch's own inline
    comment). Symmetric, no target/tool distinction, no options - every
    input Body is always consumed into the result, unlike Mirror/Pattern's
    optional `MergeMode.FUSE_INTO_ONE`.

    Boolean family, Subtract/Common: `BooleanFeature` delegates to
    `app.document.boolean.apply_boolean_to_bodies`, which mutates `bodies`
    in place - see that function's own docstring for the full fold/
    consume-vs-keep semantics.

    Boolean family, fourth/last entry: `SplitFeature` delegates to
    `app.document.split.resolve_split_pieces`, then registers both
    resulting pieces back under its own `target_body_id` (see this
    function's own `SplitFeature` branch below for why they're combined
    into one compound before a single `_register_solids` call)."""
    from app.document.boolean import apply_boolean_to_bodies
    from app.document.chamfer import resolve_chamfer_from_bodies
    from app.document.delete_body import apply_delete_body_to_bodies
    from app.document.delete_face import resolve_delete_face_from_bodies
    from app.document.fillet import resolve_fillet_from_bodies
    from app.document.move_body import resolve_move_body_from_bodies
    from app.document.move_face import resolve_move_face_from_bodies
    from app.document.scale_body import resolve_scale_body_from_bodies
    from app.document.shell import resolve_shell_from_bodies
    from app.document.import_geometry import resolve_import
    from app.document.mirror import (
        effective_mirror_source_body_ids,
        resolve_mirror_from_bodies,
        resolve_mirror_tool_feature_from_bodies,
    )
    from app.document.pattern import (
        effective_pattern_source_body_ids,
        resolve_pattern_from_bodies,
        resolve_pattern_tool_feature_from_bodies,
    )

    if isinstance(feature, FilletFeature):
        try:
            body_id, filleted_shape = resolve_fillet_from_bodies(bodies, feature)
        except HTTPException:
            logger.warning("Skipping FilletFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = filleted_shape
        return

    if isinstance(feature, ChamferFeature):
        try:
            body_id, chamfered_shape = resolve_chamfer_from_bodies(bodies, feature)
        except HTTPException:
            logger.warning("Skipping ChamferFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = chamfered_shape
        return

    if isinstance(feature, ShellFeature):
        # Hollows its Body in place (Fillet/Chamfer's "keep the same id"
        # pattern) - see `app.document.shell.resolve_shell_from_bodies`.
        # Same skip-with-warning resilience convention as Chamfer above.
        try:
            body_id, shelled_shape = resolve_shell_from_bodies(bodies, feature)
        except HTTPException:
            logger.warning("Skipping ShellFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = shelled_shape
        return

    if isinstance(feature, ImportFeature):
        try:
            solid = resolve_import(feature)
        except HTTPException as exc:
            # Mirrors the Sweep/Extrude branches' own narrow-catch fix:
            # only this Feature's own "bad file" failures are tolerated
            # (the router's create endpoint already validates eagerly,
            # so this only matters for a hand-crafted/legacy document);
            # anything else must still propagate.
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "import_failed",
                "invalid_import_data",
            ):
                raise
            logger.warning("Skipping ImportFeature %s: could not be resolved", feature.id)
            return
        # Deliberately not `_apply_boss_or_cut` (which registers via
        # `_register_solids`, splitting a result by walking its
        # `TopAbs_SOLID`s - correct for a real Extrude/Revolve/Sweep
        # boss, wrong here): a mesh import's own shape (see
        # `_shape_from_mesh_data`) is a bare, surface-less face with no
        # `TopoDS_Solid` at all, so that path would silently register
        # zero Bodies for it (caught by CI - an imported STL vanished
        # from `/mesh` entirely). ImportFeature has no Boss/Cut merge
        # concept of its own anyway (see its own docstring) - always
        # exactly one Body, keyed by this Feature's own id, whatever
        # `resolve_import` returned (a real B-rep solid for STEP, a
        # bare face for a mesh format) - never split even if a STEP
        # import happens to contain multiple disjoint solids.
        bodies[feature.id] = solid
        return

    if isinstance(feature, SurfaceFeature):
        # "Extrude but a shell instead of a solid" (see SurfaceFeature's
        # own docstring) - no Boss/Cut, no target_body_ids, so this always
        # mints a brand-new Surface under its own Feature id. Function-local
        # import mirrors this function's own Mirror/Pattern/Chamfer/Fillet/
        # import_geometry imports just below/above - avoids a circular
        # import (app.document.surface imports several names from this
        # module - wire_for_profile, select_profiles, EXTRUDABLE_STATUSES,
        # basis_normal - at its own module level).
        from app.document.surface import resolve_surface_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Skipping SurfaceFeature %s: referenced sketch feature %s not found",
                feature.id,
                feature.sketch_feature_id,
            )
            return
        shape = resolve_surface_from_bodies(feature, sketch_feature, part, bodies, excluded_feature_ids)
        if shape is None:
            return
        # Mirrors ImportFeature's own registration just above: a Shell (or
        # a Compound of Shells) has no TopAbs_SOLID for _register_solids'
        # own TopExp_Explorer walk to find, so this registers the raw
        # shape directly rather than going through that split-by-solid
        # path - the same "not every registered body is a TopoDS_Solid"
        # precedent.
        bodies[feature.id] = shape
        return

    if isinstance(feature, PlanarSurfaceFeature):
        # Phase 1 surfacing package: simplest of the five new surface-
        # producing tools - see PlanarSurfaceFeature's own docstring.
        # Function-local import mirrors this function's own SurfaceFeature
        # import just above (app.document.planar_surface imports several
        # names from this module at its own module level, so the reverse
        # import must stay function-local to avoid a circular import).
        # resolve_planar_surface_from_bodies follows LoftFeature's own
        # "always raise, never return None" contract, so this narrowly
        # tolerates only its own invalid_planar_surface_sketch error type -
        # anything else (e.g. a missing_reference from an upstream plane)
        # must still propagate and fail the whole request.
        from app.document.planar_surface import resolve_planar_surface_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Skipping PlanarSurfaceFeature %s: referenced sketch feature %s not found",
                feature.id,
                feature.sketch_feature_id,
            )
            return
        try:
            shape = resolve_planar_surface_from_bodies(
                feature, sketch_feature, part, bodies, excluded_feature_ids
            )
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") != "invalid_planar_surface_sketch":
                raise
            logger.warning("Skipping PlanarSurfaceFeature %s: could not be resolved", feature.id)
            return
        # Mirrors SurfaceFeature's own registration just above - a bare
        # Face/Compound has no TopAbs_SOLID for _register_solids' own
        # TopExp_Explorer walk to find.
        bodies[feature.id] = shape
        return

    if isinstance(feature, RevolveSurfaceFeature):
        # Phase 1 surfacing package: mirrors SurfaceFeature's own "skip,
        # don't fail /mesh" tolerance for a stale/edited-away Sketch
        # (resolve_revolve_surface_from_bodies returns None for that case),
        # plus a blanket HTTPException catch for a genuine axis/build
        # failure - the same tolerance RevolveFeature's own Boss/Cut branch
        # already has (see that branch's own comment).
        from app.document.revolve_surface import resolve_revolve_surface_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Skipping RevolveSurfaceFeature %s: referenced sketch feature %s not found",
                feature.id,
                feature.sketch_feature_id,
            )
            return
        try:
            shape = resolve_revolve_surface_from_bodies(
                feature, sketch_feature, part, bodies, excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping RevolveSurfaceFeature %s: could not be resolved", feature.id)
            return
        if shape is None:
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, SweptSurfaceFeature):
        # Phase 1 surfacing package: same tolerance shape as
        # RevolveSurfaceFeature just above - resolve_swept_surface_from_
        # bodies returns None for a stale/edited-away Sketch, and a
        # genuine path/build/holes failure is tolerated broadly here too.
        from app.document.swept_surface import resolve_swept_surface_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning(
                "Skipping SweptSurfaceFeature %s: referenced sketch feature %s not found",
                feature.id,
                feature.sketch_feature_id,
            )
            return
        try:
            shape = resolve_swept_surface_from_bodies(
                feature, sketch_feature, part, bodies, excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping SweptSurfaceFeature %s: could not be resolved", feature.id)
            return
        if shape is None:
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, CurveFeature):
        # A Curve feature (Helix/Intersection curve) is not a Body or
        # Surface, but is registered into `bodies` under its own Feature id
        # anyway (mirrors SurfaceFeature's own registration above) so
        # `get_part_mesh` can tessellate/display it standalone via the same
        # pipeline, and so its individual edges become pickable via the
        # ordinary `SubShapeRef`/`resolve_subshape_from_bodies` machinery,
        # same as any other registered shape. Function-local import mirrors
        # every other surface-family import just above (`app.document.curve`
        # itself imports several names from this module at its own module
        # level, so the reverse import must stay function-local).
        from app.document.curve import resolve_curve_from_bodies

        try:
            resolved = resolve_curve_from_bodies(part, feature, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping CurveFeature %s: could not be resolved", feature.id)
            return
        bodies[feature.id] = resolved.wire
        return

    if isinstance(feature, Sketch3DFeature):
        # No Body, but its points as they are at this place in the history, for whatever uses them further on.
        from app.document.sketch_3d import solve_sketch

        if isinstance(bodies, PartBodies):
            bodies.sketches_3d[feature.id] = solve_sketch(part, feature, bodies, excluded_feature_ids)
        return

    if isinstance(feature, FillSurfaceFeature):
        # Mirrors SweptSurfaceFeature's own tolerance shape just above -
        # a stale/edited-away boundary reference is skipped, not a hard
        # failure of the whole `/mesh` request.
        from app.document.fill_surface import resolve_fill_surface_from_bodies

        try:
            shape = resolve_fill_surface_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping FillSurfaceFeature %s: could not be resolved", feature.id)
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, LoftSurfaceFeature):
        # Phase 1 surfacing package: mirrors LoftFeature's own branch
        # further down - narrowly tolerates only this module's own
        # invalid_loft_surface_section/loft_surface_failed error types,
        # and threads its own non-blocking self-intersection warnings
        # through _record_feature_warnings the identical way LoftFeature's
        # own branch does, so a plain GET .../features re-read can surface
        # them via cached_feature_warnings.
        from app.document.loft_surface import resolve_loft_surface_from_bodies

        try:
            shape, warnings = resolve_loft_surface_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_loft_surface_section",
                "loft_surface_failed",
            ):
                raise
            logger.warning("Skipping LoftSurfaceFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        bodies[feature.id] = shape
        return

    if isinstance(feature, RuledSurfaceFeature):
        # Phase 1 surfacing package: a thin delegating wrapper around
        # LoftSurfaceFeature's own construction (see its own docstring) -
        # tolerated broadly since a genuine failure here can legitimately
        # surface with either this module's own invalid_ruled_surface_
        # sections type or app.document.loft_surface's own error types
        # (the delegated call can raise either).
        from app.document.ruled_surface import resolve_ruled_surface_from_bodies

        try:
            shape = resolve_ruled_surface_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping RuledSurfaceFeature %s: could not be resolved", feature.id)
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, ThickenFeature):
        # Phase 2 surfacing package: mirrors LoftSurfaceFeature's own
        # tolerance shape just above - a blanket HTTPException catch (an
        # invalid/stale surface_feature_id reference, or a genuine thicken
        # failure, are both tolerated here the same "skip, don't fail
        # /mesh" way every other Phase 1/2 surfacing branch already is).
        # Unlike the seven shell-producing tools, a Thicken solid DOES have
        # a TopAbs_SOLID for _register_solids' own TopExp_Explorer walk to
        # find, so it's registered the same way LoftFeature's own solid is.
        from app.document.thicken import resolve_thicken_from_bodies

        try:
            solid, warnings = resolve_thicken_from_bodies(
                feature, part, bodies, excluded_feature_ids, check_self_intersection=not excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping ThickenFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        # `self_intersecting`, read back by a plain GET via cached_feature_warnings
        # (same path as LoftFeature's warnings).
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _register_solids(bodies, feature.id, solid)
        return

    if isinstance(feature, KnitSurfaceFeature):
        # Phase 2 surfacing package: mirrors SurfaceFeature's own
        # registration - a sewn Shell/Compound has no TopAbs_SOLID for
        # _register_solids' own TopExp_Explorer walk to find.
        from app.document.knit_surface import resolve_knit_surface_from_bodies

        try:
            shape = resolve_knit_surface_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping KnitSurfaceFeature %s: could not be resolved", feature.id)
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, SolidFromSurfacesFeature):
        # Phase 2 surfacing package: a genuine TopoDS_Solid (unlike Knit
        # Surfaces just above), registered via _register_solids the same
        # way ThickenFeature's own solid is.
        from app.document.solid_from_surfaces import resolve_solid_from_surfaces_from_bodies

        try:
            solid = resolve_solid_from_surfaces_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping SolidFromSurfacesFeature %s: could not be resolved", feature.id)
            return
        _register_solids(bodies, feature.id, solid)
        return

    if isinstance(feature, OffsetSurfaceFeature):
        # Phase 2 surfacing package, last of the four: mirrors KnitSurface
        # Feature's own registration - a bare offset Face/Shell has no
        # TopAbs_SOLID either.
        from app.document.offset_surface import resolve_offset_surface_from_bodies

        try:
            shape = resolve_offset_surface_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping OffsetSurfaceFeature %s: could not be resolved", feature.id)
            return
        bodies[feature.id] = shape
        return

    if isinstance(feature, MirrorFeature):
        if feature.tool_feature_id is not None:
            # Phase 8 (§2.11): a third, mutually-exclusive seed-picking
            # mode - mirrors the referenced upstream Cut/Boss-into-
            # target Feature's own tool shape once and applies a single
            # Cut/Fuse directly against its own target Body, in place -
            # see `resolve_mirror_tool_feature_from_bodies`'s own
            # docstring. Registered the same way `_apply_boss_or_cut`'s
            # own Cut-mode branch registers its result (re-split via
            # `_register_solids` in case the boolean happens to produce
            # more than one disconnected solid).
            try:
                target_id, new_shape = resolve_mirror_tool_feature_from_bodies(
                    part, bodies, feature, excluded_feature_ids
                )
            except HTTPException:
                logger.warning("Skipping MirrorFeature %s: could not be resolved", feature.id)
                return
            del bodies[target_id]
            _register_solids(bodies, target_id, new_shape)
            return

        try:
            mirrored_shapes = resolve_mirror_from_bodies(part, bodies, feature, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping MirrorFeature %s: could not be resolved", feature.id)
            return
        # Boss-with-no-target semantics (see MirrorFeature's own
        # docstring) - every mirrored copy is a brand-new, never-merged
        # Body in Phase 1, so this reuses `_register_solids` directly
        # rather than `_apply_boss_or_cut` (which also knows how to
        # fuse/cut into `target_body_ids`, a concept Mirror doesn't have
        # until Phase 5's merge option). One source Body registers under
        # this Feature's own id directly (unchanged from before multi-
        # body seeding); 2+ sources - Phase 6's `source_feature_ids`
        # expansion included - each get their own `#N`-suffixed id
        # (mirrors `_register_solids`'s own single-vs-multiple naming
        # convention, applied here across sources rather than within
        # one already-registered shape).
        #
        # `merge == FUSE_INTO_ONE` (Phase 5) instead fuses every mirrored
        # copy plus every source Body together into one Body, via the
        # shared `_fuse_realized_instances` helper above - `base_ids` is
        # the Phase 6 effective (source_body_ids + resolved source_
        # feature_ids) list, not the raw field, so a Feature-tree-picked
        # source's own real Body is absorbed into the fuse too.
        source_ids = effective_mirror_source_body_ids(bodies, feature)
        if feature.merge == MergeMode.FUSE_INTO_ONE:
            copied = [bodies.copied(source_id, feature.id, 0, mirrored=True) for source_id in source_ids] if isinstance(bodies, PartBodies) else None
            _fuse_realized_instances(bodies, feature_index, source_ids, mirrored_shapes, copied)
            return
        if isinstance(bodies, PartBodies):
            for i, source_id in enumerate(source_ids):
                body_id = feature.id if len(source_ids) == 1 else f"{feature.id}#{i}"
                bodies.add_copy(body_id, source_id, feature.id, 0, mirrored=True)
        if len(mirrored_shapes) == 1:
            # On-device feedback ("mirror about plane produced no
            # additional instances" for a Surface source): a mirrored
            # Surface has no solids to explode - see
            # `_register_solids_or_shape`'s own doc comment.
            _register_solids_or_shape(bodies, feature.id, mirrored_shapes[0])
        else:
            for i, shape in enumerate(mirrored_shapes):
                _register_solids_or_shape(bodies, f"{feature.id}#{i}", shape)
        return

    if isinstance(feature, MergeFeature):
        # Boolean family, first entry: fuses every named Body together via
        # the shared `_fuse_realized_instances` helper above, with an empty
        # `realized_shapes` list - unlike Mirror/Pattern's own FUSE_INTO_ONE
        # call (fusing newly-realized shapes into pre-existing base Bodies),
        # Merge has no newly-realized shapes of its own at all, only
        # `body_ids` naming N pre-existing Bodies uniformly - passing an
        # empty list there degrades that helper's own two-phase fuse loop
        # into "fuse every base_id together", exactly what a symmetric,
        # options-free Merge needs, with no signature change required.
        # `body_ids` entries not currently present in `bodies` (hidden via
        # `excluded_feature_ids`, or genuinely deleted) are skipped with a
        # warning rather than raising - the router's own create/update
        # endpoints validate eagerly instead (`_validate_merge_body_ids`),
        # so this fallback only ever matters for topology drift after the
        # fact, same resilience convention as Fillet/Chamfer/Revolve/Sweep
        # above.
        present_body_ids = [bid for bid in feature.body_ids if bid in bodies]
        if len(present_body_ids) < 2:
            logger.warning(
                "Skipping MergeFeature %s: fewer than 2 of its body_ids currently exist", feature.id
            )
            return
        _fuse_realized_instances(bodies, feature_index, present_body_ids, [])
        return

    if isinstance(feature, BooleanFeature):
        # Boolean family, Subtract/Common: unlike Merge's symmetric fuse,
        # this has a real target/tool distinction over two sets of
        # already-existing, already-registered Bodies - see
        # `app.document.boolean.apply_boolean_to_bodies`'s own docstring
        # for the full fold/consume-vs-keep semantics; it mutates `bodies`
        # in place, the same convention `_apply_boss_or_cut` uses.
        apply_boolean_to_bodies(bodies, feature)
        return

    if isinstance(feature, DeleteBodyFeature):
        # Direct Editing family, first entry: unlike every Boolean-family
        # branch above, this has no OCCT geometry of its own to construct -
        # see `app.document.delete_body.apply_delete_body_to_bodies`'s own
        # docstring for the full skip-with-warning resilience convention
        # (identical to `apply_boolean_to_bodies`'s tool-body removal).
        apply_delete_body_to_bodies(bodies, feature)
        return

    if isinstance(feature, ScaleBodyFeature):
        # Direct Editing family, second entry: modifies its Body in place
        # (Fillet/Chamfer's own reassign-`bodies[body_id]` pattern) - see
        # `app.document.scale_body.resolve_scale_body_from_bodies`'s own
        # docstring for the rigid+scale transform. Same skip-with-warning
        # resilience convention as Fillet/Chamfer above - the router's own
        # create/update endpoints validate a Scale eagerly instead (see
        # `resolve_scale_body`), so this fallback only ever matters for
        # topology drift after the fact.
        try:
            body_id, scaled_shape = resolve_scale_body_from_bodies(bodies, feature)
        except HTTPException:
            logger.warning("Skipping ScaleBodyFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = scaled_shape
        return

    if isinstance(feature, MoveBodyFeature):
        # Direct Editing family, third entry ("Move/Copy Body"): see
        # `app.document.move_body.resolve_move_body_from_bodies`'s own
        # docstring for the rotate-then-translate transform. Same skip-
        # with-warning resilience convention as Fillet/Chamfer/Scale Body
        # above. `feature.make_copy` is the one Direct Editing branch that
        # genuinely differs from the in-place-reassign template: `True`
        # mints a brand-new Body under this Feature's own id (mirrors
        # Mirror's own single-source `_register_solids` registration),
        # leaving `feature.body_id` itself untouched; `False` (default)
        # reassigns `bodies[body_id]` in place, identical to Fillet/
        # Chamfer/Scale Body.
        try:
            body_id, moved_shape = resolve_move_body_from_bodies(
                part, bodies, feature, excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping MoveBodyFeature %s: could not be resolved", feature.id)
            return
        if feature.make_copy:
            if isinstance(bodies, PartBodies):
                bodies.add_copy(feature.id, body_id, feature.id, 0, mirrored=False)
            _register_solids(bodies, feature.id, moved_shape)
        else:
            bodies[body_id] = moved_shape
        return

    if isinstance(feature, DeleteFaceFeature):
        # Direct Editing family, fourth entry: modifies its Body in place -
        # see `app.document.delete_face.resolve_delete_face_from_bodies`'s
        # own docstring for the BRepAlgoAPI_Defeaturing technique and its
        # fail-closed contract. Same skip-with-warning resilience
        # convention as Fillet/Chamfer/Scale Body/Move Body above.
        try:
            body_id, healed_shape = resolve_delete_face_from_bodies(bodies, feature)
        except HTTPException:
            logger.warning("Skipping DeleteFaceFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = healed_shape
        return

    if isinstance(feature, MoveFaceFeature):
        # Direct Editing family, fifth/last entry: modifies its Body in
        # place - see `app.document.move_face.resolve_move_face_from_
        # bodies`'s own docstring for the extrude-and-boolean technique.
        # Same skip-with-warning resilience convention as every other
        # Direct Editing branch above. Needs `part`/`excluded_feature_ids`
        # (unlike Fillet/Chamfer/Scale Body's simpler two-argument
        # resolvers) only because `direction_ref` resolution needs them,
        # mirroring the MoveBodyFeature branch's identical shape just
        # above.
        try:
            body_id, moved_face_shape = resolve_move_face_from_bodies(
                part, bodies, feature, excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping MoveFaceFeature %s: could not be resolved", feature.id)
            return
        bodies[body_id] = moved_face_shape
        return

    if isinstance(feature, SplitFeature):
        # Boolean family, fourth/last entry: unlike Merge/Boolean (which
        # combine 2+ already-existing Bodies), a Split takes exactly one
        # target and produces exactly two pieces from it - see
        # `app.document.split.resolve_split_pieces`'s own docstring for the
        # oversized-half-space-block technique. Both pieces are combined
        # into one compound and run through `_register_solids` together
        # (rather than two separate calls, which would have the second
        # overwrite the first's un-suffixed registration) so they land as
        # `target_body_id#0`/`target_body_id#1` in `_explode_solids`'s own
        # deterministic visitation order - `piece_a` (Common) always first,
        # `piece_b` (Cut) always second - the same #N-suffix convention
        # every other multi-solid-producing operation in this codebase
        # already uses. Either piece resolving to zero solids (e.g. the
        # tool doesn't actually cross the target Body) simply registers
        # only the other one, un-suffixed - same "zero solids registers
        # nothing" tolerance `_register_solids` already documents.
        from app.document.split import resolve_split_pieces

        result = resolve_split_pieces(part, bodies, feature, excluded_feature_ids)
        if result is None:
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        piece_a, piece_b = result
        # A tool that no longer crosses the Body (an upstream edit moved it) leaves one piece empty: the Split is kept (refusing here would
        # drop every later feature) but says so, so the client can show the user which Split to re-pick.
        from app.document.split import SPLIT_NO_CUT_WARNING, split_piece_is_empty

        no_cut = split_piece_is_empty(piece_a) or split_piece_is_empty(piece_b)
        _record_feature_warnings(part, feature.id, [SPLIT_NO_CUT_WARNING] if no_cut else [], excluded_feature_ids)
        target_id = feature.target_body_id
        del bodies[target_id]
        combined = TopoDS_Compound()
        builder = BRep_Builder()
        builder.MakeCompound(combined)
        builder.Add(combined, piece_a)
        builder.Add(combined, piece_b)
        _register_solids(bodies, target_id, combined)
        return

    if isinstance(feature, PatternFeature):
        if feature.tool_feature_id is not None:
            # Phase 8 (§2.11): mirrors MirrorFeature's own tool_
            # feature_id branch above - see `resolve_pattern_tool_
            # feature_from_bodies`'s own docstring for the "union every
            # realized copy into one combined tool, then one boolean"
            # shape.
            try:
                target_id, new_shape = resolve_pattern_tool_feature_from_bodies(
                    part, bodies, feature, excluded_feature_ids
                )
            except HTTPException:
                logger.warning("Skipping PatternFeature %s: could not be resolved", feature.id)
                return
            del bodies[target_id]
            _register_solids(bodies, target_id, new_shape)
            return

        try:
            per_source_instances = resolve_pattern_from_bodies(
                part, bodies, feature, excluded_feature_ids
            )
        except HTTPException:
            logger.warning("Skipping PatternFeature %s: could not be resolved", feature.id)
            return
        # Index 0 (each source's own seed Body) is never a key in that
        # source's own inner dict (see `PatternFeature`'s own docstring)
        # - a source's seed Body is already registered under its own id
        # by whichever earlier Feature produced it, and this Feature
        # never touches it, same Boss-with-no-target semantics
        # `MirrorFeature` uses.
        #
        # `merge == FUSE_INTO_ONE` (Phase 5) instead fuses every realized
        # (non-skipped) instance across every source plus every source's
        # own untouched seed Body together into one Body, registered
        # under whichever source's own id sorts lowest - via the shared
        # `_fuse_realized_instances` helper above. `base_ids` is the
        # Phase 6 effective (source_body_ids + resolved source_
        # feature_ids) list, not the raw field.
        if feature.merge == MergeMode.FUSE_INTO_ONE:
            base_ids = effective_pattern_source_body_ids(bodies, feature)
            realized_shapes = [
                shape for instances in per_source_instances.values() for shape in instances.values()
            ]
            copied = None
            if isinstance(bodies, PartBodies):  # before the fuse, which puts what the sources hold together
                copied = [bodies.copied(source_id, feature.id, index, mirrored=False) for source_id, instances in per_source_instances.items() for index in instances]
            _fuse_realized_instances(bodies, feature_index, base_ids, realized_shapes, copied)
        elif len(per_source_instances) == 1:
            # The pre-Phase-6 single-source shape, unchanged: every new
            # instance is a brand-new Body keyed by the pattern's own
            # linear index alone - `feature.id` for exactly one (a
            # `count_1 * count_2 == 2` Rectangular pattern, or a
            # `count_angular == 2` Circular one), `f"{feature.id}#
            # {index}"` per instance otherwise (mirrors `_register_
            # solids`'s own single-vs-multiple naming convention, keyed
            # by the pattern's own linear index - row-major
            # `i*count_2+j` for Rectangular, the plain angular-step
            # index for Circular - not a freshly reindexed 0..N-1
            # either way, so a skip-instance picker can address the
            # exact same indices).
            ((source_id, instances),) = per_source_instances.items()
            if isinstance(bodies, PartBodies):
                for index in instances:
                    body_id = feature.id if len(instances) == 1 else f"{feature.id}#{index}"
                    bodies.add_copy(body_id, source_id, feature.id, index, mirrored=False)
            if len(instances) == 1:
                ((_, only_shape),) = instances.items()
                # On-device feedback ("pattern along z-axis produced no
                # additional instances" for a Surface source): a patterned
                # Surface has no solids to explode - see
                # `_register_solids_or_shape`'s own doc comment.
                _register_solids_or_shape(bodies, feature.id, only_shape)
            else:
                for index, shape in instances.items():
                    _register_solids_or_shape(bodies, f"{feature.id}#{index}", shape)
        else:
            # Phase 6: 2+ sources - every instance is a brand-new Body
            # keyed by both which source it belongs to (`source_index`,
            # the source's own position in `effective_pattern_source_
            # body_ids`' order) and the pattern's own linear index
            # within that source, `f"{feature.id}#{source_index}_
            # {index}"` - a new, source-aware generalization of the
            # single-source `#{index}` scheme above (kept distinct
            # rather than always prefixing a source index, so every
            # pre-Phase-6 single-source Pattern's own Body ids are
            # completely unaffected by this change).
            for source_index, (source_id, instances) in enumerate(per_source_instances.items()):
                for index, shape in instances.items():
                    if isinstance(bodies, PartBodies):
                        bodies.add_copy(f"{feature.id}#{source_index}_{index}", source_id, feature.id, index, mirrored=False)
                    _register_solids_or_shape(bodies, f"{feature.id}#{source_index}_{index}", shape)
        return

    if isinstance(feature, RevolveFeature):
        # Phase 8: this branch's own solid computation now goes through
        # `resolve_feature_tool_shape`, the same shared entry point
        # Pattern/Mirror's new `tool_feature_id` path uses - see that
        # function's own docstring. The try/except here keeps this
        # branch's own pre-existing blanket-tolerance policy unchanged
        # (any `HTTPException` from resolving this Revolve is tolerated,
        # not just a narrow subset - matching the pre-extraction code
        # exactly).
        try:
            result = resolve_feature_tool_shape(part, bodies, feature.id, excluded_feature_ids)
        except HTTPException:
            logger.warning("Skipping RevolveFeature %s: could not be resolved", feature.id)
            return
        if result is None:
            return
        solid, target_body_ids, is_cut = result
        _apply_boss_or_cut(bodies, feature.id, feature_index, is_cut, target_body_ids, solid)
        return

    if isinstance(feature, SweepFeature):
        try:
            result = resolve_feature_tool_shape(part, bodies, feature.id, excluded_feature_ids)
        except HTTPException as exc:
            # Tolerates this Sweep's own stale/broken references
            # (an edited-away path segment, a disconnected path, a
            # geometrically-invalid sweep, a stale profile_refs pick) -
            # deliberately narrower than a blanket `except
            # HTTPException`, matching the fix applied to the
            # ExtrudeFeature branch below for the identical reason: a
            # `missing_reference` from `resolve_sketch_basis` (B4 true
            # rollback deliberately excluding an upstream Feature this
            # Sweep's Profile or path depends on) must still propagate
            # and fail the whole request, not be swallowed as "this
            # Sweep is just stale."
            detail = exc.detail if isinstance(exc.detail, dict) else {}
            if detail.get("type") not in _SWEEP_FAILURES and not isinstance(exc, OwnReferenceUnresolved):
                raise
            logger.warning("Skipping SweepFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [_left_out_warning(feature, detail.get("type", "missing_reference"))], excluded_feature_ids)
            return
        left_out = [_left_out_warning(feature, "no_usable_profile")] if result is None else []
        _record_feature_warnings(part, feature.id, left_out, excluded_feature_ids)
        if result is None:
            return
        solid, target_body_ids, is_cut = result
        _apply_boss_or_cut(bodies, feature.id, feature_index, is_cut, target_body_ids, solid)
        return

    if isinstance(feature, GearFeature):
        # docs/gear-design/02-gear-feature.md: calls resolve_gear_from_
        # bodies directly rather than through resolve_feature_tool_shape
        # (unlike RevolveFeature/SweepFeature just above, which genuinely
        # need that function's generic Sketch-backed dispatch) - this
        # branch already knows its own Feature type, and calling straight
        # through is what lets it keep this build's own non-blocking
        # `warnings` (root-fillet-fallback findings, undercut warnings)
        # instead of discarding them, so `_record_feature_warnings` below
        # can make them available to a later plain `GET /features` re-read
        # (see this module's own `_feature_warnings_cache` docstring) -
        # `resolve_feature_tool_shape`'s own GearFeature branch would have
        # discarded them the same way it still does for Pattern/Mirror's
        # own `tool_feature_id` path, which has no such need. Always raises
        # a structured HTTPException on failure rather than returning None
        # (no backing Sketch, so no "currently has nothing to build" state
        # to tolerate) - every gear-specific failure mode is caught and
        # skipped here the same way every other Feature type's own branch
        # tolerates its own structured errors; anything else (e.g. a
        # missing_reference from an upstream plane_ref) still propagates
        # and fails the whole request.
        from app.document.gear import resolve_gear_from_bodies

        try:
            solid, warnings = resolve_gear_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_gear_parameters",
                "gear_failed",
            ):
                raise
            logger.warning("Skipping GearFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _apply_boss_or_cut(
            bodies, feature.id, feature_index, feature.gear_type == GearType.CUT, feature.target_body_ids, solid
        )
        return

    if isinstance(feature, RackFeature):
        # docs/gear-design/03-rack.md: mirrors the GearFeature branch
        # just above exactly, including its own structured error types.
        try:
            result = resolve_feature_tool_shape(part, bodies, feature.id, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_rack_parameters",
                "rack_failed",
            ):
                raise
            logger.warning("Skipping RackFeature %s: could not be resolved", feature.id)
            return
        if result is None:
            return
        solid, target_body_ids, is_cut = result
        _apply_boss_or_cut(bodies, feature.id, feature_index, is_cut, target_body_ids, solid)
        return

    if isinstance(feature, WrapFeature):
        from app.document.wrap import resolve_wrap_from_bodies

        sketch_feature = part.get_feature(feature.sketch_feature_id)
        if not isinstance(sketch_feature, SketchFeature):
            logger.warning("Skipping WrapFeature %s: referenced sketch feature %s not found", feature.id, feature.sketch_feature_id)
            return
        try:
            shape = resolve_wrap_from_bodies(feature, sketch_feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            # As for a Sweep: only what this Wrap itself has lost. A lost plane of its sketch still fails the request.
            detail = exc.detail if isinstance(exc.detail, dict) else {}
            if detail.get("type") not in _WRAP_FAILURES and not isinstance(exc, OwnReferenceUnresolved):
                raise
            logger.warning("Skipping WrapFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [_left_out_warning(feature, detail.get("type", "missing_reference"))], excluded_feature_ids)
            return
        left_out = [_left_out_warning(feature, "no_usable_profile")] if shape is None else []
        _record_feature_warnings(part, feature.id, left_out, excluded_feature_ids)
        if shape is None:
            return
        if feature.output == WrapOutput.SURFACE:
            bodies[feature.id] = shape
        elif feature.output == WrapOutput.BODY:
            _register_solids(bodies, feature.id, shape)
        else:
            del bodies[feature.face_ref.body_id]
            _register_solids(bodies, feature.face_ref.body_id, shape)
        return

    if isinstance(feature, FabricationFeature):
        from app.document.fabrication import add_members_to_bodies

        add_members_to_bodies(part, feature, bodies, excluded_feature_ids)
        return

    if isinstance(feature, SpringFeature):
        # Mirrors the RackFeature branch just above: a spring whose numbers no longer make one (or
        # whose sweep fails) is skipped, anything else (a missing plane) fails the request.
        try:
            result = resolve_feature_tool_shape(part, bodies, feature.id, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_spring_parameters",
                "spring_failed",
            ):
                raise
            logger.warning("Skipping SpringFeature %s: could not be resolved", feature.id)
            return
        if result is None:
            return
        solid, target_body_ids, is_cut = result
        _apply_boss_or_cut(bodies, feature.id, feature_index, is_cut, target_body_ids, solid)
        return

    if isinstance(feature, BevelGearFeature):
        # docs/gear-design/10-bevel-gear.md: calls resolve_bevel_gear_from_
        # bodies directly rather than through resolve_feature_tool_shape -
        # mirrors the GearFeature branch above exactly, including its own
        # structured error types, for the identical "keep this build's own
        # `warnings` instead of discarding them" reason (see that branch's
        # own comment).
        from app.document.bevel import resolve_bevel_gear_from_bodies

        try:
            solid, warnings = resolve_bevel_gear_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_bevel_parameters",
                "bevel_failed",
            ):
                raise
            logger.warning("Skipping BevelGearFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _apply_boss_or_cut(
            bodies, feature.id, feature_index, feature.bevel_type == BevelGearType.CUT, feature.target_body_ids, solid
        )
        return

    if isinstance(feature, LoftFeature):
        # docs/gear-design/04-helical-herringbone-loft.md: calls
        # resolve_loft_from_bodies directly rather than through
        # resolve_feature_tool_shape, for the identical "keep this build's
        # own `warnings` (self-intersection findings) instead of
        # discarding them" reason the GearFeature/BevelGearFeature branches
        # above give. Tolerates this Loft's own stale/broken references (an
        # edited-away section, an unresolvable reference_point, a
        # geometrically-invalid loft) - mirrors the SweepFeature branch
        # above's deliberately narrow catch for the identical reason (a
        # missing_reference from an upstream plane/Sketch dependency must
        # still propagate and fail the whole request).
        from app.document.loft import resolve_loft_from_bodies

        try:
            solid, warnings = resolve_loft_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_loft_section",
                "loft_failed",
            ):
                raise
            logger.warning("Skipping LoftFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _apply_boss_or_cut(
            bodies, feature.id, feature_index, feature.mode == LoftMode.CUT, feature.target_body_ids, solid
        )
        return

    if isinstance(feature, GearChainFeature):
        # docs/gear-design/05-gear-chain-and-planetary.md: no Boss/Cut
        # concept at all (see that Feature's own docstring) - always
        # mints brand-new Bodies, so this registers the returned
        # compound directly via `_register_solids` rather than going
        # through `_apply_boss_or_cut`/`resolve_feature_tool_shape`.
        # `resolve_gear_chain_from_bodies` reuses `app.document.gear`'s
        # and `app.document.rack`'s own construction internally, so it
        # can raise any of their structured error types too, in
        # addition to its own.
        from app.document.gear_chain import resolve_gear_chain_from_bodies

        try:
            shape, warnings = resolve_gear_chain_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_gear_chain_parameters",
                "gear_chain_compound_join_failed",
                "gear_chain_failed",
                "invalid_gear_parameters",
                "gear_failed",
                "invalid_rack_parameters",
                "rack_failed",
            ):
                raise
            logger.warning("Skipping GearChainFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        # Bug fix (LOD investigation §6): kept (previously `_warnings`,
        # discarded) so a later plain `GET /features` re-read can read it
        # back via `cached_feature_warnings` instead of re-resolving this
        # Feature from scratch - see this module's own
        # `_feature_warnings_cache` docstring above.
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _register_solids(bodies, feature.id, shape)
        return

    if isinstance(feature, PlanetaryGearFeature):
        # Same "no Boss/Cut, always mints brand-new Bodies" shape as
        # GearChainFeature just above - see that branch's own comment.
        from app.document.planetary_gear import resolve_planetary_from_bodies

        try:
            shape = resolve_planetary_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_planetary_parameters",
                "invalid_gear_parameters",
                "gear_failed",
            ):
                raise
            logger.warning("Skipping PlanetaryGearFeature %s: could not be resolved", feature.id)
            return
        _register_solids(bodies, feature.id, shape)
        return

    if isinstance(feature, BevelPairFeature):
        # docs/gear-design/11-bevel-pair.md: same "no Boss/Cut, always
        # mints brand-new Bodies" shape as GearChainFeature/
        # PlanetaryGearFeature just above - see GearChainFeature's own
        # comment. resolve_bevel_pair_from_bodies reuses app.document.
        # bevel's own _assemble_gear_solid internally, so it can raise
        # that module's own bevel_failed error type too, in addition to
        # its own invalid_bevel_pair_parameters.
        from app.document.bevel_pair import resolve_bevel_pair_from_bodies

        try:
            shape, warnings = resolve_bevel_pair_from_bodies(feature, part, bodies, excluded_feature_ids)
        except HTTPException as exc:
            if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                "invalid_bevel_pair_parameters",
                "bevel_failed",
            ):
                raise
            logger.warning("Skipping BevelPairFeature %s: could not be resolved", feature.id)
            _record_feature_warnings(part, feature.id, [], excluded_feature_ids)
            return
        # Bug fix (LOD investigation §6): kept (previously `_warnings`,
        # discarded) so a later plain `GET /features` re-read can read it
        # back via `cached_feature_warnings` instead of re-resolving this
        # Feature (its entire real spiral-bevel-pair build, including the
        # meshing-phase search) from scratch - see this module's own
        # `_feature_warnings_cache` docstring above.
        _record_feature_warnings(part, feature.id, warnings, excluded_feature_ids)
        _register_solids(bodies, feature.id, shape)
        return

    if not isinstance(feature, ExtrudeFeature):
        return

    try:
        result = resolve_feature_tool_shape(part, bodies, feature.id, excluded_feature_ids)
    except HTTPException as exc:
        # Prompt G: profile_refs can now raise invalid_profile_ref (e.g.
        # topology drift since creation) - tolerated here the same way
        # Fillet/Chamfer/Revolve's own branches tolerate their own
        # topology-drift failures, so one Extrude with a stale
        # profile_refs pick doesn't take down every other Body's
        # response. Deliberately narrower than a blanket `except
        # HTTPException`, though (bug fix: a blanket catch here briefly
        # regressed `test_rollback_excluded_feature_ids_still_breaks_a_
        # downstream_plane_as_intended` - a `missing_reference` raised
        # by `resolve_sketch_basis` because B4's true rollback
        # deliberately excluded an upstream Feature must still
        # propagate and fail the whole request, exactly as it did
        # before profile_refs existed; only `invalid_profile_ref`
        # itself is a "this Extrude specifically has stale data"
        # failure worth swallowing).
        #
        # docs/extrude-scope.md: likewise a wall along an open line, or
        # along a direction, that a later edit made impossible (a `reason`
        # is only on those), a direction or an end whose edge or face is lost, and an end that no longer covers the profile.
        detail = exc.detail if isinstance(exc.detail, dict) else {}
        own_failure = (
            detail.get("type") in _OWN_FAILURES
            or (detail.get("type") == "thin_extrude_failed" and "reason" in detail)
            or isinstance(exc, OwnReferenceUnresolved)
        )
        if not own_failure:
            raise
        logger.warning("Skipping ExtrudeFeature %s: could not be resolved", feature.id)
        warning = _left_out_warning(feature, detail.get("type", "missing_reference"))
        _record_feature_warnings(part, feature.id, [warning], excluded_feature_ids)
        return
    left_out = [_left_out_warning(feature, "no_usable_profile")] if result is None else []
    _record_feature_warnings(part, feature.id, left_out, excluded_feature_ids)
    if result is None:
        return

    solid, target_body_ids, is_cut = result
    _apply_boss_or_cut(bodies, feature.id, feature_index, is_cut, target_body_ids, solid)


def _unify_same_domain(shape: TopoDS_Shape) -> TopoDS_Shape:
    """Merges coincident/coplanar faces left behind by a Fuse/Cut (most
    commonly: a Boss landing flush on an existing face) - see the Move Face
    V2 spike findings in `docs/direct-editing-scope.md` for why this
    exists: `BRepOffset_MakeOffset` (Move Face V2's own per-face variable-
    offset engine) reliably fails on that exact topology otherwise, even
    for an offset nowhere near large enough to be a genuine "neighbor-
    consuming" case. Confirmed via three separate real-pythonocc-core
    spikes (the same section) that `TopExp_Explorer`'s own face-visitation
    order (what `mesh.py`'s `tessellate_shape` uses for the client's own
    `face_id`) still matches `topexp.MapShapes`'s order (what
    `resolve_subshape_from_bodies` uses to resolve a `SubShapeRef.index`)
    after this runs, including with a Fillet/Chamfer blend face present -
    confirmed *not* to merge a curved blend face into an adjacent
    coincident planar one, only genuinely coincident/coplanar faces.

    Falls back to `shape` itself, unmodified, if the unify pass produces a
    null or invalid result, or if `Build()` itself raises a raw OCCT
    `RuntimeError` (confirmed reachable: a `Geom_RectangularTrimmedSurface`
    with an out-of-range V parameter, seen on a `_safe_fuse` fallback result
    whose operands were converted via `_prepare_for_boolean` - the same
    class of "OCCT's own `Build()` doesn't always fail gracefully into a
    null/invalid result" failure `fillet.py`'s/`chamfer.py`'s own
    `_build_fillet`/`_build_chamfer` already guard against for their own
    Build() calls). Either way this is new-to-the-codebase machinery
    running against arbitrary real Part geometry, not just the primitives
    spiked - fail open to the pre-unify shape rather than losing a Body or
    crashing `/mesh` over a `SubShapeRef`-numbering optimization."""
    if not BRepCheck_Analyzer(shape).IsValid():
        # Never hand a shape OCCT already calls invalid to the unifier: on a sewn, open IGES surface set (37 shells, 700 faces) `Build()` segfaults,
        # which no `except` can catch and which takes the whole server down. The pre-unify shape is what we fall back to anyway.
        return shape
    unify = ShapeUpgrade_UnifySameDomain(shape, True, True, True)
    try:
        unify.Build()
    except RuntimeError:
        return shape
    unified = unify.Shape()
    if unified is None or unified.IsNull() or not BRepCheck_Analyzer(unified).IsValid():
        return shape
    reference_history.note_operation(unify.History(), authoritative=False)  # merges faces only: its silence is not evidence of consumption
    return unified


def _apply_feature_to_bodies(
    feature: Feature,
    part: Part,
    bodies: dict[str, TopoDS_Shape],
    feature_index: dict[str, int],
    excluded_feature_ids: frozenset[str],
    unify: bool = True,
) -> None:
    """Thin wrapper around `_apply_feature_to_bodies_impl` (the real per-
    Feature-type dispatch, see its own docstring) that additionally runs
    every Body this call actually touched through `_unify_same_domain`
    when `unify` is true - the real `compute_part_bodies` path always
    passes `unify=True`; `compute_part_bodies_coarse` passes `unify=False`
    (its own output is never persisted and never resolved against a
    `SubShapeRef`, so paying the unify cost there is pure waste - see that
    function's own docstring).

    "Touched" is determined by a before/after key-and-identity diff on
    `bodies` around the `_impl` call, not by threading a return value
    through every one of that function's own many mutation points
    (Boss/Cut/Fillet/Chamfer/Mirror/Pattern/Boolean/Split/Direct-Editing-
    family/...) - each already reassigns `bodies[some_id]` to a fresh
    shape object rather than mutating one in place, so identity
    (`is not`) reliably distinguishes "this key's shape actually changed
    this call" from "this key already existed, untouched, from an earlier
    step" without needing to understand any one branch's own internals."""
    from app.document.sketch_3d import Sketch3DEntityLost
    from app.document.square_to_line import SquarePlaneLost

    before = dict(bodies)
    reference_history.begin_step(feature.id, bodies)
    coarse = _coarse_pass.set(not unify)
    try:
        _apply_feature_to_bodies_impl(feature, part, bodies, feature_index, excluded_feature_ids)
    except Sketch3DEntityLost:
        # Whatever the Feature is: a line or a point deleted from a 3D sketch is this Feature's lost reference, never a failure of the Part.
        logger.warning("Skipping %s %s: a line or point of a 3D sketch it uses is gone", feature.type, feature.id)
    except SquarePlaneLost:
        # Also whatever the Feature is: the plane square to a line that it stands on cannot be made any more.
        logger.warning("Skipping %s %s: a plane it uses cannot be made", feature.type, feature.id)
    finally:
        _coarse_pass.reset(coarse)
    if unify and not isinstance(feature, FabricationFeature):  # its members come unified, once for all that share a shape
        for body_id, shape in list(bodies.items()):
            if before.get(body_id) is shape:
                continue
            bodies[body_id] = _unify_same_domain(shape)
    # Reference-identity overhaul: a no-op unless a history trace is being recorded (see app.document.reference_history).
    reference_history.end_step(feature.id, before, bodies)


def excluded_with_own_id(part: Part, feature_id: str, excluded_feature_ids: frozenset[str]) -> frozenset[str]:
    """`excluded_feature_ids` plus `feature_id`, but only when that Feature is already in `part.features`. For the `compute_part_bodies` call
    ONLY: the `_from_bodies` resolvers must still be given the full `excluded | {feature_id}`, because a non-empty set is also what stops them
    recording edge provenance (`_record_feature_edge_provenance`) for a Feature that is only being validated.

    The `resolve_sweep`/`resolve_revolve`/`resolve_loft` entry points validate a Feature *before* it is added, so excluding its own id
    was a no-op on the result - yet any non-empty exclusion set takes `compute_part_bodies`' uncached path, which rebuilds every earlier
    Feature from scratch. Validating N sweeps one after another (an AI plan, a harness) then rebuilt the whole history each time, a cost
    quadratic in N. With the Feature absent the exclusion changes nothing, so the empty set (and the checkpoint cache) is used instead."""
    if any(f.id == feature_id for f in part.features):
        return excluded_feature_ids | {feature_id}
    return excluded_feature_ids


def compute_part_bodies(
    part: Part, excluded_feature_ids: frozenset[str] = frozenset()
) -> dict[str, TopoDS_Shape]:
    """Recomputes every Body in `part`, keyed by stable Body id (A1) -
    replaces the old single-accumulated-solid `compute_part_solid`. Each
    Feature's own effect on `bodies` is `_apply_feature_to_bodies`'s job
    (see its own docstring for the Boss/Cut/Fillet/Chamfer/etc. semantics)
    - this function only handles topological ordering, the
    `excluded_feature_ids` exclusion check, and (below) checkpoint-chain
    caching.

    Processes `part.features` in dependency-graph topological order (see
    `build_feature_graph`/app.document.graph.topological_order) rather than
    raw list order, though for every Part with no `target_body_ids` edge
    reaching back past its immediately preceding Feature this produces
    exactly the same order list order already did.

    An ExtrudeFeature (or any other Feature type) whose id is in
    `excluded_feature_ids` is skipped entirely, as if it weren't in the
    Part's history at all - used ONLY for B4 true-rollback ("pretend this
    Feature and everything after it doesn't exist yet while I edit an
    earlier one"), never for the client's plain Hide/Show. Bug fix
    (post-C4): those two were originally the same client-side set/query-
    param (`hidden_feature_ids`) on the theory that "hidden" and "doesn't
    exist for recompute purposes" were equivalent - true as long as
    nothing else could ever reference a hidden Body's own topology. Once
    Create Plane (C2) could anchor a Plane to a Body face, that stopped
    holding: hiding the Extrude that produced a Body used by a *different*,
    still-visible Plane (and anything built on that Plane - C3's Sketch-on-
    Plane/Extrude-on-that-Sketch) made the Plane's own face_ref resolve to
    nothing, throwing `missing_reference` and taking the *entire* `/mesh`
    response down with it - including unrelated Bodies that had nothing
    wrong with them. `excluded_feature_ids` now carries only the
    true-rollback set; a Body hidden via plain Hide/Show is always still
    fully computed here and only filtered out afterward, at the response
    layer - see app.document.router.get_part_mesh's own
    `hidden_feature_ids` (the renamed, now purely cosmetic parameter).

    On-device feedback (herringbone/complex-gear timeout investigation):
    a non-empty `excluded_feature_ids` (the B4 true-rollback preview) is
    deliberately never cached - it's a temporary, per-call "as if these
    didn't exist" view rather than the Part's own real current state, and
    mixing it into the same checkpoint chain as ordinary calls would risk
    a rollback preview accidentally poisoning (or being poisoned by) the
    real cache. Every ordinary call - every Feature create/update's own
    eager validation, every `GET /mesh` fetch - passes the default empty
    `frozenset()` and goes through `app.document.body_cache.
    compute_with_cache` instead: the whole point of that module is that a
    Part containing one genuinely expensive Feature (a complex helical/
    herringbone `GearFeature`, say) no longer pays that Feature's own cost
    again on every later, otherwise-unrelated edit to the same Part - see
    that module's own docstring for the full design and correctness
    argument."""
    feature_index = {feature.id: i for i, feature in enumerate(part.features)}
    order = topological_order(build_feature_graph(part))

    if excluded_feature_ids:
        bodies: dict[str, TopoDS_Shape] = PartBodies()
        for feature_id in order:
            feature = part.get_feature(feature_id)
            if feature.id in excluded_feature_ids:
                continue
            _apply_feature_to_bodies(feature, part, bodies, feature_index, excluded_feature_ids)
        return bodies

    features_by_id = {feature_id: part.get_feature(feature_id) for feature_id in order}

    def _apply_step(feature_id: str, bodies: dict[str, TopoDS_Shape]) -> None:
        _apply_feature_to_bodies(features_by_id[feature_id], part, bodies, feature_index, excluded_feature_ids)

    return body_cache.compute_with_cache(part.id, order, features_by_id, _apply_step)


def rebuild_steps(part: Part, excluded_feature_ids: frozenset[str], up_to: set[str] | None = None) -> dict[str, tuple[PartBodies, PartBodies]]:
    """Each Feature that was run, with the Bodies before and after it. From the checkpoint chain, unless something is excluded, or only what
    comes before the Features in `up_to` is wanted and the Part was never built: then in one walk of its own, which is not kept. Where the
    history cannot go on, the rest is missing."""
    steps: dict[str, tuple[PartBodies, PartBodies]] = {}
    if not excluded_feature_ids and (up_to is None or body_cache.chain_for(part.id) is not None):
        with contextlib.suppress(HTTPException, RuntimeError):
            compute_part_bodies(part)  # brings the chain up to date
        chain = body_cache.chain_for(part.id)
        before = PartBodies()
        for feature_id, after in zip(chain.order, chain.snapshots) if chain is not None else ():
            steps[feature_id] = (before, after)
            before = after
        return steps
    feature_index = {feature.id: i for i, feature in enumerate(part.features)}
    bodies = PartBodies()
    left = None if up_to is None else set(up_to)
    for feature_id in topological_order(build_feature_graph(part)):
        if left is not None and not left:
            break
        if feature_id in excluded_feature_ids:
            continue
        before = PartBodies(bodies)
        try:
            _apply_feature_to_bodies(part.get_feature(feature_id), part, bodies, feature_index, excluded_feature_ids)
        except (HTTPException, RuntimeError):
            logger.warning("Part %s cannot be built past Feature %s", part.id, feature_id)
            break
        steps[feature_id] = (before, PartBodies(bodies))
        if left is not None:
            left.discard(feature_id)
    return steps


def compute_part_bodies_coarse(
    part: Part, excluded_feature_ids: frozenset[str] = frozenset()
) -> dict[str, TopoDS_Shape]:
    """`docs/lod-strategy/01-design.md` SS4: `compute_part_bodies`'s coarse
    counterpart, for `app.document.router`'s `tier=coarse` mesh query and
    coarse-preview endpoints. Identical topological walk over `part.
    features`, but a Gear/BevelGear/BevelPair/GearChain/PlanetaryGear/
    Pattern/Loft Feature's own contribution is built via its coarse
    resolver (a cheap real-OCCT construction - see each of those modules'
    own "Coarse (LOD) construction" section) instead of its real
    `resolve_X_from_bodies` construction; every other Feature type
    (Extrude, Boolean, Split, Surface, ...) is resolved exactly as
    `_apply_feature_to_bodies` already would - those have no coarse
    builder of their own (`01-design.md` SS3's own explicit scope-down:
    `BooleanFeature`/`SplitFeature`/`SurfaceFeature` confirmed not
    worth it), so there is nothing to substitute for them here, and their
    own real cost is unchanged by this function's existence (this only
    ever makes the Feature types above cheaper, never anything else more
    expensive).

    A brand-new function, not a modified `_apply_feature_to_bodies` -
    `compute_part_bodies`'s own real code path (and every one of its
    existing callers) is completely untouched by this addition.

    Deliberately uncached - `app.document.body_cache`'s checkpoint chain is
    never consulted or written here (same reasoning `compute_part_bodies`'s
    own non-empty-`excluded_feature_ids` branch already uses to skip it: a
    coarse result is a temporary, per-call rendering artifact, not the
    Part's own real current state, and must never leak into - or be
    poisoned by - the real cache a later real `compute_part_bodies` call
    reads back). Coarse geometry computed here is never persisted and never
    registered against any Feature's own graph state - purely a return
    value for the caller to tessellate and discard."""
    from app.document.bevel import resolve_bevel_gear_coarse_from_bodies
    from app.document.bevel_pair import resolve_bevel_pair_coarse_from_bodies
    from app.document.gear import resolve_gear_coarse_from_bodies
    from app.document.gear_chain import resolve_gear_chain_coarse_from_bodies
    from app.document.loft import resolve_loft_coarse_from_bodies
    from app.document.pattern import resolve_pattern_coarse_from_bodies
    from app.document.planetary_gear import resolve_planetary_coarse_from_bodies
    from app.document.sketch_3d import Sketch3DEntityLost
    from app.document.square_to_line import SquarePlaneLost

    feature_index = {feature.id: i for i, feature in enumerate(part.features)}
    order = topological_order(build_feature_graph(part))
    bodies: dict[str, TopoDS_Shape] = PartBodies()

    def apply(feature: Feature) -> None:

        if isinstance(feature, GearFeature):
            try:
                solid = resolve_gear_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_gear_parameters",
                    "gear_failed",
                ):
                    raise
                logger.warning("Skipping coarse GearFeature %s: could not be resolved", feature.id)
                return
            _apply_boss_or_cut(
                bodies, feature.id, feature_index, feature.gear_type == GearType.CUT, feature.target_body_ids, solid
            )
            return

        if isinstance(feature, BevelGearFeature):
            try:
                solid = resolve_bevel_gear_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_bevel_parameters",
                    "bevel_failed",
                ):
                    raise
                logger.warning("Skipping coarse BevelGearFeature %s: could not be resolved", feature.id)
                return
            _apply_boss_or_cut(
                bodies,
                feature.id,
                feature_index,
                feature.bevel_type == BevelGearType.CUT,
                feature.target_body_ids,
                solid,
            )
            return

        if isinstance(feature, BevelPairFeature):
            try:
                shape = resolve_bevel_pair_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_bevel_pair_parameters",
                    "bevel_failed",
                ):
                    raise
                logger.warning("Skipping coarse BevelPairFeature %s: could not be resolved", feature.id)
                return
            _register_solids(bodies, feature.id, shape)
            return

        if isinstance(feature, GearChainFeature):
            try:
                shape = resolve_gear_chain_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_gear_chain_parameters",
                    "gear_chain_compound_join_failed",
                    "gear_chain_failed",
                    "invalid_gear_parameters",
                    "gear_failed",
                    "invalid_rack_parameters",
                    "rack_failed",
                ):
                    raise
                logger.warning("Skipping coarse GearChainFeature %s: could not be resolved", feature.id)
                return
            _register_solids(bodies, feature.id, shape)
            return

        if isinstance(feature, PlanetaryGearFeature):
            try:
                shape = resolve_planetary_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_planetary_parameters",
                    "invalid_gear_parameters",
                    "gear_failed",
                ):
                    raise
                logger.warning("Skipping coarse PlanetaryGearFeature %s: could not be resolved", feature.id)
                return
            _register_solids(bodies, feature.id, shape)
            return

        if isinstance(feature, PatternFeature):
            # `docs/lod-strategy/01-design.md` SS3: mirrors the real
            # `_apply_feature_to_bodies` PatternFeature branch's own
            # blanket `except HTTPException` tolerance above (that branch
            # never narrows to specific structured error types either) -
            # a coarse rendering pass tolerates a Pattern that currently
            # can't resolve at all exactly as loosely as the real pass
            # does. Always registers under `feature.id`
            # (`_register_solids`, chunk 2's own multi-Body coarse
            # convention) regardless of `tool_feature_id` - see `resolve_
            # pattern_coarse_from_bodies`'s own docstring for why a coarse
            # tool-feature pattern never touches its own target Body.
            try:
                shape = resolve_pattern_coarse_from_bodies(part, bodies, feature, excluded_feature_ids)
            except HTTPException:
                logger.warning("Skipping coarse PatternFeature %s: could not be resolved", feature.id)
                return
            _register_solids(bodies, feature.id, shape)
            return

        if isinstance(feature, LoftFeature):
            try:
                solid = resolve_loft_coarse_from_bodies(feature, part, bodies, excluded_feature_ids)
            except HTTPException as exc:
                if not isinstance(exc.detail, dict) or exc.detail.get("type") not in (
                    "invalid_loft_section",
                    "loft_failed",
                ):
                    raise
                logger.warning("Skipping coarse LoftFeature %s: could not be resolved", feature.id)
                return
            _apply_boss_or_cut(
                bodies, feature.id, feature_index, feature.mode == LoftMode.CUT, feature.target_body_ids, solid
            )
            return

        _apply_feature_to_bodies(feature, part, bodies, feature_index, excluded_feature_ids, unify=False)

    for feature_id in order:
        if feature_id in excluded_feature_ids:
            continue
        try:
            apply(part.get_feature(feature_id))
        except Sketch3DEntityLost:  # see `_apply_feature_to_bodies`
            logger.warning("Skipping coarse feature %s: a line or point of a 3D sketch it uses is gone", feature_id)
        except SquarePlaneLost:
            logger.warning("Skipping coarse feature %s: a plane it uses cannot be made", feature_id)

    return bodies


def coarse_eligible_feature_ids(part: Part) -> frozenset[str]:
    """Every Feature id in `part` that `compute_part_bodies_coarse` above
    builds via a coarse resolver rather than real construction -
    `app.document.router`'s `tier=coarse` mesh query uses this to filter
    its response down to just the Bodies a coarse-eligible Feature
    produced (`docs/lod-strategy/01-design.md` SS4: "for any Body whose
    producing Feature is coarse-eligible"), leaving every other Body's
    entry out rather than re-serving it unchanged. Extended by chunks 3/4
    (`docs/lod-strategy/00-status.md`'s "Dispatched implementation
    sessions") to add `PatternFeature`/`LoftFeature` once each had its own
    coarse resolver - `compute_part_bodies_coarse`'s own gear-family
    branches above are otherwise untouched by that addition."""
    return frozenset(
        feature.id
        for feature in part.features
        if isinstance(
            feature,
            (
                GearFeature,
                BevelGearFeature,
                BevelPairFeature,
                GearChainFeature,
                PlanetaryGearFeature,
                PatternFeature,
                LoftFeature,
            ),
        )
    )


_TOPABS_FOR_SUBSHAPE_TYPE = {
    SubShapeType.EDGE: TopAbs_EDGE,
    SubShapeType.FACE: TopAbs_FACE,
    # C4: same 0-based topexp.MapShapes(body, TopAbs_VERTEX, ...) index
    # scheme app.document.mesh._extract_topology_vertices already assigns
    # the client's topology_vertex_ids from.
    SubShapeType.VERTEX: TopAbs_VERTEX,
}


def _missing_reference(ref: SubShapeRef, reason: str | None = None) -> HTTPException:
    """B1: the structured `missing_reference` validation error `resolve_
    subshape` raises whenever `ref` can no longer be resolved - matches
    app.document.router._validate_target_body_ids's established envelope
    (a plain `HTTPException(status_code=..., detail=...)`, no custom wrapper
    type), just with a structured `detail` dict instead of a plain string,
    per B1's own testing checklist (the failure is specific enough - which
    body, which shape kind, which index - that a client can offer "please
    reselect" instead of a generic message). 422, matching Cut's own
    already-established "structurally invalid, not just malformed" use of
    422 in `_validate_target_body_ids`."""
    detail = {
        "type": "missing_reference",
        "body_id": ref.body_id,
        "shape_type": ref.shape_type.value,
        "index": ref.index,
    }
    if reason is not None:
        detail["reason"] = reason  # why a signed reference could not be re-found: "no_match" | "ambiguous"
    return HTTPException(status_code=422, detail=detail)


def resolve_subshape_from_bodies(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> TopoDS_Shape:
    """B1/C3: the core of `resolve_subshape` below, split out so a caller
    that already has an in-progress `bodies` dict on hand (C3: `app.document.
    create_plane`'s `_from_bodies` resolvers, called from inside `compute_
    part_bodies`'s own topological-order loop while resolving a custom
    plane's basis - see `_solid_for_extrude_feature`) can resolve a
    `SubShapeRef` without triggering another top-level `compute_part_bodies`
    call, which would recurse forever. `resolve_subshape` itself is now a
    thin "compute bodies, then look up" wrapper around this."""
    body = bodies.get(ref.body_id)
    if body is None:
        raise _missing_reference(ref)

    # Measure tool: a BODY ref has no sub-shape to enumerate - it resolves
    # directly to the whole Body's own shape (`_TOPABS_FOR_SUBSHAPE_TYPE`
    # has no BODY entry, and never needs one).
    if ref.shape_type == SubShapeType.BODY:
        return body

    # Reference-identity overhaul (docs/reference-identity-design.md): a reference that carries a geometric signature is re-found when its index has gone
    # stale (an upstream edit renumbered the Body), and fails closed - never silently resolves to a look-alike - when it cannot be found unambiguously.
    index = ref.index
    if ref.lost_reason is not None:
        # OCCT history said an upstream Feature consumed this sub-shape (set by `refresh_feature_subshape_refs`): never bind a look-alike.
        raise _missing_reference(ref, reason=ref.lost_reason)
    if ref.signature is not None:
        from app.document.subshape_identity import decide_subshape

        decision = decide_subshape(ref, body)
        if decision.index is None:
            raise _missing_reference(ref, reason=decision.reason or "no_match")
        index = decision.index

    shape_map = TopTools_IndexedMapOfShape()
    topexp.MapShapes(body, _TOPABS_FOR_SUBSHAPE_TYPE[ref.shape_type], shape_map)
    if not (0 <= index < shape_map.Size()):
        raise _missing_reference(ref)

    return shape_map.FindKey(index + 1)


def apply_rigid_transform_to_shape(shape: TopoDS_Shape, transform: RigidTransform) -> TopoDS_Shape:
    """Places `shape` (in its own Part's local frame) into world space via
    `transform` - shared by the Measure tool and the Section tool (both
    assembly-testing bug fixes: a face/body picked on a placed Occurrence
    needs to be measured/sectioned in world space, not its own Part's
    untouched local frame). Two independent, sequential
    `BRepBuilderAPI_Transform` calls (rotate about the world origin, then
    translate) rather than composing a single `gp_Trsf` via `Multiplied()`,
    mirroring `app.document.move_body`'s own established pattern (see that
    module's own docstring for why: this codebase has no other precedent
    for `gp_Trsf` composition ordering, so two calls whose own individual
    meaning is unambiguous is preferred). Rotate-then-translate matches
    `RigidTransform`'s own convention (`app.document.assembly.
    apply_transform_to_point`'s identical plain-vector-math version) -
    `rotation_angle_degrees == 0`/a zero translation each skip their own
    call entirely, the common case for an axis-aligned or un-rotated
    Occurrence."""
    if transform.rotation_angle_degrees != 0:
        rotation = gp_Trsf()
        rotation.SetRotation(
            gp_Ax1(gp_Pnt(0.0, 0.0, 0.0), gp_Dir(*transform.rotation_axis)), math.radians(transform.rotation_angle_degrees)
        )
        shape = BRepBuilderAPI_Transform(shape, rotation, True).Shape()
    if transform.translation != (0.0, 0.0, 0.0):
        translation = gp_Trsf()
        translation.SetTranslation(gp_Vec(*transform.translation))
        shape = BRepBuilderAPI_Transform(shape, translation, True).Shape()
    return shape


def edge_endpoint_vertex_refs(bodies: dict[str, TopoDS_Shape], ref: SubShapeRef) -> tuple[SubShapeRef, SubShapeRef]:
    """Sketcher-roadmap Phase 4.3 v2: the two Body vertices at `ref`'s (an
    EDGE) endpoints, as their own VERTEX `SubShapeRef`s against the same
    body. Lets an edge external reference reuse v1's vertex-materialize
    machinery (`create_plane.resolve_external_vertex_position` +
    `Sketch.add_external_vertex_reference`) twice rather than inventing
    any edge-specific solver/projection path - see the roadmap doc's own
    v2 scoping (item 6): an edge materializes as two Points plus a real
    Line between them, not a new constraint type.

    Indices are 0-based, into the same per-body `TopAbs_VERTEX` map
    `_TOPABS_FOR_SUBSHAPE_TYPE`/`app.document.mesh._extract_topology_
    vertices` already use, so they line up with a client's own
    `topology_vertex_ids` directly."""
    edge_shape = resolve_subshape_from_bodies(bodies, ref)
    edge = topods.Edge(edge_shape)
    start_vertex, end_vertex = TopoDS_Vertex(), TopoDS_Vertex()
    topexp.Vertices(edge, start_vertex, end_vertex)

    vertex_map = TopTools_IndexedMapOfShape()
    topexp.MapShapes(bodies[ref.body_id], TopAbs_VERTEX, vertex_map)
    return (
        SubShapeRef(body_id=ref.body_id, shape_type=SubShapeType.VERTEX, index=vertex_map.FindIndex(start_vertex) - 1),
        SubShapeRef(body_id=ref.body_id, shape_type=SubShapeType.VERTEX, index=vertex_map.FindIndex(end_vertex) - 1),
    )


def resolve_circular_edge_arc(
    bodies: dict[str, TopoDS_Shape],
    ref: SubShapeRef,
    basis: ResolvedPlane,
    start_xy: tuple[float, float],
    end_xy: tuple[float, float],
) -> tuple[float, float, float, tuple[float, float], tuple[float, float]] | None:
    """On-device feedback ("when I offset a curved edge it creates a
    straight line"): `edge_endpoint_vertex_refs`'s own sibling for
    `app.document.router.convert_body_edge`/`create_external_edge_reference`
    - whether `ref` (an EDGE) is a circular arc lying flat in `basis`'s
    own plane, and if so, its centre/radius/endpoints as real sketch-local
    (x, y) - the OCCT-bound half of the fix, thin by design: every actual
    decision (coplanarity, CCW direction) is delegated to `app.document.
    plane_geometry`'s pure, independently-tested functions, so this is
    just "pull the right numbers out of OCCT and hand them off".

    `start_xy`/`end_xy` are the caller's *already-resolved* Point
    positions (from the exact same `edge_endpoint_vertex_refs` +
    `resolve_external_vertex_position` call the chord-Line path already
    makes) - not re-derived here - so the Arc this produces shares its
    endpoints exactly with whatever associative, pinned Points the caller
    already created from them; only the mid-parameter sample point is new
    (needed solely to resolve `resolve_ccw_arc_endpoints`'s own "which way
    does this really sweep" question, see that function's own doc
    comment - it is never itself returned or made into a Point).

    Returns `None` for anything not circular (`BRepAdaptor_Curve.GetType()
    != GeomAbs_Circle` - a Line/Bezier/BSpline edge, the overwhelming
    majority) or not coplanar with `basis` (`resolve_planar_circle`
    returning `None`) - the caller's own existing chord-Line fallback
    already exists for exactly this case, unchanged.
    """
    edge_shape = resolve_subshape_from_bodies(bodies, ref)
    edge = topods.Edge(edge_shape)
    adaptor = BRepAdaptor_Curve(edge)
    if adaptor.GetType() != GeomAbs_Circle:
        return None

    circle = adaptor.Circle()
    center_point = circle.Location()
    axis_direction = circle.Axis().Direction()
    planar = resolve_planar_circle(
        basis,
        circle_center=(center_point.X(), center_point.Y(), center_point.Z()),
        circle_axis=(axis_direction.X(), axis_direction.Y(), axis_direction.Z()),
        circle_radius=circle.Radius(),
    )
    if planar is None:
        return None
    center_x, center_y, radius = planar

    mid_parameter = (adaptor.FirstParameter() + adaptor.LastParameter()) / 2.0
    mid_point = adaptor.Value(mid_parameter)
    mid_xy = world_point_to_basis(basis, (mid_point.X(), mid_point.Y(), mid_point.Z()))

    resolved_start, resolved_end = resolve_ccw_arc_endpoints((center_x, center_y), start_xy, mid_xy, end_xy)
    return (center_x, center_y, radius, resolved_start, resolved_end)


def resolve_full_elliptical_edge(
    bodies: dict[str, TopoDS_Shape],
    ref: SubShapeRef,
    basis: ResolvedPlane,
) -> tuple[float, float, float, float, float] | None:
    """Reference-overhaul R-F: `resolve_full_circular_edge`'s sibling for a full ELLIPTICAL Body edge (an elliptical hole's rim, a cut through a cone...): (centre x, centre y, major radius,
    minor radius, major-axis angle) in `basis`'s sketch frame when the ellipse lies flat in the sketch plane, else None (not an ellipse, or not in this plane)."""
    edge = topods.Edge(resolve_subshape_from_bodies(bodies, ref))
    adaptor = BRepAdaptor_Curve(edge)
    if adaptor.GetType() != GeomAbs_Ellipse:
        return None
    ellipse = adaptor.Ellipse()
    centre = ellipse.Location()
    axis = ellipse.Axis().Direction()
    x_direction = ellipse.XAxis().Direction()
    return resolve_planar_ellipse(
        basis,
        centre=(centre.X(), centre.Y(), centre.Z()),
        axis=(axis.X(), axis.Y(), axis.Z()),
        x_direction=(x_direction.X(), x_direction.Y(), x_direction.Z()),
        major_radius=ellipse.MajorRadius(),
        minor_radius=ellipse.MinorRadius(),
    )


def resolve_full_circular_edge(
    bodies: dict[str, TopoDS_Shape],
    ref: SubShapeRef,
    basis: ResolvedPlane,
) -> tuple[float, float, float] | None:
    """On-device feedback ("offsetting the circular edge of a cylinder
    fails with a degenerate_edge error"): `resolve_circular_edge_arc`'s
    sibling for a *full* circular Body edge - one whose two topological
    endpoints are the same Body vertex (e.g. a cylinder's rim, or a
    drilled hole), which `app.document.router.convert_body_edge` used to
    reject outright as `degenerate_edge` before curve-type detection ever
    ran (see that function's own doc comment - it's not OCCT-degenerate,
    just topologically closed). Unlike `resolve_circular_edge_arc`, there
    are no two distinct endpoints to resolve a CCW sweep between - a full
    circle has no "which way does it sweep" question at all - so this
    stops at `resolve_planar_circle`'s own centre/radius result instead of
    calling `resolve_ccw_arc_endpoints`.

    Returns `None` for the same two reasons `resolve_circular_edge_arc`
    does: not circular at all (`BRepAdaptor_Curve.GetType() !=
    GeomAbs_Circle`), or circular but not coplanar with `basis`
    (`resolve_planar_circle` returning `None`) - the caller's own
    `degenerate_edge` 422 remains the fallback for either case, unchanged
    from before this fix."""
    edge_shape = resolve_subshape_from_bodies(bodies, ref)
    edge = topods.Edge(edge_shape)
    adaptor = BRepAdaptor_Curve(edge)
    if adaptor.GetType() != GeomAbs_Circle:
        return None

    circle = adaptor.Circle()
    center_point = circle.Location()
    axis_direction = circle.Axis().Direction()
    return resolve_planar_circle(
        basis,
        circle_center=(center_point.X(), center_point.Y(), center_point.Z()),
        circle_axis=(axis_direction.X(), axis_direction.Y(), axis_direction.Z()),
        circle_radius=circle.Radius(),
    )


def resolve_subshape(
    part: Part, ref: SubShapeRef, excluded_feature_ids: frozenset[str] = frozenset()
) -> TopoDS_Shape:
    """B1: resolves `ref` against `part`'s *current* recomputed bodies (via
    `compute_part_bodies`, not a cached shape from whenever `ref` was first
    captured) - re-walks the same `topexp.MapShapes` traversal used to
    capture `ref.index` in the first place, over whichever Body currently
    has that id. Works against any body_id in the Part's history, not just
    the most recently computed one, since `compute_part_bodies` already
    recomputes every Body regardless of how far upstream it sits.

    Fails closed - raises the structured `missing_reference` HTTPException
    above (see `_missing_reference`) rather than falling back to some
    "closest" sub-shape - whenever `ref.body_id` no longer exists among the
    Part's current Bodies (deleted, or hidden via `excluded_feature_ids`), or
    `ref.index` is out of range for that Body's current sub-shape count of
    `ref.shape_type` (its upstream topology changed since `ref` was
    captured). This is a deliberate product choice, not a placeholder - a
    cheap, deterministic enumeration index is cheap to ship and cheap to
    fall back from later if it proves too fragile in practice."""
    bodies = compute_part_bodies(part, excluded_feature_ids)
    return resolve_subshape_from_bodies(bodies, ref)
