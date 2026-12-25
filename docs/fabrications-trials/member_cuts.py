from fab import *
from OCC.Core.TopTools import TopTools_ListOfShape
from OCC.Core.BRepOffsetAPI import BRepOffsetAPI_MakePipeShell
s2=math.sqrt(.5)
def box_beyond(pt,n,size):
    A=gp_Ax2(gp_Pnt(*pt),gp_Dir(*n)); f=MF(gp_Pln(gp_Ax3(A)),-size,size,-size,size).Face(); return BRepPrimAPI_MakePrism(f,gp_Vec(*n).Multiplied(size)).Shape()
def cut_many(s,tools,par=False):
    a,b=TopTools_ListOfShape(),TopTools_ListOfShape(); a.Append(s); [b.Append(t) for t in tools]; c=BRepAlgoAPI_Cut(); c.SetArguments(a); c.SetTools(b); c.SetRunParallel(par); c.Build(); return c.Shape()
def timeit(nm,f,n=40):
    t=time.time(); r=None
    for _ in range(n): r=f()
    print(nm,'%.1f ms each'%((time.time()-t)/n*1e3),ok(r),round(vol(r),1))
F=rhs(50,50,3); C=chs(48.3,3.2)
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox
for nm,S in (('SHS',F),('CHS',C)):
    timeit(nm+' prism only',lambda:member(S,(0,0,0),(1000,0,0),50,50))
    timeit(nm+' 2 half spaces, two ops',lambda:halfcut(halfcut(member(S,(0,0,0),(1000,0,0),50,50),(0,0,0),(-s2,0,s2)),(1000,0,0),(s2,0,s2)))
    timeit(nm+' 2 boxes, one op',lambda:cut_many(member(S,(0,0,0),(1000,0,0),50,50),[box_beyond((0,0,0),(-s2,0,s2),300),box_beyond((1000,0,0),(s2,0,s2),300)]))
print('same cut, area*centreline check',round(area(F)*1000,1),round(area(C)*1000,1))
# different size mitre: 50 to 40 (bisector leaves a step); 3-way corner
K=lambda a,b:round(vol(BRepAlgoAPI_Common(a,b).Shape()),3)
G=rhs(40,40,3); a=halfcut(member(F,(0,0,0),(1000,0,0),0,100),(1000,0,0),(s2,0,s2)); b=halfcut(member(G,(1000,0,0),(1000,0,800),100,0),(1000,0,0),(-s2,0,-s2))
print('50/40 mitre',ok(a),ok(b),'lengths (1000, 800)',round(vol(a)/area(F),3),round(vol(b)/area(G),3),'joined',ok(BRepAlgoAPI_Fuse(a,b).Shape()),'overlap',K(a,b))
# 3-way cube corner: each member cut by the 2 bisector planes with the others
def bis(d1,d2): v=[d2[i]-d1[i] for i in range(3)]; L=math.sqrt(sum(x*x for x in v)); return tuple(x/L for x in v)
ds=[(1,0,0),(0,1,0),(0,0,1)]; ms=[]
for i,d in enumerate(ds):
    m=member(F,(0,0,0),tuple(1000*x for x in d),100,0)
    for j,e in enumerate(ds):
        if j!=i: m=halfcut(m,(0,0,0),bis(d,e))
    ms.append(m)
print('3-way cube corner mitre',[ok(m) for m in ms],'lengths of 1000',[round(vol(m)/area(F),2) for m in ms],'overlaps',K(ms[0],ms[1]),K(ms[1],ms[2]),K(ms[0],ms[2]))
# bend: tube through a filleted 3D corner, hollow, one solid
from OCC.Core.GC import GC_MakeArcOfCircle
from OCC.Core.TopoDS import topods
def bent(face,R=150):
    p0,p1,p2=(0,0,0),(800,0,0),(800,300,700); 
    v1=gp_Vec(gp_Pnt(*p1),gp_Pnt(*p0)); v2=gp_Vec(gp_Pnt(*p1),gp_Pnt(*p2)); v1.Normalize(); v2.Normalize(); th=v1.Angle(v2); t=R/math.tan(th/2)
    a=gp_Pnt(*p1).Translated(v1.Multiplied(t)); c=gp_Pnt(*p1).Translated(v2.Multiplied(t)); m=v1.Added(v2); m.Normalize(); mid=gp_Pnt(*p1).Translated(m.Multiplied(R/math.sin(th/2)-R))
    w=MW(ME(gp_Pnt(*p0),a).Edge()); w.Add(ME(GC_MakeArcOfCircle(a,mid,c).Value()).Edge()); w.Add(ME(c,gp_Pnt(*p2)).Edge())
    sect=BRepT(face)
    out=[]
    e=TopExp_Explorer(sect,TopAbs_WIRE)
    while e.More():
        ps=BRepOffsetAPI_MakePipeShell(w.Wire()); ps.Add(topods.Wire(e.Current())); ps.Build(); ps.MakeSolid(); out.append(ps.Shape()); e.Next()
    out.sort(key=lambda s:-abs(vol(s))); g=GProp_GProps(); brepgprop.LinearProperties(w.Wire(),g); return BRepAlgoAPI_Cut(out[0],out[1]).Shape(),g.Mass()
def BRepT(face):
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
    t=gp_Trsf(); t.SetTransformation(gp_Ax3(gp_Pnt(0,0,0),gp_Dir(1,0,0),gp_Dir(0,1,0)),gp_Ax3()); return BRepBuilderAPI_Transform(face,t,True).Shape()
for nm,S in (('CHS',C),('SHS',F)):
    t=time.time(); b,L=bent(S); print('bent',nm,ok(b),'vol/area/length',round(vol(b)/area(S)/L,5),'%.0f ms'%((time.time()-t)*1e3))
