"""Members, joints and pieces (`app.fabrication`): lengths and volumes by hand, and no two members in one place."""

import itertools
import math
from dataclasses import replace

import numpy as np
import pytest
from tests.fabrication_support import (
    CHS48,
    CHS60,
    FLAT,
    IPE100,
    IPE200,
    L50,
    L80,
    RHS,
    SHS40,
    SHS50,
    TEE,
    UPN80,
    UPN200,
    box,
    built,
    by_id,
    codes,
    distance,
    member,
    middle,
    overlap,
    pipe,
    platform,
    portals,
    sketch,
    square,
    table,
    trestle,
)

from app.fabrication.build import BUILD_ERRORS, build_frame
from app.fabrication.layout import JointChoice
from app.fabrication.options import joint_options
from app.fabrication.section_shape import outline

O = (0, 0, 0)
RAILS = {"SHS": SHS40, "IPE": IPE100, "UPN": UPN80, "L": L50, "CHS": CHS48}
POSTS = {"SHS": square(60, 4), "CHS": CHS60, "IPE": IPE200, "UPN": UPN200, "L": L80}


def approx(value):
    return pytest.approx(value, abs=1e-3)


def joint(frame, *members):
    """The joint at which all of these meet."""
    return next(j for j in frame.joints if {end.split(":")[0] for end in j.ends} >= set(members))


def mitre(*ends, **more):
    return JointChoice(ends, "mitre", **more)


def through(*ends, order=None, **more):
    return JointChoice(ends, "through", order, **more)


# --- Two ends


@pytest.mark.parametrize("section, half", [(SHS50, 25), (CHS48, 24.15), (RHS, 50), (IPE200, 100), (UPN80, 40), (TEE, 30)])
def test_a_right_angled_mitre(section, half):
    frame = built(sketch({"A": O, "B": (1000, 0, 0), "C": (1000, -800, 0)}, {"rail": "AB", "post": "BC"}, section))
    rail, post = frame.members
    assert joint(frame, "rail", "post").kind == "mitre" and not frame.notes
    # Along the line of a section that is not the same above and below, what one side gains the other does not lose.
    above = section.centroid[1]
    assert rail.volume == approx(section.area * (1000 + above)) and post.volume == approx(section.area * (800 + above))
    assert (rail.length, post.length) == approx((1000 + half, 800 + half))
    assert rail.mass == approx(rail.volume * 7.85e-6)
    assert [end.cut for end in rail.ends] == ["square", "mitre"] and rail.ends[1].angle_deg == approx(45)
    assert rail.ends[1].plane_deg == approx(90)  # longest at the top


def test_a_corner_of_a_cube():
    frame = built(sketch({"O": O, "X": (1000, 0, 0), "Y": (0, 1000, 0), "Z": (0, 0, 1000)}, {"x": "OX", "y": "OY", "z": "OZ"}, SHS50), [mitre("x:a", "y:a", "z:a")])
    # A fibre begins as far along as the greater of its two distances from the line, one for each neighbour.
    points = np.random.default_rng(1).uniform(-25, 25, (400_000, 2))
    points = points[SHS50.holds(points)]
    for one in frame.members:
        assert one.volume / SHS50.area == pytest.approx(1000 - points.max(axis=1).mean(), abs=0.1)
        assert one.ends[0].cut == "compound" and one.ends[0].angle_deg == approx(45)


def test_unequal_tubes_are_not_mitred_by_themselves_and_warn_if_they_are():
    lines = sketch({"A": O, "B": (1000, 0, 0)}, {"big": "AB"}, SHS50) + sketch({"B": (1000, 0, 0), "C": (1000, 0, 800)}, {"small": "BC"}, SHS40)
    frame = built(lines)
    assert joint(frame, "big", "small").kind == "through" and joint(frame, "big", "small").order == ("big", "small")
    assert (by_id(frame)["big"].length, by_id(frame)["small"].length) == approx((1020, 775))
    chosen = built(lines, [mitre("big:b", "small:a")], touching=False)
    assert codes(chosen) == ["walls_do_not_meet"] and joint(chosen, "big", "small").chosen
    # 3 mm walls of 50 and of 45 overlap.
    lines[1] = member("small", (1000, 0, 0), (1000, 0, 800), square(45, 3))
    assert not built(lines, [mitre("big:b", "small:a")]).notes


def test_a_post_and_beam_mitre_whichever_comes_first():
    lines = sketch({"A": O, "B": (0, 2000, 0), "C": (3000, 2000, 0)}, {"post": "AB", "beam": "BC"}, IPE200)
    for given in (lines, lines[::-1]):
        frame = built(given)
        assert joint(frame, "post", "beam").kind == "mitre"
        assert frame.ups == {"post": (-1, 0, 0), "beam": (0, 1, 0)}
        assert (by_id(frame)["post"].length, by_id(frame)["beam"].length) == approx((2100, 3100))
    # Turned to stand along Z, as an upright member alone would, they are not alike.
    lines[0] = member("post", O, (0, 2000, 0), IPE200, up=(0, 0, 1))
    assert joint(built(lines), "post", "beam").kind == "through"


def test_flats_at_a_corner():
    """Lower than they are wide: the up of the post makes them one bent strip."""
    frame = built(sketch({"A": O, "B": (0, 500, 0), "C": (400, 500, 0)}, {"post": "AB", "beam": "BC"}, FLAT))
    assert joint(frame, "post", "beam").kind == "mitre"
    assert [one.length for one in frame.members] == [approx(505), approx(405)]
    assert box(frame.members[0].shape)[3] - box(frame.members[0].shape)[0] == approx(10)


@pytest.mark.parametrize("with_rail", [False, True])
def test_a_portal_frame_of_tees_has_its_flange_outside(with_rail):
    lines = {"left": "AB", "raft1": "BC", "raft2": "CD", "right": "ED"} | ({"rail": "AE"} if with_rail else {})
    points = {"A": O, "B": (0, 2000, 0), "C": (2000, 2500, 0), "D": (4000, 2000, 0), "E": (4000, 0, 0)}
    frame = built(sketch(points, lines, TEE))
    for corner in (("left", "raft1"), ("raft1", "raft2"), ("raft2", "right")):
        assert joint(frame, *corner).kind == "mitre"
    if with_rail:  # as every level member it has its flange up, here on the inside, so its own corners are not alike
        assert joint(frame, "left", "rail").kind == joint(frame, "rail", "right").kind == "through"
    assert middle(by_id(frame)["left"].shape)[0] < -5 and middle(by_id(frame)["right"].shape)[0] > 4005
    assert frame.ups["left"] == (-1, 0, 0) and frame.ups["right"] == (1, 0, 0)


def test_members_in_one_line_are_cut_square():
    frame = built(sketch({"A": O, "B": (500, 0, 0), "C": (1200, 0, 0)}, {"one": "AB", "two": "BC"}, SHS50))
    assert [one.length for one in frame.members] == [approx(500), approx(700)] and joint(frame, "one", "two").kind == "mitre"
    lines = [member("one", O, (500, 0, 0), SHS50), member("two", (500, 0, 0), (1200, 0, 0), square(100, 4))]
    frame = build_frame(lines)
    assert [one.length for one in frame.members] == [approx(500), approx(700)] and codes(frame) == ["walls_do_not_meet"]


# --- An end on a member


@pytest.mark.parametrize("post", POSTS)
@pytest.mark.parametrize("rail", RAILS)
def test_every_section_onto_every_other(post, rail):
    for angle in (90, 45):
        for gap in (0, 2):
            a = math.radians(angle)
            lines = [member("post", (0, -400, 0), (0, 400, 0), POSTS[post]), member("rail", O, (500 * math.sin(a), 500 * math.cos(a), 0), RAILS[rail])]
            for kind in (None, "cope"):
                frame = build_frame(lines, [JointChoice(("rail:a", "post:on"), kind)] if kind else [], gap)
                one, other = by_id(frame)["post"].shape, by_id(frame)["rail"].shape
                assert not frame.notes and overlap(one, other) < 0.5 and distance(one, other) == approx(gap)
                assert joint(frame, "rail", "post").kind == kind or not kind


@pytest.mark.parametrize("rail, post", [(SHS50, SHS50), (RHS, SHS50), (SHS40, SHS50), (CHS48, SHS50)])
def test_onto_a_flat_face_a_tube_is_cut_straight_however_wide(rail, post):
    frame = built([member("post", O, (0, 1000, 0), post), member("rail", (0, 500, 0), (800, 500, 0), rail)])
    assert joint(frame, "rail", "post").kind == "flat"
    one = by_id(frame)["rail"]
    assert one.length == approx(775) and one.volume == approx(rail.area * 775) and one.ends[0].cut == "square"


def round_onto_round(d, t, post):
    """The volume of a tube of 1000 from the axis of a round post, square to it, by adding up its fibres."""
    r = (np.arange(400) + 0.5) / 400 * t + d / 2 - t
    turn = (np.arange(720) + 0.5) / 720 * 2 * math.pi
    y = np.outer(r, np.cos(turn))
    starts = np.sqrt(np.maximum((post / 2) ** 2 - y**2, 0))
    return float(((1000 - starts) * r[:, None]).sum() * t / 400 * 2 * math.pi / 720)


@pytest.mark.parametrize("post", [CHS48, CHS60])
def test_a_round_tube_coped_onto_a_round_post(post):
    frame = built([member("post", (0, -300, 0), (0, 300, 0), post), member("rail", O, (1000, 0, 0), CHS48)])
    one = by_id(frame)["rail"]
    assert one.ends[0].cut == "cope" and one.ends[0].angle_deg == 0 and [end.is_plain for end in one.ends] == [False, True]
    assert one.volume == pytest.approx(round_onto_round(48.3, 3.2, post.width), rel=1e-6)
    assert one.length == approx(1000 - math.sqrt((post.width / 2) ** 2 - 24.15**2))


def test_a_beam_between_the_flanges_of_another_is_coped():
    post = member("post", (0, -500, 0), (0, 500, 0), IPE200, up=(1, 0, 0))
    into_the_web = built([post, member("rail", O, (0, 0, 800), IPE100)])
    # Against the web, the rail is no wider than the room between the flanges.
    assert joint(into_the_web, "rail", "post").kind == "flat"
    assert by_id(into_the_web)["rail"].length == approx(800 - 2.8)
    wide = built([post, member("rail", O, (0, 0, 800), IPE200, up=(1, 0, 0))])
    assert joint(wide, "rail", "post").kind == "cope" and by_id(wide)["rail"].length == approx(800 - 2.8)
    onto_the_flange = built([post, member("rail", O, (800, 0, 0), IPE200)])
    assert joint(onto_the_flange, "rail", "post").kind == "flat" and by_id(onto_the_flange)["rail"].length == approx(700)
    # A flat cut is not possible where it would run into the flanges, and a choice that cannot be made is told of.
    asked = built([post, member("rail", O, (0, 0, 800), IPE200, up=(1, 0, 0))], [JointChoice(("rail:a", "post:on"), "flat")])
    assert joint(asked, "rail", "post").kind == "cope" and codes(asked) == ["joint_fell_back"]
    assert "flat" not in joint(asked, "rail", "post").possible and not joint(asked, "rail", "post").chosen


def test_two_rails_on_one_side_of_a_post_are_cut_back_against_each_other():
    lines = [member("post", O, (0, 1000, 0), SHS50), member("rail", (0, 500, 0), (900, 500, 0), SHS50), member("brace", (0, 500, 0), (600, 1100, 0), SHS40)]
    frame = built(lines)
    assert by_id(frame)["rail"].length == approx(875)
    assert by_id(frame)["brace"].ends[0].cut == "compound"


def test_steel_drawn_along_its_top():
    """Beams whose tops are on the lines: the lines meet at a corner of the section, but its middle lands on the flat."""
    lines = sketch({"A": O, "B": (2000, 0, 0), "M": (1000, 0, 0), "N": (1000, 0, 900)}, {"main": "AB", "joist": "MN"}, RHS, anchor=2)
    frame = built(lines)
    assert joint(frame, "main", "joist").kind == "flat" and by_id(frame)["joist"].length == approx(875)
    assert box(by_id(frame)["joist"].shape)[4] == approx(0)


def test_a_rail_that_lies_on_top_is_not_cut():
    lines = [member("main", O, (2000, 0, 0), SHS50, anchor=2), member("over", (1000, 0, -500), (1000, 0, 500), SHS50, anchor=8)]
    frame = built(lines)
    assert len(frame.members) == 2 and [one.length for one in frame.members] == [approx(2000), approx(1000)]


# --- Several


def test_three_ends_go_in_the_usual_order():
    points = {"A": O, "B": (0, 1000, 0), "C": (1500, 1000, 0), "D": (0, 1000, 900)}
    lines = sketch(points, {"side": "BD", "beam": "BC", "post": "AB"}, SHS50)
    frame = built(lines)
    corner = joint(frame, "side", "beam", "post")
    assert (corner.kind, corner.order, corner.chosen) == ("through", ("post", "beam", "side"), False)
    assert [by_id(frame)[name].length for name in ("post", "beam", "side")] == [approx(1025), approx(1475), approx(875)]
    asked = built(lines, [through("side:a", "beam:a", "post:b", order=("side", "post", "beam"))])
    assert [by_id(asked)[name].length for name in ("post", "beam", "side")] == [approx(975), approx(1475), approx(925)]


def test_a_third_member_at_a_chosen_mitre_leaves_it_as_it_is():
    points = {"A": (0, 0, 0), "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1000, -700, 0)}
    choice = mitre("one:b", "two:a")
    before = by_id(built(sketch(points, {"one": "AB", "two": "BC"}, SHS50), [choice]))
    frame = built(sketch(points, {"one": "AB", "two": "BC", "leg": "DB"}, SHS50), [choice])
    after = by_id(frame)
    corner = joint(frame, "one", "two", "leg")
    assert corner.kind == "mitre" and corner.chosen and set(corner.ends) == {"one:b", "two:a", "leg:b"}
    for name in ("one", "two"):
        assert after[name].piece is before[name].piece
    assert after["leg"].length == approx(675) and after["leg"].ends[1].cut == "square"
    # Asked for again, it is for all three.
    three = built(sketch(points, {"one": "AB", "two": "BC", "leg": "DB"}, SHS50), [mitre("one:b", "two:a", "leg:b")])
    assert by_id(three)["leg"].length > 700


def test_two_choices_that_come_to_one_point():
    """The one with the most ends there counts, then the one with the larger share of its own, then the earlier."""
    points = {"A": (-800, 0, 0), "M": O, "B": (0, 0, 900), "C": (700, 0, 0), "D": (0, -600, 0)}
    lines = sketch(points, {"a": "AM", "b": "MB", "c": "MC", "d": "DM"}, SHS50)
    ab, cd = mitre("a:b", "b:a"), through("c:a", "d:b", order=("c", "d"))
    assert joint(built(lines, [ab, cd]), "a", "b").kind == "mitre"
    assert joint(built(lines, [cd, ab]), "a", "b").kind == "through"
    larger_share = joint(built(lines, [through("c:a", "d:b", "gone:a", order=("c", "d")), ab]), "a", "b")
    assert larger_share.kind == "mitre"
    most = joint(built(lines, [ab, through("b:a", "c:a", "d:b", order=("d", "c", "b"))]), "a", "b")
    assert most.kind == "through" and most.order == ("d", "c", "b")
    # One end alone is not enough for a choice to count.
    assert not joint(built(lines, [mitre("a:b", "gone:a")]), "a", "b").chosen


def test_a_choice_that_is_not_possible_any_more():
    frame = built(sketch({"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800)}, {"one": "AB", "two": "BC"}, SHS50), [JointChoice(("one:b", "two:a"), "flat")])
    assert joint(frame, "one", "two").kind == "mitre" and codes(frame) == ["joint_fell_back"]


# --- Crossings


def test_the_bigger_runs_through_at_a_crossing():
    big, small = member("big", (0, 0, -500), (0, 0, 500), RHS), member("small", (-600, 0, 0), (400, 0, 0), SHS50)
    frame = built([small, big])
    crossing = joint(frame, "big", "small")
    assert (crossing.kind, crossing.order) == ("through", ("big", "small")) and set(crossing.ends) == {"big:on", "small:on"}
    assert {one.id: one.length for one in frame.members} == {"small": approx(575), "small_2": approx(375), "big": approx(1000)}
    assert [one.line_ids for one in frame.members] == [("small",), ("small",), ("big",)]
    other = built([small, big], [through("big:on", "small:on", order=("small", "big"))])
    assert {one.id: one.length for one in other.members} == {"small": approx(1000), "big": approx(475), "big_2": approx(475)}
    left = build_frame([small, big], [JointChoice(("big:on", "small:on"), "open")])
    assert len(left.members) == 2


def test_an_end_at_a_crossing():
    lines = [
        member("post", (0, -500, 0), (0, 500, 0), SHS50),
        member("rail", (-500, 0, 0), (500, 0, 0), SHS50),
        member("side", O, (0, 0, 600), SHS50),
    ]
    frame = built(lines)
    assert sorted((one.id, round(one.length, 3)) for one in frame.members) == [("post", 1000), ("rail", 475), ("rail_2", 475), ("side", 575)]


def test_a_member_cut_in_three():
    lines = [member("long", O, (3000, 0, 0), SHS50)]
    lines += [member(f"post{k}", (1000 * k, -500, 0), (1000 * k, 500, 0), SHS50) for k in (1, 2)]
    frame = built(lines)
    assert [(one.id, round(one.length, 3)) for one in frame.members][:3] == [("long", 975), ("long_2", 950), ("long_3", 975)]


# --- Bends


def bent(radius, **more):
    return JointChoice(("one:b", "two:a"), "bend", None, radius, **more)


@pytest.mark.parametrize("section", [SHS50, CHS48, RHS, IPE100, UPN80, TEE, FLAT])
def test_two_lines_bent_into_one_piece(section):
    lines = sketch({"A": O, "B": (0, 1000, 0), "C": (800, 1000, 0)}, {"one": "AB", "two": "BC"}, section)
    frame = built(lines, [bent(200)], touching=False)
    (one,) = frame.members
    assert (one.id, one.line_ids) == ("one", ("one", "two")) and not frame.notes
    straight, turn = 600 + 800, math.pi / 2
    assert one.length == approx(straight + 200 * turn)
    # The centroid of a section that is not the same above and below goes round at a radius of its own (Pappus).
    assert one.volume == pytest.approx(section.area * (straight + (200 + section.centroid[1]) * turn), rel=1e-6)
    corner = joint(frame, "one", "two")
    assert (corner.kind, corner.radius, corner.chosen) == ("bend", 200, True)


def test_the_bend_of_the_sketch_is_made_without_a_choice():
    points, lines = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800)}, {"one": "AB", "two": "BC"}
    one, two = sketch(points, lines, SHS50)
    one, two = member("one", one.a, one.b, SHS50, bends=(None, 150)), member("two", two.a, two.b, SHS50, bends=(150, None))
    frame = built([one, two], touching=False)
    assert len(frame.members) == 1 and joint(frame, "one", "two").radius == 150 and not joint(frame, "one", "two").chosen
    assert len(built([one, two], [mitre("one:b", "two:a")]).members) == 2
    # With none in the sketch and none in the choice: three times the depth.
    assert joint(built(sketch(points, lines, SHS50), [bent(None)], touching=False), "one", "two").radius == approx(150)


def test_bends_that_cannot_be_made():
    points, lines = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800)}, {"one": "AB", "two": "BC"}
    for radius in (25, 900):
        frame = built(sketch(points, lines, SHS50), [bent(radius)])
        assert codes(frame) == ["bend_too_tight", "joint_fell_back"] and joint(frame, "one", "two").kind == "mitre"
    lines = sketch(points, lines, SHS50)
    lines[1] = member("two", lines[1].a, lines[1].b, SHS40)
    assert codes(built(lines, [bent(150)])) == ["joint_fell_back"]


def test_a_tube_bent_through_two_planes_and_a_post_beside_it():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 900, 0), "D": (1000, 900, 800), "E": (600, 0, 0), "F": (600, -500, 0)}
    choices = [bent(100), JointChoice(("two:b", "three:a"), "bend", None, 150)]
    for section in (SHS50, CHS48):
        frame = built(sketch(points, {"one": "AB", "two": "BC", "three": "CD", "leg": "EF"}, section), choices)
        tube, leg = frame.members
        assert tube.line_ids == ("one", "two", "three") and tube.length == approx(2700 - 2 * 250 + 250 * math.pi / 2)
        assert tube.volume == pytest.approx(section.area * tube.length, rel=1e-6)
        assert joint(frame, "one", "leg").kind == ("flat" if section is SHS50 else "cope")
    # It is named after its first line, wherever that is in it, and its section does not twist.
    lines = sketch(points, {"two": "BC", "one": "AB", "three": "CD"}, SHS50)
    assert built(lines, choices, touching=False).members[0].id == "two"


def test_a_third_end_at_a_bend():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1000, -600, 0)}
    frame = built(sketch(points, {"one": "AB", "two": "BC", "leg": "BD"}, CHS48), [bent(60)])
    assert len(frame.members) == 2 and joint(frame, "one", "leg").kind == "bend" and not frame.notes


@pytest.mark.parametrize("section", [SHS50, CHS48])
def test_a_ring_of_four_bends(section):
    points = {"A": O, "B": (900, 0, 0), "C": (900, 0, 600), "D": (0, 0, 600), "F": (450, 0, 0), "G": (450, -300, 0)}
    names = {"s1": "AB", "s2": "BC", "s3": "CD", "s4": "DA"}
    ends = [("s1", "s2"), ("s2", "s3"), ("s3", "s4"), ("s4", "s1")]
    choices = [JointChoice((f"{p}:b", f"{q}:a"), "bend", None, 100) for p, q in ends]
    (ring,) = built(sketch(points, names, section), choices, touching=False).members
    assert ring.length == approx(3000 - 800 + 200 * math.pi) and ring.volume == pytest.approx(section.area * ring.length, rel=1e-6)
    assert [end.cut for end in ring.ends] == ["square", "square"]
    # Drawn from another side it is the same piece; and a leg lands on it.
    turned = built(sketch(points, dict(list(names.items())[1:] + [("s1", "AB")]), section), choices, touching=False).members[0]
    assert turned.shape_key == ring.shape_key == ring.mirror_key
    with_leg = built(sketch(points, names | {"leg": "FG"}, section), choices)
    assert len(with_leg.members) == 2


# --- Where the section stands


@pytest.mark.parametrize("anchor", [*range(1, 10), "centroid"])
def test_every_anchor(anchor):
    x, y = L50.anchor(anchor)
    cx, cy = L50.centroid
    for turn, mirror, shift in ((0, False, (0, 0)), (90, False, (3, 0)), (0, True, (4, -5)), (30, True, (0, 2))):
        frame = build_frame([member("m", O, (0, 0, 1000), L50, anchor=anchor, turn=turn, mirror=mirror, shift=shift)])
        # Along Z the section's x runs along X, its y up.
        right, up = cx - x + shift[0], cy - y + shift[1]
        right = -right if mirror else right
        a = math.radians(turn)
        expected = (right * math.cos(a) - up * math.sin(a), right * math.sin(a) + up * math.cos(a), 500)
        assert middle(frame.members[0].shape) == approx(expected)
        assert frame.members[0].volume == approx(L50.area * 1000)


def test_a_line_turned_to_run_along_its_stored_up():
    line = member("m", O, (10, 1000, 0), IPE100, up=(0, 1, 0))
    frame = build_frame([line])
    assert codes(frame) == ["turned_over"] and frame.ups == {"m": (0, 1, 0)}
    assert box(frame.members[0].shape)[5] == approx(50)  # the height along Z, as for any upright member alone
    leaned = build_frame([member("m", O, (400, 1000, 0), IPE100, up=(0, 0, 1))])
    assert not leaned.notes and box(leaned.members[0].shape)[5] == approx(50)


def test_a_member_too_short_for_its_joints_still_has_a_body():
    lines = [member("a", (0, -500, 0), (0, 500, 0), RHS), member("b", (60, -500, 0), (60, 500, 0), RHS), member("stub", O, (60, 0, 0), SHS50)]
    frame = build_frame(lines)
    assert len(frame.members) == 3 and "shorter_than_section" in codes(frame)


def test_sharp_corners_and_members_alone():
    a = math.radians(15)
    lines = sketch({"A": O, "B": (2000, 0, 0), "C": (2000 * math.cos(a), 2000 * math.sin(a), 0)}, {"one": "AB", "two": "AC"}, SHS50)
    frame = built(lines + [member("alone", (0, 0, 5000), (0, 0, 6000), SHS50)], touching=False)
    assert codes(frame) == ["member_touches_nothing", "sharp_corner", "sharp_corner"]
    tip = 25 / math.tan(a / 2)
    assert by_id(frame)["one"].length == approx(2000 + tip) or by_id(frame)["one"].length == approx(2000 - tip)


# --- Whole frames


@pytest.mark.parametrize("section", [SHS50, CHS48])
@pytest.mark.parametrize("frame", [trestle, table, portals, platform])
def test_the_frames_of_the_investigation(frame, section):
    lines = frame(section)
    made = built(lines)
    assert not made.notes and len(made.members) == len(lines)
    half = section.width / 2
    lengths = {one.id: one.length for one in made.members}
    square_cut = section is SHS50
    if frame is trestle:
        # The top runs from outside to outside; a leg ends on the floor, cut square, and at the top goes by the usual order.
        assert joint(made, "leg1", "leg2", "top").order == ("leg1", "leg2", "top")
    if frame is table:
        assert joint(made, "leg1", "top12", "top41").order == ("leg1", "top12", "top41")
        assert lengths["leg1"] == approx(750 + half)
        if square_cut:
            assert lengths["top12"] == lengths["low12"] == approx(1150) and lengths["top23"] == lengths["low23"] == approx(550)
    if frame is portals:
        assert joint(made, "AB0", "BC0", "B1").order == ("AB0", "BC0", "B1")
        if square_cut:
            assert lengths["B1"] == approx(4950)
    if frame is platform and square_cut:
        assert lengths["joist0"] == approx(1950) and lengths["top12"] == approx(2950)
        assert joint(made, "post1", "knee1").kind == "flat"


def way(round_y, up):
    a, b = math.radians(round_y), math.radians(up)
    return math.cos(b) * math.cos(a), math.sin(b), math.cos(b) * math.sin(a)


@pytest.mark.parametrize(
    "ends, passes, gap",
    [
        # A round tube cut by two flats, of which the first only touches the edge of its section.
        ([(240, -45, CHS48), (120, 30, CHS48), (195, 45, SHS50), (195, 0, CHS48), (45, -60, IPE100)], False, 0),
        # Open sections that go past what they are coped to, where another cope must not be left out for it.
        ([(15, 0, TEE), (30, -30, FLAT), (285, 0, TEE)], True, 2),
    ],
)
def test_corners_that_once_came_out_wrong(ends, passes, gap):
    """Found by trying many at random."""
    lines = [member(f"m{i}", O, tuple(600 * c for c in way(a, b)), section) for i, (a, b, section) in enumerate(ends)]
    if passes:
        lines[0] = member("m0", tuple(-c for c in lines[0].b), lines[0].b, lines[0].outline)
    assert not built(lines, gap=gap).notes


def test_a_channel_cut_in_two_by_an_end_and_in_an_order():
    """The same plane is asked for twice at its end, and has to stay once."""
    ends = [(210, -60, UPN80), (0, 90, L50), (315, -30, RHS), (330, 30, TEE)]
    lines = [member(f"m{i}", O, tuple(600 * c for c in way(a, b)), section) for i, (a, b, section) in enumerate(ends)]
    lines[0] = member("m0", tuple(-c for c in lines[0].b), lines[0].b, UPN80)
    lines = [replace(line, sketch=tuple((one.a, one.b) for one in lines)) for line in lines]
    assert not built(lines, [through("m0:on", "m1:a", "m2:a", "m3:a")]).notes


# --- Pieces that are the same


@pytest.mark.parametrize("section", [SHS50, CHS48])
def test_the_pieces_of_a_table_are_found_to_be_alike(section):
    made = by_id(built(table(section)))
    for names in (("leg1", "leg3"), ("leg2", "leg4"), ("top12", "top34"), ("top23", "top41"), ("low12", "low34"), ("low23", "low41")):
        one, other = (made[name] for name in names)
        assert one.shape_key == other.shape_key and one.piece is other.piece
        assert one.shape.IsPartner(other.shape) and not one.shape.IsSame(other.shape)
    assert made["leg1"].shape_key != made["top12"].shape_key != made["top23"].shape_key
    if section is SHS50:
        assert len({made[f"leg{n}"].shape_key for n in "1234"}) == 1
        assert made["top12"].shape_key == made["low12"].shape_key


@pytest.mark.parametrize("rail", [SHS40, CHS48, IPE100])
def test_rails_between_flat_posts_are_alike_and_between_round_ones_are_not(rail):
    def between(one, other):
        """A rail of 800 clear between two posts, and one between two others."""
        lines = []
        for z, post in ((0, one), (3000, other)):
            half = post.width / 2
            lines += [member(f"p{z}", (-half, -500, z), (-half, 500, z), post), member(f"q{z}", (800 + half, -500, z), (800 + half, 500, z), post)]
            lines.append(member(f"rail{z}", (-half, 0, z), (800 + half, 0, z), rail))
        made = by_id(built(lines))
        return made["rail0"], made["rail3000"]

    flat = between(square(60, 4), square(100, 5))
    assert flat[0].length == approx(800) and flat[0].shape_key == flat[1].shape_key
    coped = between(CHS60, pipe(88.9, 4))
    assert coped[0].shape_key != coped[1].shape_key


def test_left_and_right_hand_pieces():
    """Two braces cut on the skew at one end and leaning at the other: mirror images, which no turning lays on each other."""

    def brace(sign, section):
        a = (0, 0, 0)
        lines = [
            member("floor", (-500, 0, 0), (500, 0, 0), square(60, 4)),
            member("wall", (300, 700, sign * 600 - 400), (300, 700, sign * 600 + 400), square(60, 4)),
            member("brace", a, (300, 700, sign * 600), section),
        ]
        return by_id(built(lines))["brace"]

    for section in (SHS40, CHS48):
        left, right = brace(1, section), brace(-1, section)
        assert left.length == approx(right.length) and left.shape_key != right.shape_key
        assert left.mirror_key == right.shape_key and right.mirror_key == left.shape_key
    plain = built([member("m", O, (0, 0, 700), SHS40)], touching=False).members[0]
    assert plain.mirror_key == plain.shape_key


def test_a_piece_is_the_same_whichever_way_it_is_drawn_and_turned():
    corner = JointChoice(("one:b", "two:a"), "mitre")
    keys = set()
    for section, turn in ((SHS50, 0), (SHS50, 90), (SHS50, 180)):
        for flip in (False, True):
            a, b = ((1000, 0, 0), O) if flip else (O, (1000, 0, 0))
            one = member("one", a, b, section, turn=turn)
            two = member("two", (1000, 0, 0), (1000, 0, 700), section)
            choice = JointChoice(("one:a", "two:a"), "mitre") if flip else corner
            keys.add(by_id(built([one, two], [choice]))["one"].shape_key)
    assert len(keys) == 1
    # A mirrored angle is the same bar turned end for end.
    plain, mirrored = (build_frame([member("m", O, (0, 0, 900), L50, mirror=m)]).members[0] for m in (False, True))
    assert plain.shape_key == mirrored.shape_key and plain.piece is mirrored.piece


# --- Gaps


@pytest.mark.parametrize("section", [SHS50, CHS48])
def test_a_gap_for_the_weld(section):
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (500, 0, 0), "E": (500, 0, 600)}
    lines = sketch(points, {"one": "AB", "two": "BC", "leg": "DE"}, section)
    frame = built(lines, gap=2)
    made = by_id(frame)
    assert made["one"].volume == approx(section.area * (1000 - math.sqrt(2)))
    if section is SHS50:
        assert made["leg"].length == approx(573)
    own = by_id(built(lines, [mitre("one:b", "two:a", gap=0)], gap=2, touching=False))
    assert own["one"].volume == approx(section.area * 1000)
    assert joint(frame, "one", "leg").gap == 2


# --- Options


def test_the_joints_that_are_possible_at_a_corner():
    lines = table(SHS50)
    options = joint_options(lines, [], 0, ("leg1:b", "top12:a", "top41:b"))
    assert [(option.kind, option.in_force) for option in options] == [("mitre", False)] * 4 + [("through", True), ("open", False)]
    assert [len(option.ends) for option in options] == [3, 2, 2, 2, 3, 3]
    for option in options:
        assert {name for name, _ in option.bodies} == {"leg1", "top12", "top41"}
        for _, shape in option.bodies:
            x0, y0, z0, x1, y1, z1 = box(shape)
            assert max(x1 - x0, y1 - y0, z1 - z0) < 200
    two = joint_options(lines[:5], [], 0, ("leg1:b", "top12:a"))
    assert [(option.kind, option.order) for option in two] == [
        ("mitre", None),
        ("through", ("leg1", "top12")),
        ("through", ("top12", "leg1")),
        ("bend", None),
        ("open", None),
    ]
    assert two[0].in_force and len(two[3].bodies) == 1
    onto = joint_options(lines, [], 0, ("low12:a", "low41:b", "leg1:on"))
    assert [(option.kind, option.in_force) for option in onto][:1] == [("mitre", False)]
    assert {option.kind for option in onto} >= {"flat", "cope", "open"}
    assert joint_options(lines, [], 0, ("leg1:b", "gone:a")) == []


@pytest.mark.parametrize("before", [[], "open", "through"])
@pytest.mark.parametrize("section", [SHS50, CHS48])
def test_two_mitred_and_the_third_run_into_them(section, before):
    """What needs no end cap: whatever was chosen for the corner before, and with nothing left open."""
    lines = sketch({"A": O, "B": (1000, 0, 0), "C": (0, 0, 800), "D": (0, -600, 0)}, {"one": "AB", "two": "AC", "leg": "DA"}, section)
    ends = ("one:a", "two:a", "leg:b")
    choices = [JointChoice(ends, before, ("one", "two", "leg") if before == "through" else None)] if before else []
    pairs = [option for option in joint_options(lines, choices, 0, ends) if option.kind == "mitre" and len(option.ends) == 2]
    assert {frozenset(option.ends) for option in pairs} == {frozenset(pair) for pair in itertools.combinations(ends, 2)}
    frame = built(lines, [mitre("one:a", "two:a")])
    made = by_id(frame)
    assert not frame.notes and joint(frame, "one", "two", "leg").kind == "mitre"
    assert made["one"].ends[0].cut == made["two"].ends[0].cut == "mitre"
    assert made["one"].volume == approx(section.area * 1000) and made["two"].volume == approx(section.area * 800)
    assert made["leg"].volume < section.area * 599  # cut back against them
    (now,) = (option for option in joint_options(lines, [mitre("one:a", "two:a")], 0, ends) if option.in_force)
    assert set(now.ends) == {"one:a", "two:a"}


def test_only_a_pair_that_fits_is_offered_to_be_mitred():
    points = {"A": O, "B": (1000, 0, 0), "C": (0, 0, 800), "D": (0, -600, 0)}
    lines = sketch(points, {"one": "AB", "two": "AC"}, SHS50) + sketch(points, {"leg": "DA"}, SHS40)
    options = joint_options(lines, [], 0, ("one:a", "two:a", "leg:b"))
    assert [set(option.ends) for option in options if option.kind == "mitre" and len(option.ends) == 2] == [{"one:a", "two:a"}]


def test_where_no_pair_fits_all_stay_offered_once_one_is_chosen():
    points = {"A": O, "B": (1000, 0, 0), "C": (0, 0, 800), "D": (0, -600, 0)}
    lines = sketch(points, {"one": "AB"}, SHS50) + sketch(points, {"two": "AC"}, SHS40) + sketch(points, {"leg": "DA"}, UPN200)
    for chosen in ([], [mitre("one:a", "two:a")]):
        options = joint_options(lines, chosen, 0, ("one:a", "two:a", "leg:b"))
        assert len([option for option in options if option.kind == "mitre" and len(option.ends) == 2]) == 3


def test_options_beside_a_bend_and_at_a_crossing():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (500, -400, 0), "E": (500, 400, 0)}
    lines = sketch(points, {"one": "AB", "two": "BC", "post": "DE"}, CHS48)
    choices = [bent(100)]
    (name,) = {name for option in joint_options(lines, choices, 0, ("one:b", "two:a")) if option.in_force for name, _ in option.bodies}
    assert name == "one_2"  # as in the frame: the post cuts it in two
    crossing = joint_options(lines, choices, 0, ("one:on", "post:on"))
    assert [option.kind for option in crossing] == ["through", "through", "open"]
    assert sorted(len(option.bodies) for option in crossing) == [2, 3, 3]


# --- What the review of this code found


def test_a_member_cut_in_two_on_the_skew_has_halves_that_keep_apart():
    way60 = (math.cos(math.radians(45)) * math.cos(math.radians(60)), math.sin(math.radians(45)), math.cos(math.radians(45)) * math.sin(math.radians(60)))
    for post, rail in ((UPN80, UPN80), (UPN80, IPE100), (UPN200, UPN200), (L80, L50)):
        lines = [
            member("p", (-500, 0, 0), (500, 0, 0), post),
            member("q", tuple(-500 * c for c in way60), tuple(500 * c for c in way60), rail),
        ]
        built(lines)


def test_a_bend_that_another_member_meets_is_not_made():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (920, 0, 0), "E": (920, 400, 0), "F": (600, 0, 0), "G": (600, 400, 0)}
    corner = [bent(250)]
    near = built(sketch(points, {"one": "AB", "two": "BC", "leg": "DE"}, SHS50), corner)
    assert codes(near) == ["bend_too_tight", "joint_fell_back"] and joint(near, "one", "two").kind == "mitre"
    clear = built(sketch(points, {"one": "AB", "two": "BC", "leg": "FG"}, SHS50), corner)
    assert not clear.notes and joint(clear, "one", "two").kind == "bend"
    crossing = [member("post", (920, -400, 0), (920, 400, 0), RHS)]
    assert "bend_too_tight" in codes(built(sketch(points, {"one": "AB", "two": "BC"}, SHS50) + crossing, corner))


@pytest.mark.parametrize("rail", [SHS40, CHS48, FLAT])
def test_a_rail_in_the_plane_of_a_face_is_as_long_whichever_way_the_corner_stands(rail):
    lengths = set()
    for degrees in range(0, 360, 5):
        c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
        turned = lambda x, y, z: (x * c - z * s, y, x * s + z * c)
        post = member("post", turned(0, -300, 0), turned(0, 300, 0), SHS50, up=turned(0, 0, 1), anchor=2)
        frame = build_frame([post, member("rail", O, turned(800, 0, 0), rail)])
        lengths.add(round(by_id(frame)["rail"].length, 3))
    assert len(lengths) == 1


def test_a_groove_that_the_gap_closes():
    half = 20
    side = lambda a, b, mid=None: {"start": a, "end": b, "mid": mid}
    shallow = [
        side((-half, -half), (half, -half)),
        side((half, -half), (half, half)),
        side((half, half), (2, half)),
        side((2, half), (-2, half), (0, half - 2)),
        side((-2, half), (-half, half)),
        side((-half, half), (-half, -half)),
    ]
    deep = shallow[:3] + [side((2, half), (2, 5)), side((2, 5), (-2, 5), (0, 3)), side((-2, 5), (-2, half))] + shallow[4:]
    flat = shallow[:3] + [side((1, half), (1, 5)), side((1, 5), (-1, 5)), side((-1, 5), (-1, half))] + shallow[4:]
    flat[2], flat[-2] = side((half, half), (1, half)), side((-1, half), (-half, half))
    for loop in (shallow, deep, flat):
        own = outline("own", {}, {"loops": [loop], "origin": (0, 0)})
        assert own.grown(2.5).area == approx(45 * 45)
        frame = built([member("post", (0, -300, 0), (0, 300, 0), own), member("rail", O, (0, 0, 500), CHS48)], gap=2.5, touching=False)
        assert len(frame.members) == 2 and not frame.notes


def test_a_cope_that_the_kernel_cannot_make_becomes_a_flat_cut(monkeypatch):
    """Among them ends whose only cuts are copes and the middles those go with."""
    from app.fabrication import build
    from app.fabrication.joints import Cope

    def fails(cut):
        raise RuntimeError("the kernel")

    lines = [
        member("a", O, (700, 300, 0), square(60, 4)),
        member("b", O, (0, 500, 500), SHS50),
        member("c", (-500, 0, 200), (500, 0, -200), SHS50),
        member("d", O, (-300, -500, 100), IPE200),
        member("e", O, (-200, 100, 600), CHS48),
    ]
    build._pieces.clear()
    monkeypatch.setattr(build, "_tool", fails)
    try:
        frame = build_frame(lines)
    finally:
        build._pieces.clear()
    assert "joint_fell_back" in codes(frame) and all(one.volume > 1000 for one in frame.members)
    assert not any(isinstance(cut, Cope) for one in frame.members for cut in one.piece.start_cuts + one.piece.end_cuts)


def test_a_coped_piece_is_known_wherever_the_seam_of_the_round_post_lies():
    lines = [
        member("post", (0, -300, 0), (0, 300, 0), CHS60),
        member("right", O, (600, 0, 0), SHS40),
        member("left", O, (-600.01, 0, 0), SHS40),
    ]
    made = by_id(built(lines))
    assert made["left"].shape_key == made["right"].shape_key
    for turn in (0, 23, 71, 133, 200):
        pair = []
        for sign in (1, -1):
            lines = [member("post", (0, -300, 0), (0, 300, 0), CHS60, turn=turn), member("brace", O, (500, 350, sign * 200), SHS40)]
            pair.append(by_id(build_frame(lines))["brace"])
        assert pair[0].mirror_key == pair[1].shape_key


def test_an_end_at_the_corner_of_a_bent_tube():
    """Its length, and which hand it has: measured on the solid."""
    lines = sketch({"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1500, 300, -300)}, {"one": "AB", "two": "BC", "leg": "DB"}, CHS48)
    leg = by_id(built(lines, [bent(100)]))["leg"]
    size = math.dist((1000, 0, 0), (1500, 300, -300))
    way = [c / size for c in (500, 300, -300)]
    from OCC.Core.gp import gp_Ax3, gp_Dir, gp_Pnt, gp_Trsf
    from OCC.Core.TopLoc import TopLoc_Location

    along = gp_Trsf()
    along.SetTransformation(gp_Ax3(gp_Pnt(1000, 0, 0), gp_Dir(*way)))
    x = box(leg.shape.Moved(TopLoc_Location(along)))
    assert leg.length == pytest.approx(x[5] - x[2], abs=0.02) and x[2] < -10

    keys = []
    for sign in (1, -1):
        points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1400, sign * 300, -200)}
        lines = sketch(points, {"one": "AB", "two": "BC", "leg": "DB"}, CHS48)
        lines.append(member("wall", (1400, sign * 300, -600), (1400, sign * 300, 300), square(60, 4)))
        one = by_id(built(lines, [bent(100)]))["leg"]
        keys.append((one.shape_key, one.mirror_key))
    assert keys[0] == keys[1][::-1] and keys[0][0] != keys[0][1]


def test_a_second_bent_tube_at_a_bent_corner_has_its_true_length():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1500, 0, -500), "E": (1500, 600, -500)}
    lines = sketch(points, {"one": "AB", "two": "BC", "three": "BD", "four": "DE"}, CHS48)
    frame = built(lines, [bent(100), JointChoice(("three:b", "four:a"), "bend", radius=150)])
    piece = by_id(frame)["three"]
    drawn = math.dist(points["B"], points["D"]) + 600 - 2 * 150 + 150 * math.pi / 2
    assert drawn + 5 < piece.length < drawn + 80  # it runs on into the inside of the bend


@pytest.mark.parametrize("anchor", [4, 5, 6])
def test_a_ring_opened_at_a_crossing_has_its_true_length(anchor):
    points = {"A": O, "B": (900, 0, 0), "C": (900, 0, 600), "D": (0, 0, 600)}
    lines = sketch(points, {"s1": "AB", "s2": "BC", "s3": "CD", "s4": "DA"}, CHS48)
    names = ("s1", "s2", "s3", "s4")
    corners = [JointChoice((f"{p}:b", f"{q}:a"), "bend", radius=100) for p, q in zip(names, names[1:] + names[:1])]
    post = member("post", (300, -300, 0), (300, 300, 0), CHS60, anchor=anchor)
    ring = by_id(built([*lines, post], corners))["s1"]
    round_it = 3000 - 800 + 200 * math.pi
    assert ring.length == approx(round_it - 2 * math.sqrt((60.3 / 2) ** 2 - 24.15**2))


def test_a_leg_that_stands_on_a_ring_touches_it():
    points = {"A": O, "B": (900, 0, 0), "C": (900, 0, 600), "D": (0, 0, 600)}
    lines = sketch(points, {"s1": "AB", "s2": "BC", "s3": "CD", "s4": "DA"}, SHS50)
    names = ("s1", "s2", "s3", "s4")
    corners = [JointChoice((f"{p}:b", f"{q}:a"), "bend", radius=100) for p, q in zip(names, names[1:] + names[:1])]
    leg = member("leg", (300, 0, 0), (700, 0, -500), SHS50, shift=(0, 50))
    assert not built([*lines, leg], corners).notes


def test_which_bend_gives_way():
    points = {"A": O, "B": (0, 0, 800), "C": (1000, 0, 800), "D": (1000, 0, 0)}
    lines = sketch(points, {"one": "AB", "two": "BC", "three": "CD"}, SHS50)
    first, second = (lambda r: JointChoice(("one:b", "two:a"), "bend", radius=r)), JointChoice(("two:b", "three:a"), "bend", radius=100)
    frame = built(lines, [first(1200), second])
    assert joint(frame, "one", "two").kind == "mitre" and joint(frame, "two", "three").kind == "bend"
    assert [note.ends for note in frame.notes if note.code == "bend_too_tight"] == [("one:b", "two:a")]
    points |= {"C": (280, 0, 800), "D": (280, 0, 0)}
    for anchor in (4, 5, 6):  # inside the line, on it, outside it: with no radius given, there is always one that fits
        lines = sketch(points, {"one": "AB", "two": "BC", "three": "CD"}, SHS50, anchor=anchor)
        frame = built(lines, [first(None), JointChoice(("two:b", "three:a"), "bend")], touching=False)
        assert {j.kind for j in frame.joints} == {"bend"} and not frame.notes


def test_a_turn_that_is_nearly_none():
    plain, other = (build_frame([member("m", O, (500, 0, 0), RHS, turn=turn)]).members[0] for turn in (0, -1e-15))
    assert box(plain.shape) == pytest.approx(box(other.shape))


def test_the_option_in_force_is_how_the_corner_is_made():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1000, -700, 0)}
    lines = sketch(points, {"one": "AB", "two": "BC", "leg": "DB"}, SHS50)
    for choice in (mitre("one:b", "two:a"), through("one:b", "two:a")):
        options = joint_options(lines, [choice], 0, ("one:b", "two:a", "leg:b"))
        (now,) = (option for option in options if option.in_force)
        assert now.kind == choice.kind and set(now.ends) == set(choice.ends)
        assert (options[0] is now) == (choice.kind == "through")  # of two mitred there is an option anyway
    sharp = sketch({"A": (600, 0, 0), "B": O, "C": (600 * math.cos(0.26), 0, 600 * math.sin(0.26))}, {"one": "AB", "two": "BC"}, SHS50)
    (now,) = (option for option in joint_options(sharp, [], 0, ("one:b", "two:a")) if option.in_force)
    assert {note.code for note in now.notes} == {"sharp_corner"}


@pytest.mark.parametrize("section", [SHS50, CHS48])
def test_a_rail_that_goes_straight_on_past_a_bend(section):
    keys = set()
    for far, build in ((500, built), (700, build_frame)):
        points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (1000 + far, 0, 0), "E": (1000 + far, 0, 600)}
        lines = sketch(points, {"one": "AB", "two": "BC", "on": "BD"}, section)
        on = by_id(build(lines, [bent(100)]))["on"]
        assert on.length == pytest.approx(box(on.shape)[3] - box(on.shape)[0], abs=0.1)
        keys.add(on.shape_key)
        lines = sketch(points, {"one": "AB", "two": "BC", "on": "BD", "end": "DE"}, section)
        on = by_id(build_frame(lines, [bent(100), JointChoice(("on:b", "end:a"), "bend", radius=150)]))["on"]
        assert far + 600 - 300 + 150 * math.pi / 2 < on.length < far + 700 - 300 + 150 * math.pi / 2
    assert len(keys) == 2
    assert all(option.bodies for option in joint_options(lines, [bent(100)], 0, ("one:b", "two:a", "on:a")))


def test_a_rail_cut_in_two_by_a_thin_web_lies_flat_on_both_sides():
    lines = [member("post", (0, -300, 0), (0, 300, 0), IPE200), member("rail", (-500, 0, -289), (500, 0, 289), SHS40)]
    made = built(lines)
    for one in made.members[1:]:
        side = one.ends[1] if one.id == "rail" else one.ends[0]
        assert side.cut != "compound"
    skew = math.tan(math.atan2(289, 500))
    web = built([member("web", (0, -300, 0), (0, 300, 0), outline("bar_rect", {"h": 300, "b": 6})), lines[1]])
    halves = [one for one in web.members if one.id.startswith("rail")]
    assert [end.cut for one in halves for end in one.ends] == ["square", "mitre", "mitre", "square"]
    assert halves[0].length == approx(math.hypot(500, 289) - 3 / math.cos(math.atan(skew)) + 20 * skew)


def test_options_know_of_members_elsewhere():
    points = {"A": O, "B": (1000, 0, 0), "C": (1000, 0, 800), "D": (920, 0, 0), "E": (920, 400, 0)}
    lines = sketch(points, {"one": "AB", "two": "BC", "leg": "DE"}, SHS50)
    options = joint_options(lines, [bent(250)], 0, ("one:b", "two:a"))
    assert [option.kind for option in options if option.in_force] == ["mitre"] and "bend" not in {option.kind for option in options}
    (bend,) = (option for option in joint_options(lines, [], 0, ("one:b", "two:a")) if option.kind == "bend")
    assert bend.radius < 60  # no radius asked for: what there is room for
    for shift in ((0, 0), (0, 200)):  # a rail through the bend, and one that passes beside it
        rail = member("rail", (920, 0, -300), (920, 0, 300), SHS50, shift=shift)
        frame = build_frame([*lines[:2], rail], [bent(250)])
        assert joint(frame, "one", "two").kind == ("bend" if shift[1] else "mitre")
    beside = joint_options([*lines[:2], rail], [], 0, ("one:on", "rail:on"))
    assert sum(option.in_force for option in beside) == 1


def test_a_free_bend_is_not_made_smaller_for_one_that_goes():
    points = {"A": O, "B": (0, 0, 800), "C": (450, 0, 800), "D": (450, 0, 1450), "E": (1250, 0, 1450)}
    lines = sketch(points, {"one": "AB", "two": "BC", "three": "CD", "four": "DE"}, SHS50)
    ends = (("one:b", "two:a"), ("two:b", "three:a"), ("three:b", "four:a"))
    frame = build_frame(lines, [JointChoice(pair, "bend", radius=r) for pair, r in zip(ends, (None, 400, 300))])
    assert [j.radius for j in frame.joints] == [approx(150), None, 300]


def test_a_piece_of_which_nothing_is_left_is_a_failure_that_callers_catch():
    """An upright post and a leaning one cross a rail in all but the same place: its middle piece is 0.003 mm long and cut away."""
    rail = member("rail", O, (1000, 0, 0), SHS40)
    upright, leaning = member("one", (500, 0.009, -500), (500, 0.009, 500), RHS), member("two", (500, -300.006, -500), (500, 299.994, 500), RHS)
    with pytest.raises(BUILD_ERRORS):
        build_frame([upright, leaning, rail])
