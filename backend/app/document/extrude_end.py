"""Where an Extrude stops when it is not a typed distance (docs/extrude-scope.md 3.2): `far_distance` for through all, `trim_to_face` for
up to a face. Pure geometry: `extrude.py` finds the bodies, the face and the cross-section, and turns an `UpToFaceMisses` into the 422.

Up to a face: the cross-section is pushed much too far, that prism is split by the face, and the piece standing on the cross-section is
kept. The face is used as it is first; then a longer one on the same surface, for a profile that is wider than the face.

What is kept must be exactly the material between the cross-section and the **first** place the face is met, everywhere. That is
checked, not assumed (`_kept_piece`): it stands on the whole cross-section, it does not reach the far end, and nothing on it faces back.
A face that folds back over itself, one that covers only part of the profile, and a longer surface that is met somewhere else than the
face the user picked are all refused, never guessed."""

import math
from collections.abc import Iterator

from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Splitter
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Copy, BRepBuilderAPI_MakeFace
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepLProp import BRepLProp_SLProps
from OCC.Core.BRepMesh import BRepMesh_IncrementalMesh
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCC.Core.BRepTools import breptools
from OCC.Core.BRepTopAdaptor import BRepTopAdaptor_FClass2d
from OCC.Core.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Plane, GeomAbs_Sphere, GeomAbs_Torus
from OCC.Core.gp import gp_Dir, gp_Lin, gp_Pln, gp_Pnt, gp_Pnt2d, gp_Vec
from OCC.Core.IntCurvesFace import IntCurvesFace_ShapeIntersector
from OCC.Core.TopAbs import TopAbs_FACE, TopAbs_FORWARD, TopAbs_IN, TopAbs_REVERSED, TopAbs_SOLID
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Face, TopoDS_Shape, topods
from OCC.Core.TopTools import TopTools_ListOfShape

_MARGIN = 10.0
# Two places along the travel nearer than this are the same place.
_SAME_PLACE = 1e-4
# How far past "along the walls" an end face may lean back before it counts as folding over itself (sine of the angle).
_LEANS_BACK = 1e-3
_MAX_RAYS = 60
_NORMALS_PER_SIDE = 16
# How far a cross-section may go to a carried-on curved surface, in sizes of the two and the way between them: a slant of 89 degrees.
_LONGEST_WAY = 60


class UpToFaceMisses(Exception):
    """The face is not met by the whole profile on its way, or what it leaves is not one good solid."""


def _corners(shape: TopoDS_Shape) -> list[gp_Pnt]:
    box = Bnd_Box()
    brepbndlib.Add(shape, box)
    low, high = box.CornerMin(), box.CornerMax()
    return [gp_Pnt(x, y, z) for x in (low.X(), high.X()) for y in (low.Y(), high.Y()) for z in (low.Z(), high.Z())]


def _size(shape: TopoDS_Shape) -> float:
    corners = _corners(shape)
    return corners[0].Distance(corners[-1])


def far_distance(bodies: list[TopoDS_Shape], origin: gp_Pnt, normal: gp_Dir, travel: gp_Dir) -> float:
    """How far something lying in the plane (`origin`, `normal`) must go along `travel` to be past every one of `bodies`, wherever in the
    plane it starts, plus a margin. At least the margin, also when the bodies are all behind it."""
    lean = travel.Dot(normal)
    reach = max((gp_Vec(origin, corner).Dot(gp_Vec(normal)) / lean for body in bodies for corner in _corners(body)), default=0.0)
    return max(reach, 0.0) + _MARGIN + 0.1 * max((_size(body) for body in bodies), default=0.0)


def _faces(shape: TopoDS_Shape) -> list[TopoDS_Face]:
    explorer = TopExp_Explorer(shape, TopAbs_FACE)
    found = []
    while explorer.More():
        found.append(topods.Face(explorer.Current()))
        explorer.Next()
    return found


def _longer_faces(face: TopoDS_Face, reach: float) -> Iterator[tuple[TopoDS_Face, bool]]:
    """The face's own surface, carried on: a plane every way; a cylinder or cone first along its length only, so that it stays the side
    that was picked, then all the way round; a sphere or torus whole. Any other surface has no natural way to go on. With each: whether
    it also has sides that were not picked, so that it may only be used when the picked face itself is met somewhere."""
    surface = BRepAdaptor_Surface(face)
    kind = surface.GetType()
    around = (surface.FirstUParameter(), surface.LastUParameter())
    turn = (0.0, 2 * math.pi)
    if kind == GeomAbs_Plane:
        plane = gp_Pln(_on_plane(surface.Plane(), _middle(face)), surface.Plane().Axis().Direction())
        yield BRepBuilderAPI_MakeFace(plane, -reach, reach, -reach, reach).Face(), False
    elif kind == GeomAbs_Cylinder:
        along = (surface.FirstVParameter() - reach, surface.LastVParameter() + reach)
        for span in (around, turn):
            yield BRepBuilderAPI_MakeFace(surface.Cylinder(), *span, *along).Face(), span is turn
    elif kind == GeomAbs_Cone:
        cone = surface.Cone()
        tip = -cone.RefRadius() / math.sin(cone.SemiAngle())
        low, high = surface.FirstVParameter() - reach, surface.LastVParameter() + reach
        # The side of the tip the face is on: past the tip the surface is another cone.
        along = (max(low, tip), high) if surface.LastVParameter() > tip + _SAME_PLACE else (low, tip)
        for span in (around, turn):
            yield BRepBuilderAPI_MakeFace(cone, *span, *along).Face(), span is turn
    elif kind == GeomAbs_Sphere:
        yield BRepBuilderAPI_MakeFace(surface.Sphere(), *turn, -math.pi / 2, math.pi / 2).Face(), True
    elif kind == GeomAbs_Torus:
        yield BRepBuilderAPI_MakeFace(surface.Torus(), *turn, *turn).Face(), True


def _middle(face: TopoDS_Face) -> gp_Pnt:
    corners = _corners(face)
    low, high = corners[0], corners[-1]
    return gp_Pnt((low.X() + high.X()) / 2, (low.Y() + high.Y()) / 2, (low.Z() + high.Z()) / 2)


def _on_plane(plane: gp_Pln, point: gp_Pnt) -> gp_Pnt:
    """The place on `plane` straight above or below `point`: the middle of a tilted face's box need not lie on the face's plane."""
    normal = gp_Vec(plane.Axis().Direction())
    return point.Translated(normal.Multiplied(-gp_Vec(plane.Location(), point).Dot(normal)))


def _way_to_plane(section: TopoDS_Face, travel: gp_Dir, plane: gp_Pln) -> float:
    """How far the whole cross-section must go to be past `plane`: far, when it runs along it at a small angle. 0 when it never is."""
    normal = gp_Vec(plane.Axis().Direction())
    lean = gp_Vec(travel).Dot(normal)
    if abs(lean) < _LEANS_BACK:
        return 0.0
    furthest = max(gp_Vec(corner, plane.Location()).Dot(normal) / lean for corner in _corners(section))
    return furthest + _size(section) + _MARGIN if furthest > 0 else 0.0


def _points_in(section: TopoDS_Face) -> list[gp_Pnt]:
    """Points spread over a flat cross-section: a few in each of its triangles, so that a thin wall gets them all along."""
    copy = topods.Face(BRepBuilderAPI_Copy(section).Shape())
    BRepMesh_IncrementalMesh(copy, max(_size(copy) * 1e-3, 1e-3), False, 0.2)
    location = TopLoc_Location()
    mesh = BRep_Tool.Triangulation(copy, location)
    if mesh is None:
        raise UpToFaceMisses
    points = []
    for index in range(1, mesh.NbTriangles() + 1):
        corners = [mesh.Node(node).Transformed(location.Transformation()).XYZ() for node in mesh.Triangle(index).Get()]
        for weights in ((0.34, 0.33, 0.33), (0.9, 0.05, 0.05), (0.05, 0.9, 0.05), (0.05, 0.05, 0.9)):
            total = [sum(w * c.Coord(axis) for w, c in zip(weights, corners)) for axis in (1, 2, 3)]
            points.append(gp_Pnt(*total))
    step = max(1, math.ceil(len(points) / _MAX_RAYS))
    return points[::step]


def _first_hits(face: TopoDS_Face, points: list[gp_Pnt], travel: gp_Dir, length: float) -> list[float | None]:
    """For each point, how far along `travel` it first meets `face`. Only for a cylinder, cone, sphere or torus: on a spline surface that
    crosses itself the kernel's intersector was seen to run without end."""
    intersector = IntCurvesFace_ShapeIntersector()
    intersector.Load(face, 1e-7)
    found = []
    for point in points:
        intersector.Perform(gp_Lin(point, travel), _SAME_PLACE, length)
        count = intersector.NbPnt() if intersector.IsDone() else 0
        found.append(min((intersector.WParameter(i) for i in range(1, count + 1)), default=None))
    return found


def _is_met_where_picked(
    longer: TopoDS_Face, picked: TopoDS_Face, section: TopoDS_Face, travel: gp_Dir, length: float
) -> bool:
    """A surface carried on all the way round may be met before the face that was picked (the near side of a hole whose far side was).
    True when the picked face is met somewhere, and nowhere behind the longer one."""
    points = _points_in(section)
    own = _first_hits(picked, points, travel, length)
    every = _first_hits(longer, points, travel, length)
    pairs = [(mine, first) for mine, first in zip(own, every) if mine is not None]
    return bool(pairs) and all(first is not None and abs(mine - first) < 10 * _SAME_PLACE for mine, first in pairs)


def _folds_back(faces: list[TopoDS_Face], travel: gp_Dir) -> bool:
    """True when some part of `faces`, a solid's without those it stands on, faces back along the travel."""
    backwards = gp_Vec(travel).Reversed()
    for face in faces:
        surface = BRepAdaptor_Surface(face)
        if surface.GetType() == GeomAbs_Plane:
            spots = [(surface.FirstUParameter(), surface.FirstVParameter())]
        else:
            u0, u1, v0, v1 = breptools.UVBounds(face)
            inside = BRepTopAdaptor_FClass2d(face, 1e-7)
            shares = [(i + 0.5) / _NORMALS_PER_SIDE for i in range(_NORMALS_PER_SIDE)]
            spots = [(u0 + s * (u1 - u0), v0 + t * (v1 - v0)) for s in shares for t in shares]
            spots = [spot for spot in spots if inside.Perform(gp_Pnt2d(*spot)) == TopAbs_IN]
        for u, v in spots:
            properties = BRepLProp_SLProps(surface, u, v, 1, 1e-9)
            if not properties.IsNormalDefined():
                continue
            normal = gp_Vec(properties.Normal())
            if face.Orientation() == TopAbs_REVERSED:
                normal.Reverse()
            if normal.Dot(backwards) > _LEANS_BACK:
                return True
    return False


def _kept_piece(section: TopoDS_Face, travel: gp_Dir, length: float, tool: TopoDS_Face) -> TopoDS_Shape | None:
    """The one piece that stands on the whole cross-section and ends at `tool`; None when there is no such piece."""
    prism = BRepPrimAPI_MakePrism(section, gp_Vec(travel).Multiplied(length))
    whole, near, far = prism.Shape(), prism.FirstShape(), prism.LastShape()
    splitter = BRepAlgoAPI_Splitter()
    arguments, tools = TopTools_ListOfShape(), TopTools_ListOfShape()
    arguments.Append(whole)
    tools.Append(tool)
    splitter.SetArguments(arguments)
    splitter.SetTools(tools)
    splitter.SetNonDestructive(True)
    try:
        splitter.Build()
    except RuntimeError:
        return None
    if not splitter.IsDone():
        return None

    def images(face: TopoDS_Shape) -> list[TopoDS_Shape]:
        return list(splitter.Modified(face)) or [face]

    near_faces, far_faces = images(near), images(far)
    explorer = TopExp_Explorer(splitter.Shape(), TopAbs_SOLID)
    standing = []
    while explorer.More():
        faces = _faces(explorer.Current())
        if any(face.IsSame(other) for face in faces for other in near_faces):
            standing.append((explorer.Current(), faces))
        explorer.Next()
    if len(standing) != 1:
        return None
    solid, faces = standing[0]
    if any(face.IsSame(other) for face in faces for other in far_faces):
        return None
    if any(face.Orientation() not in (TopAbs_FORWARD, TopAbs_REVERSED) for face in faces):
        return None  # the tool ends inside the piece
    others = [face for face in faces if not any(face.IsSame(near_face) for near_face in near_faces)]
    if not BRepCheck_Analyzer(solid).IsValid() or _folds_back(others, travel):
        return None
    return solid


def trim_to_face(section: TopoDS_Face, travel: gp_Dir, target: TopoDS_Face) -> TopoDS_Shape:
    """The solid from the flat cross-section `section` (already where the Extrude starts) along `travel` to `target`."""
    size = _size(section) + _size(target) + _middle(section).Distance(_middle(target)) + _MARGIN
    # Nothing on the face itself is farther than this. A surface that is carried on can be met much later, along a shallow direction.
    solid = _kept_piece(section, travel, 4 * size, target)
    if solid is not None:
        return solid
    surface = BRepAdaptor_Surface(target)
    length = _way_to_plane(section, travel, surface.Plane()) if surface.GetType() == GeomAbs_Plane else _LONGEST_WAY * size
    if length <= 0:
        raise UpToFaceMisses
    for longer, has_other_sides in _longer_faces(target, 2 * (size + length)):
        if has_other_sides and not _is_met_where_picked(longer, target, section, travel, length):
            continue
        solid = _kept_piece(section, travel, length, longer)
        if solid is not None:
            return solid
    raise UpToFaceMisses
