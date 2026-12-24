"""Closed thin rings of curved profiles (thin_profile.ring_for_closed_wire), docs/extrude-scope.md 3.3."""
from common import *
import app.document.thin_profile as T
from app.document.models import ThicknessDirection as D
from OCC.Core.gp import gp_Circ,gp_Elips
from OCC.Core.Geom import Geom_BezierCurve
def bez(*p):
    a=TColgp_Array1OfPnt(1,4)
    for i,q in enumerate(p): a.SetValue(i+1,P(*q))
    return BRepBuilderAPI_MakeEdge(Geom_BezierCurve(a)).Edge()
ax=gp_Ax2(P(0,0),gp_Dir(0,0,1))
W={'circle r10':wire(BRepBuilderAPI_MakeEdge(gp_Circ(ax,10)).Edge()),'ellipse 12x8':wire(BRepBuilderAPI_MakeEdge(gp_Elips(ax,12,8)).Edge()),
'closed spline':wire(bez((10,0),(10,6),(6,10),(0,10)),bez((0,10),(-8,10),(-10,5),(-10,0)),bez((-10,0),(-10,-6),(-5,-9),(0,-9)),bez((0,-9),(6,-9),(10,-6),(10,0))),
'D: line + spline':wire(seg((0,0),(20,0)),bez((20,0),(18,10),(4,12),(0,0)))}
for n,w in W.items():
    for d in D:
        try: f=T.ring_for_closed_wire(w,2,d); s=prism(f,(0,0,10)); r=f'area/(length*t)={abs(area(f))/(2*length(w)):.3f} valid={valid(f)} no_overlap={selfok(s)}'
        except Exception as e: r=getattr(e,'reason',repr(e)[:80])
        print(f'{n:18s} {d.value:10s} {r}')
