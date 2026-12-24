"""Small STEP, IGES and `.didsa` files, made with OpenCASCADE and the backend itself, for the tests of files for the slicer."""

from pathlib import Path

from OCC.Core.BRep import BRep_Builder
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeFace, BRepBuilderAPI_Transform
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakeCylinder
from OCC.Core.gp import gp_Ax1, gp_Dir, gp_Pln, gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.IGESControl import IGESControl_Writer
from OCC.Core.Interface import Interface_Static
from OCC.Core.STEPControl import STEPControl_AsIs, STEPControl_Writer
from OCC.Core.TopoDS import TopoDS_Compound


def box(x: float, y: float, z: float, at: tuple = (0, 0, 0)):
    return BRepPrimAPI_MakeBox(gp_Pnt(*at), x, y, z).Shape()


def cylinder(radius: float, height: float):
    return BRepPrimAPI_MakeCylinder(radius, height).Shape()


def sheet(size: float = 10):
    return BRepBuilderAPI_MakeFace(gp_Pln(), 0, size, 0, size).Face()


def together(*shapes):
    out, builder = TopoDS_Compound(), BRep_Builder()
    builder.MakeCompound(out)
    for shape in shapes:
        builder.Add(out, shape)
    return out


def loose_faces(shape):
    """Its faces, each with edges of its own: not joined to each other."""
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Copy
    from OCC.Core.TopAbs import TopAbs_FACE
    from OCC.Core.TopExp import TopExp_Explorer

    faces, walk = [], TopExp_Explorer(shape, TopAbs_FACE)
    while walk.More():
        faces.append(BRepBuilderAPI_Copy(walk.Current()).Shape())
        walk.Next()
    return together(*faces)


def placed(shape, move: tuple = (0, 0, 0), degrees: float = 0, copy: bool = False):
    turn, shift = gp_Trsf(), gp_Trsf()
    turn.SetRotation(gp_Ax1(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), degrees * 3.141592653589793 / 180)
    shift.SetTranslation(gp_Vec(*move))
    return BRepBuilderAPI_Transform(shape, shift.Multiplied(turn), copy).Shape()


def step(folder: Path, *shapes, unit: str = "MM") -> bytes:
    """[shapes] are in millimetres, whatever [unit] the file is written in ("MM", "INCH", "M")."""
    path = folder / "made.step"
    writer = STEPControl_Writer()
    Interface_Static.SetCVal("write.step.unit", unit)
    try:
        for shape in shapes:
            writer.Transfer(shape, STEPControl_AsIs)
        writer.Write(str(path))
    finally:
        Interface_Static.SetCVal("write.step.unit", "MM")
    return path.read_bytes()


def iges(folder: Path, *shapes, unit: str = "MM", solids: bool = True) -> bytes:
    path = folder / "made.igs"
    writer = IGESControl_Writer(unit, 1 if solids else 0)
    for shape in shapes:
        writer.AddShape(shape)
    writer.ComputeModel()
    writer.Write(str(path))
    return path.read_bytes()


def step_assembly(folder: Path, parts: list) -> bytes:
    """A product for each name in [parts], `(name, shape, [gp_Trsf, ...])`, placed in one assembly."""
    from OCC.Core.STEPCAFControl import STEPCAFControl_Writer
    from OCC.Core.TCollection import TCollection_ExtendedString
    from OCC.Core.TDataStd import TDataStd_Name
    from OCC.Core.TDocStd import TDocStd_Document
    from OCC.Core.TopLoc import TopLoc_Location
    from OCC.Core.XCAFDoc import XCAFDoc_DocumentTool

    doc = TDocStd_Document("test")
    tool = XCAFDoc_DocumentTool.ShapeTool(doc.Main())
    root = tool.NewShape()
    TDataStd_Name.Set(root, TCollection_ExtendedString("Machine"))
    for name, shape, places in parts:
        label = tool.AddShape(shape, False)
        TDataStd_Name.Set(label, TCollection_ExtendedString(name))
        for place in places:
            tool.AddComponent(root, label, TopLoc_Location(place))
    tool.UpdateAssemblies()
    path = folder / "assembly.step"
    writer = STEPCAFControl_Writer()
    writer.SetNameMode(True)
    writer.Transfer(doc)
    writer.Write(str(path))
    return path.read_bytes()


def moved(x: float, y: float, z: float, degrees: float = 0) -> gp_Trsf:
    turn, shift = gp_Trsf(), gp_Trsf()
    turn.SetRotation(gp_Ax1(gp_Pnt(0, 0, 0), gp_Dir(0, 0, 1)), degrees * 3.141592653589793 / 180)
    shift.SetTranslation(gp_Vec(x, y, z))
    return shift.Multiplied(turn)
