import math,time
from OCC.Core.gp import *
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge as ME, BRepBuilderAPI_MakeWire as MW, BRepBuilderAPI_MakeFace as MF
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism, BRepPrimAPI_MakeHalfSpace, BRepPrimAPI_MakeCylinder
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Common, BRepAlgoAPI_Fuse
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.GProp import GProp_GProps
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopAbs import *
def vol(s): g=GProp_GProps(); brepgprop.VolumeProperties(s,g); return g.Mass()
def area(s): g=GProp_GProps(); brepgprop.SurfaceProperties(s,g); return g.Mass()
def solids(s):
    e=TopExp_Explorer(s,TopAbs_SOLID);r=[]
    while e.More(): r.append(e.Current()); e.Next()
    return r
def rr(b,h,r):  # rounded rect wire in XY
    b2,h2=b/2,h/2; w=MW(); P=lambda x,y:gp_Pnt(x,y,0)
    seg=[((-b2+r,-h2),(b2-r,-h2)),((b2,-h2+r),(b2,h2-r)),((b2-r,h2),(-b2+r,h2)),((-b2,h2-r),(-b2,-h2+r))]
    cs=[(b2-r,-h2+r),(b2-r,h2-r),(-b2+r,h2-r),(-b2+r,-h2+r)]
    for i,(p,q) in enumerate(seg):
        w.Add(ME(P(*p),P(*q)).Edge()); n=seg[(i+1)%4][0]; c=cs[i]
        w.Add(ME(gp_Circ(gp_Ax2(P(*c),gp_Dir(0,0,1)),r),P(*q),P(*n)).Edge())
    return w.Wire()
def rhs(b,h,t):
    k=2.0 if t<=6 else 2.5 if t<=10 else 3.0; ri=k-1
    f=MF(rr(b,h,k*t)); f.Add(__import__('OCC.Core.TopoDS',fromlist=['topods']).topods.Wire(rr(b-2*t,h-2*t,ri*t).Reversed())); return f.Face()
def chs(d,t):
    from OCC.Core.TopoDS import topods
    A=gp_Ax2(gp_Pnt(0,0,0),gp_Dir(0,0,1)); f=MF(MW(ME(gp_Circ(A,d/2)).Edge()).Wire()); f.Add(topods.Wire(MW(ME(gp_Circ(A,d/2-t)).Edge()).Wire().Reversed())); return f.Face()
def member(face,p,q,ext0=0,ext1=0,up=(0,0,1)):
    p,q=gp_Pnt(*p),gp_Pnt(*q); d=gp_Vec(p,q); L=d.Magnitude(); d.Normalize(); u=gp_Vec(*up)
    if abs(d.Dot(u))>.999: u=gp_Vec(1,0,0)
    x=u.Crossed(d); x.Normalize(); o=p.Translated(d.Multiplied(-ext0)); t=gp_Trsf(); t.SetTransformation(gp_Ax3(o,gp_Dir(d),gp_Dir(x)),gp_Ax3()); 
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
    f=BRepBuilderAPI_Transform(face,t,True).Shape(); return BRepPrimAPI_MakePrism(f,d.Multiplied(L+ext0+ext1)).Shape()
def halfcut(s,pt,n):  # remove side n points to
    f=MF(gp_Pln(gp_Pnt(*pt),gp_Dir(*n))).Face(); h=BRepPrimAPI_MakeHalfSpace(f,gp_Pnt(*[pt[i]+100*n[i] for i in range(3)])).Solid(); return BRepAlgoAPI_Cut(s,h).Shape()
ok=lambda s:(len(solids(s)),BRepCheck_Analyzer(s).IsValid())
if __name__=='__main__':
    print('kg/m vs published (EN 10219 catalogue values):')
    for n,f,ref in (('SHS 50x3',rhs(50,50,3),4.25),('SHS 40x3',rhs(40,40,3),3.30),('SHS 100x5',rhs(100,100,5),14.4),('SHS 100x8',rhs(100,100,8),21.4),('RHS 100x50x4',rhs(100,50,4),8.59),('CHS 48.3x3.2',chs(48.3,3.2),3.56),('CHS 60.3x5',chs(60.3,5),6.82)): print(' ',n,round(area(f)*7.85e-3,3),'ref',ref)
    F=rhs(50,50,3); s2=math.sqrt(.5)
    # mitre at corner of L: along X then up Z
    # the cut removes the side of the OTHER member: (its direction away from the corner) - (this one's)
    t=time.time(); a=halfcut(member(F,(0,0,0),(1000,0,0),0,100),(1000,0,0),(s2,0,s2)); b=halfcut(member(F,(1000,0,0),(1000,0,800),100,0),(1000,0,0),(-s2,0,-s2))
    print('centre-line lengths (should be 1000, 800)',round(vol(a)/area(F),3),round(vol(b)/area(F),3),'joined',ok(BRepAlgoAPI_Fuse(a,b).Shape()))
    c=BRepAlgoAPI_Common(a,b).Shape(); print('mitre pair',ok(a),ok(b),'overlap',round(vol(c),4),'%.0f ms'%((time.time()-t)*1e3))
    # brace 45deg butted to post face (plane) and coped to round
    for nm,post in (('cope to CHS 60.3',member(chs(60.3,5),(0,0,0),(0,0,1000))),('cope to SHS',member(F,(0,0,0),(0,0,1000)))):
        for bn,bf in (('CHS 48.3',chs(48.3,3.2)),('SHS 40',rhs(40,40,3)),('SHS 50 equal',F),('CHS 60.3 equal',chs(60.3,5))):
            br=member(bf,(0,0,500),(500,0,1000)); 
            t=time.time()
            # cope with the SOLID outer envelope of the post, keep the outside piece
            env=member(MF(MW(ME(gp_Circ(gp_Ax2(gp_Pnt(0,0,0),gp_Dir(0,0,1)),30.15)).Edge()).Wire()).Face() if 'CHS 60' in nm else MF(rr(50,50,6)).Face(),(0,0,0),(0,0,1000))
            r=BRepAlgoAPI_Cut(br,env).Shape(); ss=solids(r); k=max(ss,key=vol); print(nm,bn,'pieces',[round(vol(x)) for x in ss],BRepCheck_Analyzer(k).IsValid(),'touch overlap',round(vol(BRepAlgoAPI_Common(k,post).Shape()),4),'%.0f ms'%((time.time()-t)*1e3))
    # 3-way corner mitre, 4-way
    # scale: 200 members, 2 cuts each
    t=time.time(); 
    for i in range(200): 
        m=member(F,(0,0,0),(1000,0,0),50,50); m=halfcut(halfcut(m,(0,0,0),(-s2,0,s2)),(1000,0,0),(s2,0,s2))
    print('200 members x 2 plane cuts %.2f s'%(time.time()-t))
