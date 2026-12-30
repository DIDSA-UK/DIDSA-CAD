"""Trial for docs/fabrications-scope.md (30 Dec 2026): every section as a polygon with corner radii, joints as cuts by order, many members at
one point, open sections, gaps, and speed when identical pieces are built once. Not app code.

Run: python frame_trial.py sections | cope | speed | node "SHS" 3 4 6 (or CHS, IPE, "L 50"; then how many members; 8 square ones take over a minute to check). `server_trial.py` is the same frame through the real server."""
import math, sys, time
from OCC.Core.gp import gp_Pnt, gp_Dir, gp_Vec, gp_Ax2, gp_Ax3, gp_Circ, gp_Trsf, gp_Pln
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeEdge as ME, BRepBuilderAPI_MakeWire as MW, BRepBuilderAPI_MakeFace as MF
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Common
from OCC.Core.BRepClass3d import BRepClass3d_SolidClassifier
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.TopTools import TopTools_ListOfShape
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import topods
from OCC.Core.TopAbs import TopAbs_IN
from fab import vol, area, solids, ok

# --- Sections: loops of (x, y, radius); the first is the outside. A round one is ('circle', d).
def rect(b, h, r): return [(-b/2, -h/2, r), (b/2, -h/2, r), (b/2, h/2, r), (-b/2, h/2, r)]
def tube(b, h, t):
    k = 2.0 if t <= 6 else 2.5 if t <= 10 else 3.0
    return [rect(b, h, k*t), rect(b-2*t, h-2*t, (k-1)*t)]
def round_tube(d, t): return [('circle', d), ('circle', d-2*t)]
def angle(h, b, t, r1, r2):
    x, y = -b/2, -h/2
    return [[(x, y, 0), (x+b, y, 0), (x+b, y+t, r2), (x+t, y+t, r1), (x+t, y+h, r2), (x, y+h, 0)]]
def channel(h, b, tw, tf, r1, r2=0, slope=0):
    x, y, s = -b/2, h/2, slope*(b/2)          # tf is measured half way along the flange
    top = [(x+b, y, 0), (x+b, y-tf+s, r2), (x+tw, y-tf-slope*(b/2-tw), r1)]
    return [[(x, -y, 0)] + [(p, -q, r) for p, q, r in top] + [(p, q, r) for p, q, r in reversed(top)] + [(x, y, 0)]]
def beam(h, b, tw, tf, r, slope=0):
    X, Y, w, s = b/2, h/2, tw/2, slope*b/4
    q = [(X, -Y, 0), (X, -Y+tf-s, 0), (w, -Y+tf+slope*(b/4-w), r), (w, Y-tf-slope*(b/4-w), r), (X, Y-tf+s, 0), (X, Y, 0)]
    return [q + [(-x, y, r_) for x, y, r_ in reversed(q)]]
def grown(loop, g):
    """The outside moved out by g (a gap)."""
    if loop[0] == 'circle': return ('circle', loop[1]+2*g)
    out, n = [], len(loop)
    for i, (x, y, r) in enumerate(loop):
        (px, py, _), (qx, qy, _) = loop[i-1], loop[(i+1) % n]
        a, b = (x-px, y-py), (qx-x, qy-y); la, lb = math.hypot(*a), math.hypot(*b)
        na, nb = (a[1]/la, -a[0]/la), (b[1]/lb, -b[0]/lb); d = 1+na[0]*nb[0]+na[1]*nb[1]
        convex = a[0]*b[1]-a[1]*b[0] > 0
        out.append((x+g*(na[0]+nb[0])/d, y+g*(na[1]+nb[1])/d, (max(r+g, 0) if r else 0) if convex else max(r-g, 0)))
    return out
def wire(loop):
    P = lambda x, y: gp_Pnt(x, y, 0)
    if loop[0] == 'circle': return MW(ME(gp_Circ(gp_Ax2(P(0, 0), gp_Dir(0, 0, 1)), loop[1]/2)).Edge()).Wire()
    n, w, cut = len(loop), MW(), []
    for i, (x, y, r) in enumerate(loop):
        (px, py, _), (qx, qy, _) = loop[i-1], loop[(i+1) % n]
        a = (px-x, py-y); b = (qx-x, qy-y); la, lb = math.hypot(*a), math.hypot(*b); a = (a[0]/la, a[1]/la); b = (b[0]/lb, b[1]/lb)
        if r <= 0: cut.append(((x, y), (x, y), None)); continue
        th = math.acos(max(-1, min(1, a[0]*b[0]+a[1]*b[1]))); t = r/math.tan(th/2); m = (a[0]+b[0], a[1]+b[1]); lm = math.hypot(*m); k = r/math.sin(th/2)-r
        cut.append(((x+a[0]*t, y+a[1]*t), (x+b[0]*t, y+b[1]*t), (x+m[0]/lm*k, y+m[1]/lm*k)))
    from OCC.Core.GC import GC_MakeArcOfCircle
    for i, (s, e, mid) in enumerate(cut):
        if mid: w.Add(ME(GC_MakeArcOfCircle(P(*s), P(*mid), P(*e)).Value()).Edge())
        nxt = cut[(i+1) % n][0]
        if math.hypot(nxt[0]-e[0], nxt[1]-e[1]) > 1e-6: w.Add(ME(P(*e), P(*nxt)).Edge())
    return w.Wire()
def face(loops):
    f = MF(wire(loops[0]))
    for l in loops[1:]: f.Add(topods.Wire(wire(l).Reversed()))
    return f.Face()
def closed(sec): return len(sec) > 1 or sec[0][0] == 'circle' or len(sec[0]) == 4
def cutter(sec, gap=0): return face([grown(sec[0], gap) if gap else sec[0]])   # tubes filled; open ones as they are

# --- Members
def frame(p, q, up=None):
    d = [q[i]-p[i] for i in range(3)]; L = math.sqrt(sum(c*c for c in d)); d = [c/L for c in d]
    up = up or ((0, 0, 1) if abs(d[1]) > .9 else (0, 1, 0))                    # the app is Y up; an upright member's height points along Z
    k = sum(a*b for a, b in zip(up, d)); u = [a-k*b for a, b in zip(up, d)]; l = math.sqrt(sum(c*c for c in u)); u = [c/l for c in u]
    x = (u[1]*d[2]-u[2]*d[1], u[2]*d[0]-u[0]*d[2], u[0]*d[1]-u[1]*d[0]); return d, L, u, x
def place(p, d, x):
    t = gp_Trsf(); t.SetTransformation(gp_Ax3(gp_Pnt(*p), gp_Dir(*d), gp_Dir(*x)), gp_Ax3()); return t
def prism(f, p, q, e0=0, e1=0, up=None):
    d, L, u, x = frame(p, q, up); s = BRepPrimAPI_MakePrism(f, gp_Vec(0, 0, L+e0+e1)).Shape()
    return s.Moved(TopLoc_Location(place([p[i]-e0*d[i] for i in range(3)], d, x)))
def cut_all(s, tools):
    a, b = TopTools_ListOfShape(), TopTools_ListOfShape(); a.Append(s); [b.Append(t) for t in tools]
    c = BRepAlgoAPI_Cut(); c.SetArguments(a); c.SetTools(b); c.Build(); return c.Shape()
def beyond(pt, n, size=600):
    """Everything on the side of the plane that n points to, as a block. (Several endless half spaces in one cut leave nothing at all.)"""
    f = MF(gp_Pln(gp_Pnt(*pt), gp_Dir(*n)), -size, size, -size, size).Face(); return BRepPrimAPI_MakePrism(f, gp_Vec(*[size*c for c in n])).Shape()
def far_piece(s, far):
    """The piece at the far end: the one nearest that point. What a cut leaves inside or behind the other member goes."""
    ps = solids(s); v = ME(gp_Pnt(*[c-.5 for c in far]), gp_Pnt(*[c+.5 for c in far])).Edge()
    return min(ps, key=lambda p: BRepExtrema_DistShapeShape(p, v).Value()) if len(ps) > 1 else ps[0]
def overlap(a, b): return round(vol(BRepAlgoAPI_Common(a, b).Shape()), 3)
def gapof(a, b): return round(BRepExtrema_DistShapeShape(a, b).Value(), 3)
T = lambda t: '%4.0f ms' % ((time.time()-t)*1e3)

if __name__ == '__main__':
    part = sys.argv[1]
    S50, C48 = tube(50, 50, 3), round_tube(48.3, 3.2)
    if part == 'sections':
        # IPE 200 28.48 cm2, UPN 200 32.2, HEA 200 53.83, L 50x5 4.80, UPE/PFC like 200x75x23 29.9: from memory, only to see that the outline is sound
        for n, s, cm2 in (('IPE 200', beam(200, 100, 5.6, 8.5, 12), 28.48), ('HEA 200', beam(190, 200, 6.5, 10, 18), 53.83), ('UPN 200', channel(200, 75, 8.5, 11.5, 11.5, 6, .08), 32.2),
                          ('PFC 200x75x23', channel(200, 75, 6, 12.5, 12), 29.9), ('L 50x5', angle(50, 50, 5, 7, 3.5), 4.80), ('taper beam', beam(152, 89, 4.9, 8.3, 7.6, .14), None)):
            f = face(s); g = face([grown(s[0], 2)]); print('%-14s area %.2f cm2, ref %s, solid %s, grown by 2: %.2f' % (n, area(f)/100, cm2, ok(prism(f, (0, 0, 0), (1000, 0, 0))), area(g)/100))
    if part == 'node':
        import random; R = random.Random(5)
        for name, sec in [c for c in (('SHS 50', S50), ('CHS 48', C48), ('IPE 100', beam(100, 55, 4.1, 5.7, 7)), ('L 50', angle(50, 50, 5, 7, 3.5))) if c[0].startswith(sys.argv[2])]:
            for n in map(int, sys.argv[3:] or (3, 4, 6, 8)):
                dirs = []
                while len(dirs) < n:
                    v = [R.gauss(0, 1) for _ in range(3)]; l = math.sqrt(sum(c*c for c in v)); v = [c/l for c in v]
                    if all(sum(a*b for a, b in zip(v, w)) < math.cos(math.radians(35)) for w in dirs): dirs.append(v)
                far = [[700*c for c in d] for d in dirs]
                for way in ('order', 'mitre all'):
                    t = time.time(); made = []
                    for i in range(n):
                        if way == 'order':
                            s = prism(face(sec), (0, 0, 0), far[i], 60 if i == 0 else 0)
                            if i: s = far_piece(cut_all(s, [prism(cutter(sec), (0, 0, 0), far[j], 60 if j == 0 else 0) for j in range(i)]), far[i])
                        else:
                            s = prism(face(sec), (0, 0, 0), far[i], 60)
                            # One plane at a time, nearest neighbour first: all at once gave the same shapes and took up to 14 times as long.
                            for j in sorted((j for j in range(n) if j != i), key=lambda j: -sum(a*b for a, b in zip(dirs[i], dirs[j]))):
                                away = [(dirs[j][k]-dirs[i][k])/math.dist(dirs[i], dirs[j]) for k in range(3)]
                                s = far_piece(cut_all(s, [beyond((0, 0, 0), away)]), far[i])
                        made.append(s)
                    tt = T(t); ov = [overlap(made[i], made[j]) for i in range(n) for j in range(i)]
                    print('%-8s %d members %-9s %s valid %s, worst overlap %s mm3, apart %s, reach %s' % (name, n, way, tt, all(ok(s) == (1, True) for s in made), max(ov), max(min(gapof(made[i], made[j]) for j in range(n) if j != i) for i in range(n)), [round(vol(s)/area(face(sec))) for s in made]), flush=True)
    if part == 'cope':
        post = {'SHS 60': tube(60, 60, 4), 'CHS 60.3': round_tube(60.3, 5), 'IPE 200': beam(200, 100, 5.6, 8.5, 12), 'UPN 200': channel(200, 75, 8.5, 11.5, 11.5, 6, .08), 'L 80': angle(80, 80, 8, 10, 5)}
        rail = {'SHS 40': tube(40, 40, 3), 'IPE 100': beam(100, 55, 4.1, 5.7, 7), 'UPN 80': channel(80, 45, 6, 8, 8, 4, .08), 'L 50': angle(50, 50, 5, 7, 3.5), 'CHS 48': C48}
        for pn, ps in post.items():
            for rn, rs in rail.items():
                out = []
                for deg in (90, 45):
                    for gap in (0, 2):
                        far = (700*math.sin(math.radians(deg)), 700*math.cos(math.radians(deg)), 0); t = time.time()
                        P = prism(face(ps), (0, -500, 0), (0, 500, 0)); tool = prism(cutter(ps, gap), (0, -500, 0), (0, 500, 0))
                        r = cut_all(prism(face(rs), (0, 0, 0), far), [tool]); n = len(solids(r)); r = far_piece(r, far)
                        out.append('%d/%d %s v%d o%s d%s' % (deg, gap, T(t), ok(r) == (1, True), overlap(r, P), gapof(r, P)))
                print('%-8s onto %-8s' % (rn, pn), ' | '.join(out), flush=True)
    if part == 'speed':
        s2 = math.sqrt(.5)
        def piece(sec, L):
            return cut_all(prism(face(sec), (0, 0, 0), (0, 0, L), 60, 60, up=(0, 1, 0)), [beyond((0, 0, 0), (s2, 0, -s2)), beyond((0, 0, L), (s2, 0, s2))])
        for nm, sec in (('SHS 50x3', S50), ('CHS 48.3x3.2', C48), ('IPE 200', beam(200, 100, 5.6, 8.5, 12))):
            t = time.time(); t10 = [piece(sec, 500+50*i) for i in range(10)]; a = T(t); t = time.time()
            placed = [t10[i % 10].Moved(TopLoc_Location(place((i*100, 0, 0), (0, 1, 0), (1, 0, 0)))) for i in range(200)]; b = T(t)
            from OCC.Core.BRepMesh import BRepMesh_IncrementalMesh
            t = time.time(); [BRepMesh_IncrementalMesh(s, .2, False, .3, False) for s in placed]; c = T(t); t = time.time(); [piece(sec, 500+i) for i in range(40)]; d = (time.time()-t)*5
            assert all(ok(p) == (1, True) and abs(vol(p)/area(face(sec))-500-50*i) < 1e-3*(500+50*i)+30 for i, p in enumerate(t10))
            print('%-13s 10 kinds built %s, 200 placed %s, meshed %s; 200 all different %.1f s' % (nm, a, b, c, d), flush=True)
