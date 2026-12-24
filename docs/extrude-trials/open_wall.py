"""Open walls: the 2D offset of thin_profile.py against thickening a short wall and taking its flat base (docs/extrude-scope.md 3.1)."""
from common import *
import app.document.thin_profile as T
from app.document.shell_ops import thicken_shell_to_solid
from OCC.Core.ShapeUpgrade import ShapeUpgrade_UnifySameDomain
pl=gp_Pln(P(0,0),gp_Dir(0,0,1))
def cen(s):
    g=GProp_GProps(); brepgprop.LinearProperties(s,g); return g.CentreOfMass()
def wall(w,t,mode):
    o=lambda a:T._offset_wires(w,a,True,pl)
    if mode=='both': A,B=o(t/2),o(-t/2)
    else: A,B=[w],o(t if mode=='1' else -t)
    if len(A)!=1 or len(B)!=1: return f'offset gave {len(A)},{len(B)} wires'
    return face(T._closing_wire(A[0],B[0]))
C={
'line':(poly((0,0),(20,0)),2),'line rev':(poly((20,0),(0,0)),2),
'L':(poly((0,0),(20,0),(20,10)),2),'L rev':(poly((20,10),(20,0),(0,0)),2),
'U':(poly((0,20),(0,0),(15,0),(15,20)),2),
'U thick>half':(poly((0,20),(0,0),(6,0),(6,20)),4),
'Z':(poly((0,0),(10,0),(10,10),(20,10)),2),
'acute 15deg':(poly((0,0),(20,0),(20-20*math.cos(math.radians(15)),20*math.sin(math.radians(15)))),1),
'arc r10':(wire(arc((-10,0),(0,10),(10,0))),2),
'arc r3 t5':(wire(arc((-3,0),(0,3),(3,0))),5),
'line-arc-line tangent':(wire(seg((0,0),(10,0)),arc((10,0),(10+5*math.sin(.785),5-5*math.cos(.785)),(15,5)),seg((15,5),(15,15))),2),
'fillet r1 t2':(wire(seg((0,0),(10,0)),arc((10,0),(10+math.sin(.785398),1-math.cos(.785398)),(11,1)),seg((11,1),(11,15))),2),
'line-arc kink':(wire(seg((0,0),(10,0)),arc((10,0),(15,5),(20,0))),1),
'spline gentle':(wire(spl([(0,0),(10,4),(20,0),(30,-4),(40,0)])),2),
'spline tight':(wire(spl([(0,0),(4,6),(5,7),(6,6),(10,0)])),3),
'line+spline':(wire(seg((-10,0),(0,0)),spl([(0,0),(10,4),(20,0)])),2),
'C gap1 t3':(poly((10,4.5),(10,0),(0,0),(0,10),(10,10),(10,5.5)),3),
'hairpin gap 3':(poly((0,0),(20,0),(20,3),(0,3)),2),
'closed-ish spiral':(poly((0,0),(20,0),(20,20),(3,20),(3,4),(16,4)),2),
}
def section(w,t):
    s=thicken_shell_to_solid(prism(w,(0,0,max(1.0,abs(t)))),t)
    fs=[f for f in subs(s,TopAbs_FACE) if abs(bbox(f)[2])<1e-5 and abs(bbox(f)[5])<1e-5]
    if not fs: raise ValueError('no base')
    r=fs[0]
    for g in fs[1:]: r=BRepAlgoAPI_Fuse(r,g).Shape()
    u=ShapeUpgrade_UnifySameDomain(r,True,True,False); u.Build(); q=subs(u.Shape(),TopAbs_FACE)
    if len(q)!=1: raise ValueError(f'{len(q)} base faces')
    return topods.Face(q[0])
def report(f,L,t,w):
    g=GProp_GProps(); brepgprop.SurfaceProperties(f,g); c=g.CentreOfMass(); m=cen(w); s=prism(f,(0,0,10))
    return f'area/(length*t)={abs(area(f))/(L*t):.3f} valid={valid(f)} no_overlap={selfok(s)} moved=({c.X()-m.X():+.2f},{c.Y()-m.Y():+.2f})'
if __name__=='__main__':
    for n,(w,t) in C.items():
        print(f'{n} (t={t})')
        for sign in (1,-1):
            for name,make in (('2D offset',lambda:wall(w,t,'1' if sign>0 else '2')),('short wall',lambda:section(w,sign*t))):
                try: f=make(); r=f if isinstance(f,str) else report(f,length(w),t,w)
                except Exception as e: r=repr(e)[:80]
                print(f'   {sign:+d} {name:10s} {r}')
