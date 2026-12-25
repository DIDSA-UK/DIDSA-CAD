"""Does an apex held only by lengths jump to its mirror image when a dimension is changed? (the flipping users report in other CAD)"""
from sk3 import *
def tetra(h0):
    s=Sk(); [s.pt(k,*v,True) for k,v in {'a':(0.,0.,0.),'b':(1000.,0.,0.),'c':(500.,866.,0.)}.items()]; s.pt('t',500.,288.,h0); return s
s=tetra(800.); r=[]
for L in (1000,700,600,580,578,577.4,590,1000): s.eq=[dist(k,'t',float(L)) for k in 'abc']; r.append((L,s.solve()[0],round(s.pts['t'][2],2)))
print('one step at a time',r)
s=tetra(800.); s.eq=[dist(k,'t',500.) for k in 'abc']; print('impossible length',s.solve(),s.pts['t'])
flips=0
for i in range(500):
    s=tetra(random.uniform(20,900)); L=random.uniform(580,1500); s.eq=[dist(k,'t',L) for k in 'abc']; c=s.solve()[0]; flips+= c==0 and s.pts['t'][2]<0
print('random jumps that flipped, of 500:',flips)
