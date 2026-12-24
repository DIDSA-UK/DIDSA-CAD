from sk3 import *
random.seed(3)
def cent(a): return [sum(v[i] for v in a)/3 for i in range(3)]
import numpy as np
def apex(a,d):
    a=[np.array(v) for v in a]; c=sum(a)/3; n=np.cross(a[1]-a[0],a[2]-a[0]); n/=np.linalg.norm(n); 
    if n[2]<0: n=-n
    return c+n*math.sqrt(max(d*d-np.dot(a[0]-c,a[0]-c),1))
for noise in (0,5,25):
  for n in (30,60,100):
    s=Sk(); s.pt(0,0,0,0,True); s.pt(1,500,0,0,True); s.pt(2,250,433.0127,0,True); true=dict(s.pts); q=3
    while q<n+3:
        p=apex([true[q-i] for i in (1,2,3)],500); true[q]=list(p); s.pt(q,*[float(v)+random.uniform(-noise,noise) for v in p]); s.eq+=[dist(q,q-i,500) for i in (1,2,3)]; q+=1
    r=s.solve(); s.eq[-1]=dist(q-1,q-4,520); r2=s.solve()
    s.eq[4*3]=dist(7,6,520); r3=s.solve(); print('truss members',3*n,'start error mm',noise,r,'| change last',r2,'| change early one',r3)
