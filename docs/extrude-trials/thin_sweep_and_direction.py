from common import *
import app.document.thin_profile as T
from app.document.models import ThicknessDirection as D
from app.document.sweep import _sweep_wire
from app.document.shell_ops import thicken_capped_solid_to_solid
pl=gp_Pln(P(0,0),gp_Dir(0,0,1))
print('-- slanted direction'); 
r=poly((0,0),(20,0),(20,10),(0,10),(0,0))
for d in((0,0,20),(6,0,20),(20,0,20)):
    ring=T.ring_for_closed_wire(r,2,D.INWARD); a=prism(ring,d)
    m=BRepPrimAPI_MakePrism(face(r),gp_Vec(*d)); l=TopTools_ListOfShape(); l.Append(m.FirstShape()); l.Append(m.LastShape())
    try: b=thicken_capped_solid_to_solid(m.Shape(),l,-2); bt=f'{vol(b):.1f} {valid(b)}'
    except Exception as e: bt=repr(e)[:60]
    print(d,'ring',round(vol(a),1),valid(a),'| today',bt)
print('-- closed thin: ring vs today, with a hole ignored by ring')
print('-- thin sweep')
def pth(*p): return poly(*p)
corner=poly((0,0,0),(0,0,30),(30,0,30)); bend=wire(seg((0,0,0),(0,0,30)),arc((0,0,30),(10-10*math.cos(.785398),0,30+10*math.sin(.785398)),(10,0,40)),seg((10,0,40),(40,0,40)))
def ow(w,t):
    A=T._offset_wires(w,t,True,pl); return T._closing_wire(w,A[0])
U=ow(poly((-4,4),(-4,-4),(4,-4),(4,4)),1); ln=ow(poly((-4,0),(4,0)),1)
sq=poly((-4,-4),(4,-4),(4,4),(-4,4),(-4,-4)); inn=T._offset_wires(sq,-1,False)[0]
for pn,p in(('corner',corner),('bend',bend)):
    for wn,w in(('open U',U),('open line',ln)):
        try: s,_=_sweep_wire(p,w,None); print(pn,wn,round(vol(s),2),'area*len',round(area(face(w))*length(p),2),valid(s),selfok(s))
        except Exception as e: print(pn,wn,repr(e)[:100])
    a,_=_sweep_wire(p,sq,None); b,_=_sweep_wire(p,inn,None); c=BRepAlgoAPI_Cut(a,b).Shape(); print(pn,'tube',round(vol(c),2),'expect',round((abs(area(face(sq)))-abs(area(face(inn))))*length(p),2),valid(c),len(subs(c,TopAbs_SOLID)),selfok(c))
