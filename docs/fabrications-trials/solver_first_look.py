import time, math, random
from py_slvs import slvs
print([m for m in dir(slvs.System) if m.startswith('add')])
F,G=1,2
def new():
    s=slvs.System(); return s
def P(s,x,y,z,g=G): return s.addPoint3dV(x,y,z,group=g)
def xyz(s,h): return [round(s.getParam(s.getEntityParam(h,i)).val,5) for i in range(3)]
# box frame 1000x600x800: 8 pts, 12 lines, axis parallels by fixed ref lines, 3 dims
def box(n_extra=0, noise=30):
    s=new(); random.seed(1)
    o=P(s,0,0,0,F); ax=[s.addLineSegment(o,P(s,*v,F),group=F) for v in ((1,0,0),(0,1,0),(0,0,1))]
    pts={}
    for i in (0,1):
        for j in (0,1):
            for k in (0,1):
                if (i,j,k)==(0,0,0): pts[i,j,k]=o; continue
                pts[i,j,k]=P(s,i*900+random.uniform(-noise,noise),j*500+random.uniform(-noise,noise),k*700+random.uniform(-noise,noise))
    con=0
    # spanning set of "along axis" constraints: each nonorigin point 
    lines=[]
    for (i,j,k) in pts:
        for a,q in enumerate(((1,j,k),(i,1,k),(i,j,1))):
            if (i,j,k)[a]==0: lines.append((a,(i,j,k),q))
    return s,o,ax,pts,lines
s,o,ax,pts,lines=box()
print('lines',len(lines))
# all 12 lines parallel to axis -> each removes 2 dof : 24 > 21-3=18 => redundant
for a,p,q in lines: s.addParallel(s.addLineSegment(pts[p],pts[q],group=G),ax[a],group=G)
t=time.time(); r=s.solve(group=G,reportFailed=False); print('all 12 parallel: code',r,'dof',s.Dof,'%.1f ms'%((time.time()-t)*1e3))
s,o,ax,pts,lines=box(); 
used=set([(0,0,0)]);n=0
for a,p,q in lines:
    pass
# tree: 7 edges full parallel ->14, + remaining closures need 4 more scalars... count dof
seen={(0,0,0)}; tree=[]; rest=[]
for a,p,q in sorted(lines,key=lambda t:sum(t[1])):
    if q not in seen: seen.add(q); tree.append((a,p,q))
    else: rest.append((a,p,q))
for a,p,q in tree: s.addParallel(s.addLineSegment(pts[p],pts[q],group=G),ax[a],group=G)
r=s.solve(group=G,reportFailed=False); print('tree of 7 parallel: code',r,'dof',s.Dof, 'expected 21-14=7')
for d,q in ((1000,(1,0,0)),(600,(0,1,0)),(800,(0,0,1))): s.addPointsDistance(d,pts[0,0,0],pts[q],group=G)
r=s.solve(group=G,reportFailed=False); print('+3 dims code',r,'dof',s.Dof,xyz(s,pts[1,0,0]))
