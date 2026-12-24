"""Turns solids into models for the slicer: a program of its own (`python -m app.document.solid_mesher FOLDER`).

OpenCASCADE does not let any other Python run while it meshes, so doing this in the server would stop everybody's CAD work. `slicer_models`
starts it, and stops it when it takes too long or too much memory. FOLDER holds:

- `job.json`: `{"solids": ["0.brep", ...], "parts": [{"solid": 0, "matrix": [12 numbers]}, ...], "most_bytes": n, "meshes": true}`.
  Without `meshes`, only the fingerprints are worked out.
- afterwards, `part0.stl`, ... and `done.json`: `{"fingerprints": [one for each solid]}` or `{"error": "too_large" | "failed"}`
"""

import hashlib
import json
import math
import sys
from pathlib import Path

import numpy as np
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BinTools import bintools
from OCC.Core.BRep import BRep_Builder, BRep_Tool
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve, BRepAdaptor_Surface
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeSolid
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepLib import breplib
from OCC.Core.BRepMesh import BRepMesh_IncrementalMesh
from OCC.Core.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Plane, GeomAbs_Sphere, GeomAbs_Torus
from OCC.Core.GProp import GProp_GProps
from OCC.Core.StlAPI import StlAPI_Writer
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_FACE, TopAbs_SHELL, TopAbs_SOLID, TopAbs_VERTEX
from OCC.Core.TopExp import TopExp_Explorer, topexp
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Compound, TopoDS_Shape, topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.slicer.models import HEADER, TRIANGLE

FINE_MM = 0.01  # how far the mesh may be from the true shape, for a part up to 60 mm
_COARSEST_MM = 0.03  # larger parts, in proportion, up to this
_ANGLE = 0.5  # radians between neighbouring facets, which only matters on the smallest curves
_GRID_MM = 1e-4  # two solids nearer than this are the same
_KNOWN_BY_THEIR_EDGES = (GeomAbs_Plane, GeomAbs_Cylinder, GeomAbs_Cone, GeomAbs_Sphere, GeomAbs_Torus)


def deflection(size_mm: float) -> float:
    return min(max(FINE_MM * size_mm / 60, FINE_MM), _COARSEST_MM)


def _all(shape: TopoDS_Shape, kind) -> list[TopoDS_Shape]:
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, kind, found)
    return [found.FindKey(i) for i in range(1, found.Size() + 1)]


def only_solids(shape: TopoDS_Shape) -> TopoDS_Shape:
    """Without the loose surfaces an imported file may have beside its solids: they cannot be printed, and leave the mesh open.
    A closed shell is as good as a solid, and is made one."""
    out, builder = TopoDS_Compound(), BRep_Builder()
    builder.MakeCompound(out)
    for solid in _all(shape, TopAbs_SOLID):
        builder.Add(out, solid)
    shells = TopExp_Explorer(shape, TopAbs_SHELL, TopAbs_SOLID)  # those that are in no solid
    while shells.More():
        if BRep_Tool.IsClosed(shells.Current()):
            solid = BRepBuilderAPI_MakeSolid(topods.Shell(shells.Current())).Solid()
            breplib.OrientClosedSolid(solid)
            builder.Add(out, solid)
        shells.Next()
    return out


def fingerprint(shape: TopoDS_Shape) -> str:
    """The same for the same solid after a restart, or on another computer. From its corners, its edges (kind, and three places along each), its
    faces (kind, and for a free-form one some places on it), its volume, where the middle of that is, and its surface. Measured from its own lowest
    corner, so a solid that is only shifted keeps it."""
    corners = np.array([(p.X(), p.Y(), p.Z()) for p in (BRep_Tool.Pnt(topods.Vertex(v)) for v in _all(shape, TopAbs_VERTEX))]).reshape(-1, 3)
    marks: list[tuple[int, list]] = []  # a kind, and points
    for edge in _all(shape, TopAbs_EDGE):
        edge = topods.Edge(edge)
        if not BRep_Tool.Degenerated(edge):
            curve = BRepAdaptor_Curve(edge)
            start, end = curve.FirstParameter(), curve.LastParameter()
            marks.append((int(curve.GetType()), [curve.Value(start + (end - start) * part) for part in (0.25, 0.5, 0.75)]))
    for face in _all(shape, TopAbs_FACE):
        surface = BRepAdaptor_Surface(topods.Face(face))
        places = []
        if surface.GetType() not in _KNOWN_BY_THEIR_EDGES:
            u, v = surface.FirstUParameter(), surface.FirstVParameter()
            du, dv = surface.LastUParameter() - u, surface.LastVParameter() - v
            places = [surface.Value(u + du * i, v + dv * j) for i in (0.25, 0.5, 0.75) for j in (0.25, 0.5, 0.75)]
        marks.append((100 + int(surface.GetType()), places))
    points = [np.array([(p.X(), p.Y(), p.Z()) for p in places]).reshape(-1, 3) for _, places in marks]
    low = np.concatenate([corners, *points]).min(0) if len(corners) or len(marks) else np.zeros(3)

    def whole(values) -> np.ndarray:
        # A number of ours is seldom exactly this far between two steps, so noise in its last digits does not change the step.
        return np.floor(np.asarray(values) / _GRID_MM + 0.5371).astype(np.int64)

    volume, surface = GProp_GProps(), GProp_GProps()
    brepgprop.VolumeProperties(shape, volume)
    brepgprop.SurfaceProperties(shape, surface)
    middle = volume.CentreOfMass()
    about = [
        1,  # changes when this function does
        sorted(whole(corners - low).tolist()),
        sorted([kind, *sorted(whole(at - low).tolist())] for (kind, _), at in zip(marks, points)),  # an edge may run either way
        whole((np.array([middle.X(), middle.Y(), middle.Z()]) - low) / 10).tolist(),  # to a thousandth: it is worked out by adding up
        *(math.floor(math.log(max(abs(g.Mass()), 1e-9)) * 1e5 + 0.5371) for g in (volume, surface)),  # to a hundred thousandth
    ]
    return hashlib.sha256(json.dumps(about).encode()).hexdigest()[:32]


class TooMuch(Exception):
    """More triangles than are allowed together."""


def bytes_of(triangles: int) -> int:
    return HEADER + triangles * TRIANGLE.itemsize


def mesh(shape: TopoDS_Shape, file: Path, most_bytes: float = math.inf) -> np.ndarray:
    """The corners (n, 3, 3) of the solid's triangles, in its own place."""
    box = Bnd_Box()
    brepbndlib.Add(shape, box)
    x0, y0, z0, x1, y1, z1 = box.Get()
    BRepMesh_IncrementalMesh(shape, deflection(max(x1 - x0, y1 - y0, z1 - z0)), False, _ANGLE, True)
    pieces = [BRep_Tool.Triangulation(topods.Face(face), TopLoc_Location()) for face in _all(shape, TopAbs_FACE)]
    if bytes_of(sum(piece.NbTriangles() for piece in pieces if piece)) > most_bytes:
        raise TooMuch
    writer = StlAPI_Writer()
    writer.SetASCIIMode(False)
    if not writer.Write(shape, str(file)):
        raise ValueError("no triangles")
    data = np.fromfile(file, TRIANGLE, offset=HEADER)
    file.unlink()
    return data["v"].astype(float)


def write_placed(corners: np.ndarray, matrix: list[float], file: Path) -> None:
    m = np.array(matrix, float).reshape(3, 4)
    data = np.zeros(len(corners), TRIANGLE)
    for k in range(3):  # written out, so that a corner shared by many triangles comes out the same in each to the last bit
        data["v"][..., k] = corners[..., 0] * m[k, 0] + corners[..., 1] * m[k, 1] + corners[..., 2] * m[k, 2] + m[k, 3]
    with open(file, "wb") as out:
        out.write(bytes(80) + len(data).to_bytes(4, "little"))
        data.tofile(out)


def work(folder: Path) -> dict:
    job = json.loads((folder / "job.json").read_text())
    fingerprints, size = [], 0
    for number, name in enumerate(job["solids"]):
        shape = TopoDS_Shape()
        if not bintools.Read(shape, str(folder / name)) or shape.IsNull():
            return {"error": "failed"}
        shape = only_solids(shape)
        fingerprints.append(fingerprint(shape))
        if not job["meshes"]:
            continue
        try:
            corners = mesh(shape, folder / "own.stl", job["most_bytes"])
        except TooMuch:
            return {"error": "too_large"}
        for i, part in enumerate(job["parts"]):
            if part["solid"] == number:
                size += bytes_of(len(corners))
                if size > job["most_bytes"]:
                    return {"error": "too_large"}
                write_placed(corners, part["matrix"], folder / f"part{i}.stl")
    return {"fingerprints": fingerprints}


if __name__ == "__main__":
    here = Path(sys.argv[1])
    try:
        answer = work(here)
    except Exception:  # noqa: BLE001 - whatever OpenCASCADE raises, the server says that it did not work
        answer = {"error": "failed"}
    (here / "done.json").write_text(json.dumps(answer))
