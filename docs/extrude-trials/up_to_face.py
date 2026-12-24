from common import *
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRep import BRep_Tool
from OCC.Core.GeomLib import geomlib
from OCC.Core.Geom import *
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepOffsetAPI import BRepOffsetAPI_ThruSections
from OCC.Core.BRepFilletAPI import BRepFilletAPI_MakeFillet
from OCC.Core.GeomAbs import *
FAR=300
def extended(f,big):
    ad=BRepAdaptor_Surface(f); t=ad.GetType(); s=BRep_Tool.Surface(f)
    if t==GeomAbs_Plane: return BRepBuilderAPI_MakeFace(ad.Plane(),-big,big,-big,big).Face()
    if t==GeomAbs_Cylinder: return BRepBuilderAPI_MakeFace(ad.Cylinder(),0,2*math.pi,-big,big).Face()
    if t==GeomAbs_Cone:
        c=ad.Cone(); a=c.SemiAngle(); v0=-c.RefRadius()/math.sin(a); lo,hi=(v0,big) if a>0 else (-big,v0)
        return BRepBuilderAPI_MakeFace(c,0,2*math.pi,lo,hi).Face()
    if t==GeomAbs_Sphere: return BRepBuilderAPI_MakeFace(ad.Sphere(),0,2*math.pi,-math.pi/2,math.pi/2).Face()
    if t==GeomAbs_Torus: return BRepBuilderAPI_MakeFace(ad.Torus(),0,2*math.pi,0,2*math.pi).Face()
    return None
def upto(profile,d,f,mode):
    start=profile; p=prism(profile,[x*FAR for x in d])
    tool=extended(f,1000) if mode=='ext' else f
    if tool is None: return 'no extension'
    sp=BRepAlgoAPI_Splitter(); a=TopTools_ListOfShape(); a.Append(p); b=TopTools_ListOfShape(); b.Append(tool)
    sp.SetArguments(a); sp.SetTools(b); sp.Build()
    ps=subs(sp.Shape(),TopAbs_SOLID)
    endcap=BRepBuilderAPI_Transform(profile,(lambda t:(t.SetTranslation(gp_Vec(*[x*FAR for x in d])),t)[1])(gp_Trsf()),True).Shape()
    keep=[]
    for s in ps:
        c=BRepAlgoAPI_Common(s,start); 
        if any(area(x)>1e-6 for x in subs(c.Shape(),TopAbs_FACE)): keep.append(s)
    hits=[any(area(x)>1e-6 for x in subs(BRepAlgoAPI_Common(s,endcap).Shape(),TopAbs_FACE)) for s in keep]
    if any(hits): return f'pieces={len(ps)} REFUSE: reaches far end (face does not cover)'
    return f'pieces={len(ps)} keep={len(keep)} v={sum(vol(s) for s in keep):.2f} valid={all(valid(s) for s in keep)} selfok={all(selfok(s) for s in keep)} bbox={bbox(keep[0]) if keep else None}'
sq=lambda x,y,h,z=0:face(wire(*[seg(a,b) for a,b in zip([(x-h,y-h,z),(x+h,y-h,z),(x+h,y+h,z),(x-h,y+h,z)],[(x+h,y-h,z),(x+h,y+h,z),(x-h,y+h,z),(x-h,y-h,z)])]))
def pick(s,t,which=0):
    r=[topods.Face(f) for f in subs(s,TopAbs_FACE) if BRepAdaptor_Surface(topods.Face(f)).GetType()==t]; return r[which]
ax=gp_Ax2(P(-50,0,40),gp_Dir(1,0,0))
cyl=BRepPrimAPI_MakeCylinder(ax,15,100).Shape()
short=BRepPrimAPI_MakeCylinder(gp_Ax2(P(0,0,40),gp_Dir(1,0,0)),15,3).Shape()
box=BRepPrimAPI_MakeBox(P(-50,-50,20),P(50,50,80)).Shape(); hole=BRepAlgoAPI_Cut(box,cyl).Shape()
sph=BRepPrimAPI_MakeSphere(P(0,0,40),15).Shape(); cone=BRepPrimAPI_MakeCone(gp_Ax2(P(-50,0,40),gp_Dir(1,0,0)),10,20,100).Shape()
tor=BRepPrimAPI_MakeTorus(gp_Ax2(P(0,0,40),gp_Dir(0,0,1)),20,6).Shape()
slant=BRepBuilderAPI_MakeFace(gp_Pln(P(0,0,30),gp_Dir(0,.5,.866)),-2,2,-2,2).Face()
A=TColgp_Array2OfPnt(1,5,1,5)
for i in range(5):
    for j in range(5): A.SetValue(i+1,j+1,P(-12+6*i,-12+6*j,30+2*math.sin(i)+2*math.cos(j)))
bs=BRepBuilderAPI_MakeFace(GeomAPI_PointsToBSplineSurface(A).Surface(),1e-6).Face()
bx=BRepPrimAPI_MakeBox(P(-20,-20,20),P(20,20,40)).Shape(); fm=BRepFilletAPI_MakeFillet(bx)
e=[topods.Edge(x) for x in subs(bx,TopAbs_EDGE)]; fm.Add(5,e[0]); fil=fm.Shape()
up=(0,0,1)
T=[('slanted small plane, square 10',sq(0,0,5),up,slant),('cyl outside, inside width',sq(0,0,5),up,pick(cyl,GeomAbs_Cylinder)),
('cyl, profile wider than it',sq(0,0,20),up,pick(cyl,GeomAbs_Cylinder)),('cyl short face (3 long), square 10',sq(0,0,5),up,pick(short,GeomAbs_Cylinder)),
('cyl hole wall, start inside hole',sq(0,0,5,40),up,pick(hole,GeomAbs_Cylinder)),('cyl tangent edge (half width = r)',sq(0,0,15),up,pick(cyl,GeomAbs_Cylinder)),
('sphere',sq(0,0,5),up,pick(sph,GeomAbs_Sphere)),('cone',sq(0,0,5),up,pick(cone,GeomAbs_Cone)),
('torus over ring',sq(20,0,2),up,pick(tor,GeomAbs_Torus)),('torus over hole centre',sq(0,0,2),up,pick(tor,GeomAbs_Torus)),
('spline face covering',sq(0,0,5),up,bs),('spline face, profile wider',sq(0,0,15),up,bs),('fillet face',sq(-20,-20,1),up,pick(fil,GeomAbs_Cylinder)),
('two islands: plane tilted dir',sq(0,0,5),(0.3,0,0.954),slant),('face behind',sq(0,0,5),(0,0,-1),pick(cyl,GeomAbs_Cylinder)),
('start crosses the face',sq(0,0,20,40),up,pick(cyl,GeomAbs_Cylinder))]
for n,p,d,f in T:
    for m in('face','ext'):
        try: r=upto(p,d,f,m)
        except Exception as ex: r=type(ex).__name__+' '+str(ex)[:80]
        print(f'{n:40s}[{m:4s}] {r}')
# reference volume for cyl: integral 40-sqrt(225-y^2)
N=20000; print('ref cyl', sum(10*(40-math.sqrt(225-(-5+10*(i+.5)/N)**2))*10/N for i in range(N)),'ref hole',sum(10*(math.sqrt(225-(-5+10*(i+.5)/N)**2))*10/N for i in range(N)),'ref slant',3000)
