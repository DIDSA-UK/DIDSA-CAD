from sk3 import *
random.seed(2); N=lambda v:v+random.uniform(-25,25)
def grid(nx,ny,nz,dx=900,dy=500,dz=700):
    s=Sk(); red=0;n=0
    for i in range(nx):
        for j in range(ny):
            for k in range(nz):
                z=(i,j,k)==(0,0,0); s.pt((i,j,k),*( (0,0,0) if z else (N(i*dx),N(j*dy),N(k*dz))),fixed=z)
    for (i,j,k) in list(s.pts):
        for a,q in enumerate(((i+1,j,k),(i,j+1,k),(i,j,k+1))):
            if q in s.pts:
                n+=1; s.lines.append(((i,j,k),q)); red+= s.along((i,j,k),q,a)<2
    return s,n,red
s,n,red=grid(2,2,2); print('box 12 lines ALL along-axis; implied ones silently absorbed:',red,'->',s.solve(),'dof should be 3')
s.eq+= [proj((0,0,0),(1,0,0),0,1000),proj((0,0,0),(0,1,0),1,600),proj((0,0,0),(0,0,1),2,800)]
print('+3 dims',s.solve(),[round(v,6) for v in s.pts[1,1,1]])
s.pt('m',480,3,20); s.eq.append(mid('m',(0,0,0),(1,0,0))); s.eq.append(on('t',(0,0,0),(0,0,1))); s.pt('t',3,3,500)
s.eq.append(ang('m','t',(0,0,0),(1,0,0),30,True)); print('brace at 30deg from mid of rail to post',s.solve(),[round(v,3) for v in s.pts['t']], 'expect z',round(500*math.tan(math.radians(30)),3))
for d in (1500,300,5,900):
    s.eq[0]=proj((0,0,0),(1,0,0),0,d); print(' width->',d,s.solve(),[round(v,3) for v in s.pts[1,1,1]],'t',[round(v,2) for v in s.pts['t']])
# unsigned distance flips?
u=Sk();u.pt('o',0,0,0,True);u.pt('a',10,0,0);u.along('o','a',0);u.eq=[dist('o','a',1000)];print('unsigned dist',u.solve(),u.pts['a'])
# conflicting: along X and along Y
c=Sk();c.pt('o',0,0,0,True);c.pt('a',10,1,0);c.along('o','a',0);c.along('o','a',1);print('along X and Y -> collapses',c.solve(),c.pts['a'],'(must be refused before solve)')
# skew pyramid: 4 legs equal length, apex height
p=Sk()
for k,v in dict(a=(0,0,0),b=(1000,0,0),c=(1000,1000,0),d=(0,1000,0)).items(): p.pt(k,*map(float,v),fixed=True)
p.pt('t',400,430,700); p.eq=[eql('a','t','b','t'),eql('a','t','d','t'),proj('a','t',2,900)]; print('pyramid',p.solve(),p.pts['t'])
p.eq.append(eql('a','t','c','t')); print('pyramid + implied 4th equal length',p.solve())
for g in ((3,3,3),(5,4,4),(8,5,5),(12,6,5)):
    s,n,red=grid(*g)
    cr=0
    # add free diagonals + dims on each bay
    s.eq=[proj((i,0,0),(i+1,0,0),0,1000) for i in range(g[0]-1)]+[proj((0,j,0),(0,j+1,0),1,600) for j in range(g[1]-1)]+[proj((0,0,k),(0,0,k+1),2,800) for k in range(g[2]-1)]
    print('grid',g,'lines',n,'implied',red,s.solve())
# same count, general (non-axis) constraints: tower tilted, all by lengths
for n in (10,30,60,100):
    s=Sk(); s.pt(0,0,0,0,True); s.pt(1,500,0,0,True); s.pt(2,250,430,0,True); q=3
    while q<n+3:
        a=[s.pts[q-i] for i in (1,2,3)]; c=[sum(v[i] for v in a)/3 for i in range(3)]
        s.pt(q,N(c[0]),N(c[1]),N(c[2]+400)); s.eq+=[dist(q,q-i,500) for i in (1,2,3)]; q+=1
    print('skew truss members',3*n,s.solve())
