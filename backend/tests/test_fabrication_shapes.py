"""The outlines of sections (`app.fabrication.section_shape`): their sizes by hand, by formula and by the kernel."""

import math

import numpy as np
import pytest
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.fabrication.section_shape import InvalidSection, describe, outline

ROOT, PI = 1 - math.pi / 4, math.pi  # what a radius of 1 takes off, or fills in, at a right angle

# Each with its area by hand. The sizes are examples, not taken from a table.
SECTIONS = {
    "square tube": ("tube_rect", dict(h=50, b=50, t=3, ro=6, ri=3), 50**2 - 44**2 - 4 * ROOT * (6**2 - 3**2)),
    "rectangular tube": ("tube_rect", dict(h=100, b=50, t=4, ro=8, ri=4), 100 * 50 - 92 * 42 - 4 * ROOT * (8**2 - 4**2)),
    "sharp tube": ("tube_rect", dict(h=40, b=40, t=2, ro=0, ri=0), 40**2 - 36**2),
    "round tube": ("tube_round", dict(d=48.3, t=3.2), PI * (48.3 - 3.2) * 3.2),
    "angle": ("angle", dict(h=80, b=60, t=7, r1=8, r2=4), 80 * 7 + 53 * 7 + ROOT * (8**2 - 2 * 4**2)),
    "channel": ("channel", dict(h=200, b=75, tw=6, tf=12.5, r1=12, r2=0, slope=0), 200 * 6 + 2 * 69 * 12.5 + 2 * ROOT * 12**2),
    "beam": ("beam", dict(h=200, b=100, tw=5.6, tf=8.5, r=12, slope=0), 2 * 100 * 8.5 + 183 * 5.6 + 4 * ROOT * 12**2),
    "tee": ("tee", dict(h=80, b=100, tw=6, tf=8, r=5), 100 * 8 + 72 * 6 + 2 * ROOT * 5**2),
    "round bar": ("bar_round", dict(d=20), PI * 100),
    "flat": ("bar_rect", dict(h=10, b=50), 500),
}
SLOPED = {
    # With no radius the flanges are plain trapeziums: `tf` is half way along the width, or a quarter of the way in.
    "sloped channel": ("channel", dict(h=200, b=75, tw=8.5, tf=11.5, r1=0, r2=0, slope=0.08)),
    "sloped beam": ("beam", dict(h=152, b=89, tw=4.9, tf=8.3, r=0, slope=0.14)),
}


def by_kernel(made):
    face, found = made.face(), GProp_GProps()
    assert BRepCheck_Analyzer(face).IsValid()
    brepgprop.SurfaceProperties(face, found)
    at = found.CentreOfMass()
    return found.Mass(), (at.X(), at.Y())


def rect_loop(x0, y0, x1, y1):
    corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
    return [{"start": a, "end": b, "mid": None} for a, b in zip(corners, corners[1:] + corners[:1])]


@pytest.mark.parametrize("name", SECTIONS)
def test_area_by_hand_by_formula_and_by_the_kernel(name):
    shape, dims, area = SECTIONS[name]
    made = outline(shape, dims)
    kernel_area, kernel_centroid = by_kernel(made)
    assert made.area == pytest.approx(area, rel=1e-9)
    assert kernel_area == pytest.approx(area, rel=1e-7)
    assert made.centroid == pytest.approx(kernel_centroid, abs=1e-6)
    assert (made.height, made.width) == pytest.approx((dims.get("h", dims.get("d")), dims.get("b", dims.get("d"))))
    assert made.box[0] == pytest.approx(-made.box[2]) and made.box[1] == pytest.approx(-made.box[3])


def test_flanges_with_a_slope():
    shape, dims = SLOPED["sloped channel"]
    web, half, at_middle = 8.5, 75 / 2, 11.5
    # The flange runs from the web to the toe; its middle is (75 - 8.5) / 2 from the toe, nearer the toe than half way along the width: thinner.
    flange = (75 - web) * (at_middle - 0.08 * (half - (75 - web) / 2))
    assert outline(shape, dims).area == pytest.approx(200 * web + 2 * flange)
    shape, dims = SLOPED["sloped beam"]
    side = (89 - 4.9) / 2
    flange = side * (8.3 - 0.14 * (89 / 4 - side / 2))
    assert outline(shape, dims).area == pytest.approx(152 * 4.9 + 4 * flange)
    for shape, dims in SLOPED.values():
        made = outline(shape, {**dims, **({"r": 7.6} if "r" in dims else {"r1": 11.5, "r2": 6})})
        area, centroid = by_kernel(made)
        assert made.area == pytest.approx(area, rel=1e-7) and made.centroid == pytest.approx(centroid, abs=1e-6)


def test_centroids_by_hand():
    tee = outline("tee", dict(h=80, b=100, tw=6, tf=8, r=0))
    assert tee.centroid == pytest.approx((0, (800 * 36 + 432 * -4) / 1232))
    angle = outline("angle", dict(h=50, b=50, t=5, r1=0, r2=0))
    middle = (250 * 2.5 + 225 * 27.5) / 475 - 25
    assert angle.centroid == pytest.approx((middle, middle))


def test_anchors_are_laid_out_as_on_a_phone():
    anchors = outline("tee", dict(h=80, b=100, tw=6, tf=8, r=5)).anchors()
    assert anchors["1"] == (-50, 40) and anchors["3"] == (50, 40) and anchors["5"] == (0, 0) and anchors["8"] == (0, -40)
    assert "origin" not in anchors and anchors["centroid"][1] > 0
    with pytest.raises(InvalidSection) as refused:
        outline("bar_round", dict(d=20)).anchor("origin")
    assert refused.value.reason == "unknown_anchor"


@pytest.mark.parametrize("name", SECTIONS)
def test_growing_adds_the_same_width_everywhere(name):
    shape, dims, _ = SECTIONS[name]
    made = outline(shape, dims)
    grown = made.grown(2)
    area, _ = by_kernel(grown)
    assert len(grown.loops) == 1 and area == pytest.approx(grown.area, rel=1e-7)
    assert (grown.width, grown.height) == pytest.approx((made.width + 4, made.height + 4))
    points = grown.samples
    old = made.filled.samples
    nearest = np.sqrt(((points[:, None] - old[None]) ** 2).sum(axis=2)).min(axis=1)
    assert nearest.min() > 2 - 1e-6 and nearest.max() < 2 * math.sqrt(2) + 0.6  # 0.6: how far apart the samples are


def test_growing_closes_an_inner_corner_smaller_than_the_gap():
    beam = outline("beam", dict(h=100, b=55, tw=4, tf=6, r=3, slope=0)).grown(5)
    assert by_kernel(beam)[0] == pytest.approx(2 * 65 * 16 + (100 + 10 - 32) * 14)


def test_the_users_own_outline():
    # A flat with a half round end and a round hole, drawn away from the origin and clockwise.
    drawn = [
        {"start": [10, 10], "end": [10, 30], "mid": None},
        {"start": [10, 30], "end": [40, 30], "mid": None},
        {"start": [40, 30], "end": [40, 10], "mid": [50, 20]},
        {"start": [40, 10], "end": [10, 10], "mid": None},
    ]
    hole = [{"start": [23, 20], "end": [17, 20], "mid": [20, 23]}, {"start": [17, 20], "end": [23, 20], "mid": [20, 17]}]
    made = outline("own", {}, {"loops": [hole, drawn], "origin": [0, 0]})
    assert made.area == pytest.approx(600 + PI * 50 - PI * 9)
    assert by_kernel(made)[0] == pytest.approx(made.area)
    assert (made.width, made.height) == pytest.approx((40, 20))
    assert made.anchor("origin") == pytest.approx((-30, -20)) and made.anchor(7) == pytest.approx((-20, -10))
    again = outline("own", {}, {"loops": made.as_loops(), "origin": made.origin})
    assert again.key == made.key and again.origin == pytest.approx(made.origin)
    assert by_kernel(made.grown(2))[0] == pytest.approx(44 * 24 - (24**2 - PI * 12**2) / 2)
    assert made.mirrored.mirrored.key == made.key and made.mirrored.key != made.key


def test_growing_an_arc_that_meets_a_side_at_a_corner():
    # A half disc: both corners point out, and stay `by` from the old corner. A plate with a half round bite: both corners of the bite open.
    disc = [{"start": [20, 0], "end": [-20, 0], "mid": [0, 20]}, {"start": [-20, 0], "end": [20, 0], "mid": None}]
    made = outline("own", {}, {"loops": [disc]}).grown(3)
    assert by_kernel(made)[0] == pytest.approx(PI * 23**2 / 2 + 40 * 3 + 2 * PI * 9 / 4, rel=1e-6)
    bite = [
        {"start": [0, 0], "end": [100, 0], "mid": None},
        {"start": [100, 0], "end": [100, 50], "mid": None},
        {"start": [100, 50], "end": [70, 50], "mid": None},
        {"start": [70, 50], "end": [30, 50], "mid": [50, 30]},
        {"start": [30, 50], "end": [0, 50], "mid": None},
        {"start": [0, 50], "end": [0, 0], "mid": None},
    ]
    grown = outline("own", {}, {"loops": [bite]}).grown(3)
    assert by_kernel(grown)[0] == pytest.approx(grown.area)
    assert (grown.width, grown.height) == pytest.approx((106, 56))


@pytest.mark.parametrize(
    "shape, dims, own, reason",
    [
        ("hexagon", {}, None, "unknown_shape"),
        ("tube_round", dict(d=20), None, "missing_size"),
        ("tube_round", dict(d=20, t=-1), None, "size_not_positive"),
        ("tube_round", dict(d=20, t=10), None, "wall_too_thick"),
        ("tube_rect", dict(h=50, b=50, t=25, ro=0, ri=0), None, "wall_too_thick"),
        ("tube_rect", dict(h=50, b=50, t=3, ro=26, ri=3), None, "radius_too_large"),
        ("tube_rect", dict(h=50, b=50, t=1, ro=20, ri=0), None, "wall_too_thick"),
        ("beam", dict(h=100, b=50, tw=5, tf=50, r=0, slope=0), None, "wall_too_thick"),
        ("beam", dict(h=100, b=50, tw=5, tf=6, r=30, slope=0), None, "radius_too_large"),
        ("own", {}, None, "no_outline"),
        ("own", {}, {"loops": [rect_loop(0, 0, 10, 10)[:3]]}, "not_closed"),
        ("own", {}, {"loops": [rect_loop(0, 0, 10, 10), rect_loop(5, 5, 14, 9)]}, "hole_outside"),
        ("own", {}, {"loops": [[{"start": a, "end": b, "mid": None} for a, b in zip(z, z[1:] + z[:1])] for z in [[(0, 0), (9, 9), (9, 0), (0, 5)]]]}, "crosses_itself"),
    ],
)
def test_sizes_that_make_no_sense(shape, dims, own, reason):
    with pytest.raises(InvalidSection) as refused:
        outline(shape, dims, own)
    assert refused.value.reason == reason


def test_the_answer_for_the_catalogue():
    answer = describe("tube_round", dict(d=48.3, t=3.2))
    assert answer["kg_m_steel"] == pytest.approx(PI * 45.1 * 3.2 * 7.85e-3)
    assert [len(loop) for loop in answer["loops"]] == [2, 2] and set(answer["loops"][0][0]) == {"start", "end", "mid"}
    assert answer["centroid"] == [0, 0] and len(answer["anchors"]) == 10


@pytest.mark.parametrize(
    "name, ways",
    [("square tube", 8), ("rectangular tube", 4), ("angle", 1), ("channel", 2), ("beam", 4), ("tee", 2), ("flat", 4)],
)
def test_the_ways_a_section_lies_on_itself(name, ways):
    shape, dims, _ = SECTIONS[name]
    assert len(outline(shape, dims).symmetries) == ways
    equal = outline("angle", dict(h=50, b=50, t=5, r1=7, r2=3.5))
    assert len(equal.symmetries) == 2  # as it is, and mirrored in its diagonal


def test_an_area_that_only_touches_the_edge_of_a_round_section_still_meets_it():
    tube = outline("tube_round", {"d": 48.3, "t": 3.2})
    x0, y0, x1, y1 = tube.box
    assert tube.meets(np.array([(x0, y0), (x1, y0), (x1, y1), (x0, y1)]))
    assert not tube.meets(np.array([(-5, -5), (5, -5), (5, 5), (-5, 5)])) and not tube.meets(np.array([(30, 0), (40, 0), (40, 9)]))
