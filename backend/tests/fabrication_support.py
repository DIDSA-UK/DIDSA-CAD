"""Frames for the fabrication tests, and what is asked of every one: sound solids that touch and do not run into each other."""

import itertools
import math

from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Common
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_SOLID
from OCC.Core.TopExp import TopExp_Explorer

from app.fabrication.build import build_frame
from app.fabrication.placement import MemberLine
from app.fabrication.section_shape import outline


def square(h, t, b=None):
    return outline("tube_rect", dict(h=h, b=b or h, t=t, ro=2 * t, ri=t))


def pipe(d, t):
    return outline("tube_round", dict(d=d, t=t))


SHS50, SHS40, RHS = square(50, 3), square(40, 3), square(100, 4, 50)
CHS48, CHS60 = pipe(48.3, 3.2), pipe(60.3, 5)
IPE100 = outline("beam", dict(h=100, b=55, tw=4.1, tf=5.7, r=7, slope=0))
IPE200 = outline("beam", dict(h=200, b=100, tw=5.6, tf=8.5, r=12, slope=0))
UPN80 = outline("channel", dict(h=80, b=45, tw=6, tf=8, r1=8, r2=4, slope=0.08))
UPN200 = outline("channel", dict(h=200, b=75, tw=8.5, tf=11.5, r1=11.5, r2=6, slope=0.08))
L50 = outline("angle", dict(h=50, b=50, t=5, r1=7, r2=3.5))
L80 = outline("angle", dict(h=80, b=80, t=8, r1=10, r2=5))
TEE = outline("tee", dict(h=60, b=60, tw=6, tf=7, r=6))
FLAT = outline("bar_rect", dict(h=10, b=50))


def sketch(points, lines, section, **more):
    """`points` {name: (x, y, z)}, `lines` {id: "AB"} or pairs of names: members of one sketch."""
    ends = {name: (points[pair[0]], points[pair[1]]) for name, pair in lines.items()}
    ends = {name: tuple(tuple(float(c) for c in p) for p in pair) for name, pair in ends.items()}
    everyone = tuple(ends.values())
    return [MemberLine(name, a, b, section, 7.85, sketch=everyone, **more) for name, (a, b) in ends.items()]


def member(name, a, b, section, **more):
    return MemberLine(name, tuple(map(float, a)), tuple(map(float, b)), section, more.pop("density", 7.85), **more)


def by_id(frame):
    return {one.id: one for one in frame.members}


def codes(frame):
    return sorted(note.code for note in frame.notes)


def volume(shape):
    found = GProp_GProps()
    brepgprop.VolumeProperties(shape, found)
    return found.Mass()


def middle(shape):
    found = GProp_GProps()
    brepgprop.VolumeProperties(shape, found)
    at = found.CentreOfMass()
    return at.X(), at.Y(), at.Z()


def box(shape):
    """x0, y0, z0, x1, y1, z1."""
    found = Bnd_Box()
    brepbndlib.AddOptimal(shape, found, False, False)
    return found.Get()


def overlap(one, other):
    if apart(box(one), box(other)):
        return 0.0
    return volume(BRepAlgoAPI_Common(one, other).Shape())


def apart(a, b, by=0.0):
    return any(a[k] > b[k + 3] + by or b[k] > a[k + 3] + by for k in range(3))


def distance(one, other):
    return BRepExtrema_DistShapeShape(one, other).Value()


def solids(shape):
    explorer, count = TopExp_Explorer(shape, TopAbs_SOLID), 0
    while explorer.More():
        count += 1
        explorer.Next()
    return count


def is_sound(frame, gap=0.0, touching=True):
    """Every body one valid solid, none running into another, and each touching one at least (or `gap` from it)."""
    for one in frame.members:
        assert solids(one.shape) == 1 and BRepCheck_Analyzer(one.shape).IsValid(), one.id
    for one, other in itertools.combinations(frame.members, 2):
        assert overlap(one.shape, other.shape) < 1, (one.id, other.id)
    if touching:
        for one in frame.members:
            near = [other for other in frame.members if other is not one and not apart(box(one.shape), box(other.shape), gap + 1)]
            assert near and min(distance(one.shape, other.shape) for other in near) < gap + 0.02, one.id
    return frame


def built(lines, choices=(), gap=0.0, **more):
    return is_sound(build_frame(lines, choices, gap), gap, **more)


# --- The frames of docs/fabrications-investigation.md, 4.1


def trestle(section):
    """900 legs at 75 degrees, two stretchers."""
    foot, h = 900 * math.cos(math.radians(75)), 900 * math.sin(math.radians(75))
    points = {"A": (-foot, 0, 0), "B": (foot, 0, 0), "T": (0, h, 0), "C": (-foot, 0, 700), "D": (foot, 0, 700), "U": (0, h, 700)}
    low = 150 / math.tan(math.radians(75))
    points |= {"E": (-foot + low, 150, 0), "F": (-foot + low, 150, 700), "G": (foot - low, 150, 0), "H": (foot - low, 150, 700)}
    lines = {"leg1": "AT", "leg2": "BT", "leg3": "CU", "leg4": "DU", "top": "TU", "low1": "EF", "low2": "GH"}
    return sketch(points, lines, section)


def table(section, rails=True):
    points = {}
    for n, (x, z) in zip("1234", ((0, 0), (1200, 0), (1200, 600), (0, 600))):
        points |= {f"b{n}": (x, 0, z), f"l{n}": (x, 150, z), f"t{n}": (x, 750, z)}
    lines = {f"leg{n}": (f"b{n}", f"t{n}") for n in "1234"}
    round_it = ("12", "23", "34", "41")
    lines |= {f"top{p}": (f"t{p[0]}", f"t{p[1]}") for p in round_it}
    if rails:
        lines |= {f"low{p}": (f"l{p[0]}", f"l{p[1]}") for p in round_it}
    return sketch(points, lines, section)


def portals(section, count=2):
    """12 m span, 4 m eaves, 5.5 m apex, `count` frames at 5 m, tied at the eaves and the apex."""
    points, lines = {}, {}
    for k in range(count):
        z = 5000 * k
        points |= {f"A{k}": (0, 0, z), f"B{k}": (0, 4000, z), f"C{k}": (6000, 5500, z), f"D{k}": (12000, 4000, z), f"E{k}": (12000, 0, z)}
        lines |= {f"{p}{q}{k}": (f"{p}{k}", f"{q}{k}") for p, q in ("AB", "BC", "CD", "DE")}
        if k:
            lines |= {f"{p}{k}": (f"{p}{k - 1}", f"{p}{k}") for p in "BCD"}
    return sketch(points, lines, section)


def platform(section):
    """3000 x 2000 x 2500, two joists, four knee braces."""
    points, lines = {}, {}
    for n, (x, z) in zip("1234", ((0, 0), (3000, 0), (3000, 2000), (0, 2000))):
        s = 1 if x == 0 else -1
        points |= {f"b{n}": (x, 0, z), f"t{n}": (x, 2500, z), f"k{n}": (x, 2100, z), f"h{n}": (x + 400 * s, 2500, z)}
        lines |= {f"post{n}": (f"b{n}", f"t{n}"), f"knee{n}": (f"k{n}", f"h{n}")}
    lines |= {f"top{p}": (f"t{p[0]}", f"t{p[1]}") for p in ("12", "23", "34", "41")}
    for k, x in enumerate((1000, 2000)):
        points |= {f"p{k}": (x, 2500, 0), f"q{k}": (x, 2500, 2000)}
        lines[f"joist{k}"] = (f"p{k}", f"q{k}")
    return sketch(points, lines, section)
