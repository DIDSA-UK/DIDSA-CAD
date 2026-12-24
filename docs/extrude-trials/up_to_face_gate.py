"""The gate of brief B (docs/extrude-scope.md 3.2): runs the product's own `trim_to_face` on harder cases, and checks each solid against
an independent sum: the distance to the first place the face is met, over a fine grid of the cross-section."""
import tempfile, time
from common import *
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRepClass import BRepClass_FaceClassifier
from OCC.Core.BRepFilletAPI import BRepFilletAPI_MakeFillet
from OCC.Core.BRepOffsetAPI import BRepOffsetAPI_ThruSections, BRepOffsetAPI_MakePipe
from OCC.Core.Geom import Geom_OffsetSurface
from OCC.Core.GeomAbs import *
from OCC.Core.IntCurvesFace import IntCurvesFace_ShapeIntersector
from OCC.Core.STEPControl import STEPControl_Reader, STEPControl_Writer, STEPControl_AsIs
from OCC.Core.TopAbs import TopAbs_IN
from OCC.Extend.TopologyUtils import TopologyExplorer
from app.document.extrude_end import UpToFaceMisses, trim_to_face, _size

def rect(x0,x1,y0,y1,z=0):
    c=[(x0,y0,z),(x1,y0,z),(x1,y1,z),(x0,y1,z)]; return face(wire(*[seg(a,b) for a,b in zip(c,c[1:]+c[:1])]))
def faces(s): return [topods.Face(f) for f in subs(s,TopAbs_FACE)]
def kind(s,t): return [f for f in faces(s) if BRepAdaptor_Surface(f).GetType()==t]
def by_z(fs,top): return sorted(fs,key=lambda f:(lambda b:b[2]+b[5])(bbox(f)))[-1 if top else 0]
def summed(section,d,tool,n=50):
    """Volume by first hits of `tool`; None when more than 0.5% of the cross-section meets nothing."""
    b=bbox(section); it=IntCurvesFace_ShapeIntersector(); it.Load(tool,1e-7); total=missed=count=0
    for i in range(n):
        for j in range(n):
            q=P(b[0]+(i+.5)/n*(b[3]-b[0]),b[1]+(j+.5)/n*(b[4]-b[1]),(b[2]+b[5])/2)
            if BRepClass_FaceClassifier(section,q,1e-7).State()!=TopAbs_IN: continue
            count+=1; it.Perform(gp_Lin(q,gp_Dir(*d)),1e-6,1e4)
            t=[it.WParameter(k) for k in range(1,it.NbPnt()+1)]
            if t: total+=min(t)
            else: missed+=1
    dz=gp_Dir(*d).Z()
    return None if missed>0.005*count else abs(total*area(section)/count*dz)
def step(s):
    path=tempfile.mktemp('.step'); w=STEPControl_Writer(); w.Transfer(s,STEPControl_AsIs); w.Write(path)
    r=STEPControl_Reader(); r.ReadFile(path); r.TransferRoots(); return r.OneShape()
def nurbs(s): return BRepBuilderAPI_NurbsConvert(s,True).Shape()

# The seam lies at the side (+y), so that the upper and lower halves are one face each.
SEAM=gp_Dir(0,1,0)
up=(0,0,1)
box=BRepPrimAPI_MakeBox(P(-50,-50,20),P(50,50,80)).Shape()
cyl=BRepPrimAPI_MakeCylinder(gp_Ax2(P(-60,0,50),gp_Dir(1,0,0),SEAM),15,120).Shape()
holed=BRepAlgoAPI_Cut(box,cyl).Shape()
# The hole made as two halves, so that its wall is two faces.
low=BRepAlgoAPI_Common(cyl,BRepPrimAPI_MakeBox(P(-60,-20,30),P(60,20,50)).Shape()).Shape()
high=BRepAlgoAPI_Common(cyl,BRepPrimAPI_MakeBox(P(-60,-20,50),P(60,20,70)).Shape()).Shape()
split=BRepAlgoAPI_Cut(BRepAlgoAPI_Cut(box,low).Shape(),high).Shape()
groove=BRepAlgoAPI_Cut(BRepPrimAPI_MakeBox(P(-50,-50,20),P(50,50,50)).Shape(),cyl).Shape()   # open at the top, near half only
arch=BRepAlgoAPI_Cut(BRepPrimAPI_MakeBox(P(-50,-50,50),P(50,50,80)).Shape(),cyl).Shape()     # open at the bottom, far half only
bx=BRepPrimAPI_MakeBox(P(-20,-20,20),P(20,20,40)).Shape()
def fillet(which,r=8):
    m=BRepFilletAPI_MakeFillet(bx); e=[topods.Edge(x) for x in subs(bx,TopAbs_EDGE)]
    m.Add(r,[x for x in e if all(abs(a-b)<1e-3 for a,b in zip(bbox(x),which))][0]); return kind(m.Shape(),GeomAbs_Cylinder)[0]
top_fillet=fillet((-20,20,40,20,20,40)); low_fillet=fillet((-20,20,20,20,20,20))
def ring(x,ry,z): return wire(*[seg(a,b) for a,b in zip([(x,-ry,z-8),(x,ry,z-8),(x,ry,z+8),(x,-ry,z+8)],[(x,ry,z-8),(x,ry,z+8),(x,-ry,z+8),(x,-ry,z-8)])])
loft=BRepOffsetAPI_ThruSections(True,False)
for x,r,z in((-30,10,45),(0,18,52),(30,12,44)): loft.AddWire(ring(x,r,z))
loft.Build(); loft_low=by_z([f for f in faces(loft.Shape()) if bbox(f)[3]-bbox(f)[0]>50],False)
circ=wire(BRepBuilderAPI_MakeEdge(gp_Circ(gp_Ax2(P(-30,0,45),gp_Dir(1,0,0)),12)).Edge())
swept=max(faces(BRepOffsetAPI_MakePipe(wire(spl([(-30,0,45),(-10,0,49),(10,0,44),(30,0,47)])),circ).Shape()),key=area)
A=TColgp_Array2OfPnt(1,5,1,5); FOLD=TColgp_Array2OfPnt(1,5,1,5)
for i in range(5):
    for j in range(5):
        A.SetValue(i+1,j+1,P(-12+6*i,-12+6*j,30+2*math.sin(i)+2*math.cos(j)))
        FOLD.SetValue(i+1,j+1,P([-15,15,-15,15,-15][i],-12+6*j,30+5*i))
bs=GeomAPI_PointsToBSplineSurface(A).Surface(); bsf=BRepBuilderAPI_MakeFace(bs,1e-6).Face()
offs=BRepBuilderAPI_MakeFace(Geom_OffsetSurface(bs,1.5),1e-6).Face()
fold=BRepBuilderAPI_MakeFace(GeomAPI_PointsToBSplineSurface(FOLD).Surface(),1e-6).Face()
def plane(z,ty=0): return BRepBuilderAPI_MakeFace(gp_Pln(P(0,0,z),gp_Dir(0,-math.sin(ty),math.cos(ty))),-60,60,-60,60).Face()
tor=kind(BRepPrimAPI_MakeTorus(gp_Ax2(P(0,0,60),gp_Dir(0,1,1)),20,6).Shape(),GeomAbs_Torus)[0]
sph=kind(BRepPrimAPI_MakeSphere(P(0,0,40),15).Shape(),GeomAbs_Sphere)[0]
cone=kind(BRepPrimAPI_MakeCone(gp_Ax2(P(-50,0,40),gp_Dir(1,0,0)),10,20,100).Shape(),GeomAbs_Cone)[0]
cylf=kind(cyl,GeomAbs_Cylinder)[0]; sq=rect(-5,5,-5,5)
holeface=BRepBuilderAPI_MakeFace(topods.Face(rect(-8,8,-8,8)),topods.Wire(wire(BRepBuilderAPI_MakeEdge(gp_Circ(gp_Ax2(P(0,0,0),gp_Dir(0,0,-1)),4)).Edge()))).Face()
near=by_z(kind(split,GeomAbs_Cylinder),False); far=by_z(kind(split,GeomAbs_Cylinder),True)
from app.document.models import ThicknessDirection
from app.document.thin_profile import WallSide, wall_section_open
# The 2D offset's helper process imports this file again: only the first one runs the cases.
if __name__=='__main__':
    wallL=wall_section_open(poly((-20,-8,0),(0,-3,0),(20,7,0)),3,ThicknessDirection.OUTWARD,gp_Pln(P(0,0,0),gp_Dir(0,0,1)),WallSide(P(-10,-5.5),gp_Vec(-5,20,0).Normalized()))
    wave=faces(prism(spl([(-20,0,30),(-8,0,34),(6,0,29),(20,0,33)]),(0,30,0)))[0]
    turned=max(faces(BRepPrimAPI_MakeRevol(spl([(-20,0,52),(-8,0,54),(6,0,49),(20,0,53)]),gp_Ax1(P(0,0,70),gp_Dir(1,0,0))).Shape()),key=area)
    s45=(0,1,1); s30=(.5,0,.866)
    OK,NO='right','refused'
    T=[('start on a flat end face',rect(-5,5,-5,5,20),up,plane(20),NO),('touches a slanted face at an edge',rect(-5,5,0,10),up,plane(0,.5),OK),
    ('  same, partly behind it',rect(-5,5,-1,10),up,plane(0,.5),NO),('touches a cylinder along a line, middle of profile',rect(-5,5,-5,5,35),up,cylf,NO),
    ('touches a cylinder along the profile edge',rect(-5,5,0,10,35),up,cylf,OK),
    ('groove, near half',sq,up,kind(groove,GeomAbs_Cylinder)[0],OK),('groove, near half, profile wider than r',rect(-5,5,-16,16),up,kind(groove,GeomAbs_Cylinder)[0],NO),
    ('arch, far half from below',sq,up,kind(arch,GeomAbs_Cylinder)[0],OK),('split hole, near half',sq,up,near,OK),('split hole, far half',sq,up,far,OK),
    ('split hole, far half, profile longer than it',rect(-60,60,-5,5),up,far,12*(5000+1471.74)),('split hole, near, profile longer than it',rect(-60,60,-5,5),up,near,12*3528.26),
    ('split hole, far, slanted, from inside',rect(-5,5,-5,5,50),s30,far,OK),
    ('hole wall, from inside',rect(-5,5,-5,5,50),up,kind(holed,GeomAbs_Cylinder)[0],OK),
    ('round edge on top, from below',rect(-5,5,14,18),up,top_fillet,OK),('round edge on top, half beside it',rect(-5,5,8,16),up,top_fillet,NO),
    ('round edge at the bottom, from below',rect(-5,5,14,18),up,low_fillet,OK),('round edge at the bottom, half beside it',rect(-5,5,8,16),up,low_fillet,1627.77),
    ('STEP cylinder hole',rect(-5,5,-5,5,50),up,kind(step(holed),GeomAbs_Cylinder)[0],OK),
    ('STEP, everything a spline: far wall',rect(-5,5,-5,5,50),up,None,OK),('STEP, spline cylinder, too wide',rect(-5,5,-20,20,0),up,None,NO),
    ('loft, lower side',sq,up,loft_low,OK),('loft, profile wider',rect(-5,5,-30,30),up,loft_low,NO),('sweep along a spline',sq,up,swept,OK),
    ('spline surface',sq,up,bsf,OK),('offset of it',sq,up,offs,OK),('offset, profile wider',rect(-15,15,-5,5),up,offs,NO),('S-fold, met from below',rect(-4,4,-5,5),up,fold,'any'),
    ('profile with a hole, cylinder',holeface,up,cylf,OK),('profile with a hole, sphere',holeface,up,sph,OK),
    ('wall of an extruded spline',rect(-5,5,5,15),up,wave,OK),('turned spline',sq,up,turned,OK),
    ('covered profile of two',rect(-5,5,-5,5),up,cylf,OK),('uncovered profile of two',rect(-5,5,30,40),up,cylf,NO),
    ('open wall, cylinder',wallL,up,cylf,OK),('open wall, slanted, cylinder',wallL,s30,cylf,OK),('slanted 45, cylinder',rect(-5,5,-55,-45),s45,cylf,OK),
    ('slanted, sphere',rect(-28,-18,-5,5),s30,sph,OK),('slanted, cone',sq,s30,cone,OK),('tilted torus, behind itself',rect(-3,3,-20,20),up,tor,'any'),
    ('tilted torus, one side',rect(-3,3,13,15),up,tor,'any')]
    nb=step(nurbs(holed)); nbw=[f for f in faces(nb) if BRepAdaptor_Surface(f).GetType()!=GeomAbs_Plane and abs(bbox(f)[5]-bbox(f)[2]-30)<.01]
    bad=0
    for n,p,d,f,want in T:
        if f is None: f=nbw[0]
        if p is None: print(n,'NO SECTION'); bad+=1; continue
        t0=time.time()
        try: s=trim_to_face(topods.Face(p),gp_Dir(*d),topods.Face(f)); v=vol(s)
        except UpToFaceMisses: s=v=None
        dt=time.time()-t0; ref=summed(p,d,f)
        if s is None: good=want in(NO,'any'); print(f'{n:50s} refused  want {want} sum={ref and round(ref,1)} {dt:.2f}s {"" if good else "<<<"}')
        else:
            near_ref=ref is not None and abs(v-ref)<.01*ref
            good=valid(s) and v>0 and (near_ref or (isinstance(want,float) and abs(v-want)<1e-4*want)) and want!=NO
            print(f'{n:50s} v={v:.2f} sum={ref and round(ref,1)} valid={valid(s)} overlap={not selfok(s)} {dt:.2f}s {"" if good else "<<<"}')
        bad+=not good
    print('unexpected:',bad)
