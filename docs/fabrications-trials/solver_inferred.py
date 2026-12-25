"""Do inferred 3D relations fight with the shared coordinates of a plane or an axis? And the form that does not.
py-slvs results: 0 solved, 5 over-defined (redundant). Lengths in mm. Run: /opt/tools/cad-env/bin/python solver_inferred.py"""
import math
from sk3 import *

NORMAL = {0: (0.5, 0.5, 0.5, 0.5), 1: (math.sqrt(.5), -math.sqrt(.5), 0, 0), 2: (1, 0, 0, 0)}  # workplane square to X, Y, Z

def wp(y, ax):
    o = y.addPoint3dV(0, 0, 0, group=F)
    return y.addWorkplane(o, y.addNormal3dV(*NORMAL[ax], group=F), group=F)

def flat(sk, *pts):
    """The axis whose coordinate all these points share, or None."""
    for a in range(3):
        if len({sk.root((p, a)) for p in pts}) == 1:
            return a

def smart(kind, *pts):
    """Same relation, written in the plane (one equation, not two) when its points already share a coordinate."""
    def f(y, ph, L, s):
        a = flat(s, *pts); w = wp(y, a) if a is not None else 0
        if kind == 'par': y.addParallel(L(*pts[:2]), L(*pts[2:]), wrkpln=w, group=G)
        if kind == 'on': y.addPointOnLine(ph[pts[0]], L(*pts[1:]), wrkpln=w, group=G)
        if kind == 'mid': y.addMidPoint(ph[pts[0]], L(*pts[1:]), wrkpln=w, group=G)
        if kind == 'perp': y.addPerpendicular(L(*pts[:2]), L(*pts[2:]), wrkpln=w, group=G)
    return f

def show(t, s):
    r = s.solve(); print(f'{t:66} result {r[0]}  freedoms {r[1]}  {r[2]} ms'); return r

def trestle(plane=True):
    s = Sk(); s.pt('a', 0, 0, 0, True); s.pt('b', 240, 860, 0); s.pt('c', 470, 4, 0); s.pt('p', 60, 245, 0); s.pt('q', 400, 240, 0)
    if plane:
        for k in 'bcpq': s.share('a', k, [2])
    s.share('a', 'c', [1]); s.along('p', 'q', 0); return s

for name, on_ in (('plain', on), ('written in the plane', lambda *a: smart('on', *a))):
    s = trestle(); s.eq = [dist('a', 'b', 900), eql('a', 'b', 'b', 'c'), dist('a', 'c', 466), on_('p', 'a', 'b'), on_('q', 'b', 'c'), dist('a', 'p', 250)]
    r = show(f'trestle, stretcher ends on both legs, {name}', s)
    if r[0] == 0:
        print('   b', [round(v, 2) for v in s.pts['b']], 'p', [round(v, 2) for v in s.pts['p']], 'q', [round(v, 2) for v in s.pts['q']])
        s.eq[0] = dist('a', 'b', 1200); show('   legs 900 -> 1200', s); print('   stretcher still level and on the legs:', abs(s.pts['p'][1] - s.pts['q'][1]) < 1e-6, [round(v, 2) for v in s.pts['q']])

def pair(plane, square=False):
    s = Sk(); s.pt('a', 0, 0, 0, True); s.pt('b', 500, 300, 0); s.pt('c', 0, 400, 5 if not plane else 0); s.pt('d', *((290, -90) if square else (520, 690)), 0 if plane else 9)
    if plane:
        for k in 'bcd': s.share('a', k, [2])
    return s
for plane in (True, False):
    for kind, raw in (('par', par), ('perp', perp)):
        w = 'on one plane' if plane else 'free in space'
        s = pair(plane, kind == 'perp'); s.eq = [raw('a', 'b', 'c', 'd')]; show(f'{kind} {w}, plain', s)
        s = pair(plane, kind == 'perp'); s.eq = [smart(kind, 'a', 'b', 'c', 'd')]; show(f'{kind} {w}, chosen form', s)
s = pair(True); s.pt('m', 250, 160, 0); s.share('a', 'm', [2]); s.eq = [mid('m', 'a', 'b')]; show('middle of a line, on one plane, plain', s)
s = pair(True); s.pt('m', 250, 160, 0); s.share('a', 'm', [2]); s.eq = [smart('mid', 'm', 'a', 'b')]; show('middle of a line, on one plane, chosen form', s)

# lined up with a point off the plane: takes two coordinates from it, third from the plane
s = Sk(); s.pt('o', 0, 0, 0, True); s.pt('far', 800, 700, -900); s.pt('e', 790, 690, 0); s.share('o', 'e', [2]); s.share('far', 'e', [0, 1])
s.eq = [proj('o', 'far', 0, 1000)]; show('end in line with a point behind the plane', s); print('   end', [round(v, 2) for v in s.pts['e']], 'follows X 800 -> 1000')

# every table: a pulled copy shares two coordinates with its original; three dimensions drive all of it
s = Sk(); H = {'a': (0, 0, 0), 'b': (0, 750, 0), 'c': (1200, 750, 0), 'd': (1200, 0, 0)}
for k, v in H.items(): s.pt(k, *v, fixed=k == 'a')
s.along('a', 'b', 1); s.along('b', 'c', 0); s.along('c', 'd', 1); s.share('a', 'd', [1])
for k, v in H.items(): s.pt(k + '2', v[0], v[1], -600); s.along(k, k + '2', 2)
for k in 'bcd': s.share('a2', k + '2', [2])
s.eq = [proj('a', 'b', 1, 750), proj('b', 'c', 0, 1200), proj('a', 'a2', 2, 600)]; show('table: goal post pulled back, 3 sizes', s)
s.eq[0] = proj('a', 'b', 1, 900); show('   height 750 -> 900', s); print('   all tops 900, all feet 0:', all(abs(s.pts[k][1] - (900 if k[0] in 'bc' else 0)) < 1e-6 for k in s.pts))

# mirror about a middle that is itself driven: two shared coordinates and one equation (the middle stays the middle)
s = Sk(); s.pt('o', 0, 0, 0, True); s.pt('e', 0, 4000, 0); s.pt('x', 6000, 5500, 0); s.pt('e2', 12000, 4000, 0); s.pt('m', 6000, 4000, 0)
s.along('o', 'e', 1); s.share('o', 'x', [2]); s.share('e', 'e2', [1, 2]); s.share('e', 'm', [1, 2]); s.share('x', 'm', [0])
def mirrored(y, ph, L, s): # along X only: one equation
    y.addEqualLength(L('e', 'm'), L('m', 'e2'), group=G)
s.eq = [proj('o', 'e', 1, 4000), proj('e', 'x', 0, 6000), proj('e', 'x', 1, 1500), mirrored]; show('half portal mirrored', s)
s.eq[1] = proj('e', 'x', 0, 7500); show('   half span 6000 -> 7500', s); print('   far eaves X', round(s.pts['e2'][0], 2), 'should be 15000')

# rafter slope as an angle from level: the same frame at several sizes, in mm and in units of its own size
print()
def slope(size, scale):
    k = size / scale; s = Sk(); s.pt('e', 0, 0, 0, True); s.pt('x', k, .25 * k, 0); s.pt('h', k, 0, 0); s.share('e', 'x', [2]); s.share('e', 'h', [1, 2]); s.share('x', 'h', [0])
    s.eq = [proj('e', 'x', 0, k), ang('e', 'x', 'e', 'h', 15)]; r = s.solve(); return r[0], abs(s.pts['x'][1] * scale - size * math.tan(math.radians(15))) < 1e-3
def square(size, scale):
    k = size / scale; s = Sk(); s.pt('a', 0, 0, 0, True); s.pt('b', k, .5 * k, .1 * k); s.pt('c', -.45 * k, k, .2 * k); s.eq = [dist('a', 'b', k), dist('a', 'c', k), perp('a', 'b', 'a', 'c')]; r = s.solve()
    return r[0], abs(sum(p * q for p, q in zip(s.pts['b'], s.pts['c']))) / k / k < 1e-6
print('size mm            ' + ''.join(f'{n:>12}' for n in (10, 100, 1000, 3000, 6000, 12000, 40000)))
for name, f in (('slope 15', slope), ('perpendicular', square)):
    print(f'{name:14} in mm', ''.join(f'{str(f(n, 1)):>12}' for n in (10, 100, 1000, 3000, 6000, 12000, 40000)))
    print(f'{name:14} scaled', ''.join(f'{str(f(n, n)):>11}' for n in (10, 100, 1000, 3000, 6000, 12000, 40000)))
