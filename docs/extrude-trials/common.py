"""Shared helpers of the trials in docs/extrude-scope.md section 3. Not product code, not collected by pytest."""
import math, pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / 'backend'))
from OCC.Core.gp import *
from OCC.Core.BRepBuilderAPI import *
from OCC.Core.BRepPrimAPI import *
from OCC.Core.BRepAlgoAPI import *
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopAbs import *
from OCC.Core.TopoDS import topods
from OCC.Core.GC import GC_MakeArcOfCircle
from OCC.Core.GeomAPI import GeomAPI_PointsToBSpline,GeomAPI_PointsToBSplineSurface
from OCC.Core.TColgp import *
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.TopTools import TopTools_ListOfShape
def P(x,y,z=0): return gp_Pnt(x,y,z)
def vol(s):
    g=GProp_GProps(); brepgprop.VolumeProperties(s,g); return g.Mass()
def area(s):
    g=GProp_GProps(); brepgprop.SurfaceProperties(s,g); return g.Mass()
def length(s):
    g=GProp_GProps(); brepgprop.LinearProperties(s,g); return g.Mass()
def subs(s,k):
    e=TopExp_Explorer(s,k); r=[]
    while e.More(): r.append(e.Current()); e.Next()
    return r
def valid(s): return BRepCheck_Analyzer(s).IsValid()
def selfok(s): return BRepAlgoAPI_Check(s,False,True).IsValid()
def bbox(s):
    b=Bnd_Box(); brepbndlib.AddOptimal(s,b,False,False); return [round(v,3) for v in b.Get()]
def seg(a,b): return BRepBuilderAPI_MakeEdge(P(*a),P(*b)).Edge()
def arc(a,m,b): return BRepBuilderAPI_MakeEdge(GC_MakeArcOfCircle(P(*a),P(*m),P(*b)).Value()).Edge()
def spl(pts):
    a=TColgp_Array1OfPnt(1,len(pts))
    for i,p in enumerate(pts): a.SetValue(i+1,P(*p))
    return BRepBuilderAPI_MakeEdge(GeomAPI_PointsToBSpline(a).Curve()).Edge()
def wire(*es):
    m=BRepBuilderAPI_MakeWire()
    for e in es: m.Add(e)
    return m.Wire()
def poly(*pts): return wire(*[seg(a,b) for a,b in zip(pts,pts[1:])])
def face(w): return BRepBuilderAPI_MakeFace(w,True).Face()
def prism(s,v): return BRepPrimAPI_MakePrism(s,gp_Vec(*v)).Shape()
