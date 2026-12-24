import time, math, random
from py_slvs import slvs
F,G=1,2
class Sk:
    """3D sketch trial: 'along axis' / 'in plane' relations share coordinates (union-find), everything else is an equation."""
    def __init__(s): s.pts={}; s.par={}; s.lines=[]; s.eq=[]; s.fixed=set()
    def pt(s,k,x,y,z,fixed=False):
        s.pts[k]=[x,y,z]; 
        for a in range(3): s.par[k,a]=(k,a)
        if fixed: s.fixed.add(k)
    def root(s,c):
        while s.par[c]!=c: c=s.par[c]
        return c
    def share(s,p,q,axes):
        n=0
        for a in axes:
            r1,r2=s.root((p,a)),s.root((q,a))
            if r1!=r2:
                if r1[0] in s.fixed: r1,r2=r2,r1
                s.par[r1]=r2; n+=1
        return n
    def along(s,p,q,ax): return s.share(p,q,[a for a in range(3) if a!=ax])
    def solve(s):
        y=s.y=slvs.System(); h={}; ph={}
        fixedroots={s.root((k,a)):s.pts[k][a] for k in s.fixed for a in range(3)}
        for (k,a) in s.par:
            r=s.root((k,a))
            if r not in h: h[r]=y.addParamV(fixedroots.get(r,s.pts[r[0]][r[1]]),group=F if r in fixedroots else G)
        for k in s.pts: ph[k]=y.addPoint3d(*[h[s.root((k,a))] for a in range(3)],group=F if k in s.fixed else G)
        o=y.addPoint3dV(0,0,0,group=F); s.ax=[y.addLineSegment(o,y.addPoint3dV(*v,group=F),group=F) for v in ((1,0,0),(0,1,0),(0,0,1))]
        ln={}
        def L(p,q):
            if (p,q) not in ln: ln[p,q]=y.addLineSegment(ph[p],ph[q],group=G)
            return ln[p,q]
        for e in s.eq: e(y,ph,L,s)
        t=time.perf_counter(); r=y.solve(group=G,reportFailed=False); dt=(time.perf_counter()-t)*1e3
        for (k,a) in s.par: s.pts[k][a]=y.getParam(h[s.root((k,a))]).val
        return r,y.Dof,round(dt,2)
dist=lambda p,q,d: (lambda y,ph,L,s: y.addPointsDistance(d,ph[p],ph[q],group=G))
def proj(p,q,ax,d): # signed, keeps side
    def f(y,ph,L,s):
        sg=-1 if s.pts[q][ax]<s.pts[p][ax] else 1
        y.addPointsProjectDistance(-sg*d,ph[p],ph[q],s.ax[ax],group=G)
    return f
ang=lambda a,b,c,d,deg,sup=False:(lambda y,ph,L,s:y.addAngle(deg,sup,L(a,b),L(c,d),group=G))
par=lambda a,b,c,d:(lambda y,ph,L,s:y.addParallel(L(a,b),L(c,d),group=G))
perp=lambda a,b,c,d:(lambda y,ph,L,s:y.addPerpendicular(L(a,b),L(c,d),group=G))
eql=lambda a,b,c,d:(lambda y,ph,L,s:y.addEqualLength(L(a,b),L(c,d),group=G))
mid=lambda p,a,b:(lambda y,ph,L,s:y.addMidPoint(ph[p],L(a,b),group=G))
on=lambda p,a,b:(lambda y,ph,L,s:y.addPointOnLine(ph[p],L(a,b),group=G))
