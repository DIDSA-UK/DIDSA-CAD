"""The steps of `app.sketch3d`: the investigation's four frames made by them, changing sizes, copying, deleting (brief A)."""

import dataclasses
import itertools
import math
import random
import time

import numpy as np
import pytest

from app.sketch3d.models import ORIGIN, Bend3D, Line3D, PlaneAt, Point3D, PointAt, Sketch3D, Sketch3DError
from app.sketch3d.solver import Problem
from app.sketch3d.steps import edit, solve
from app.sketch3d.validate import check_state
from tests.sketch3d_support import A_CORNER, A_PLANE, from_line, line, made, near, places, point, rel, set_size, size, then


def refusal(answer, *steps) -> dict:
    before = places(answer.state)
    with pytest.raises(Sketch3DError) as refused:
        edit(answer.state, list(steps))
    assert places(answer.state) == before
    return refused.value.detail


def at_place(answer, *place) -> str:
    """The point there."""
    (found,) = [i for i, p in places(answer.state).items() if near(p, place)]
    return found


def same_places(got, wanted) -> bool:
    left = list(wanted)
    for p in got:
        if (match := next((q for q in left if near(p, q)), None)) is None:
            return False
        left.remove(match)
    return not left


def pull(line_ids, axis, distance, copies=1, join=True):
    return {"op": "pull", "line_ids": line_ids, "axis": axis, "distance": distance, "copies": copies, "join": join}


def mirror(line_ids, axis, **about):
    return {"op": "mirror", "line_ids": line_ids, "axis": axis, **about}


def flat(*ids):
    return [rel(f"flat_{i}", "same", ["origin", i], axes="z", inferred=True) for i in ids]


# The four frames.

TRESTLE = [
    point("b", 240, 860, 0), point("c", 470, 4, 0), point("p", 60, 245, 0), point("q", 400, 240, 0),
    line("leg1", "origin", "b"), line("leg2", "b", "c"), line("bar", "p", "q"), *flat("b", "c", "p", "q"),
    rel("floor", "same", ["origin", "c"], axes="y", inferred=True), rel("level", "same", ["p", "q"], axes="y", inferred=True),
    rel("on1", "on_line", ["p"], ["leg1"], inferred=True), rel("on2", "on_line", ["q"], ["leg2"], inferred=True),
    rel("legs", "equal", lines=["leg1", "leg2"]),
]  # fmt: skip


def test_trestle():
    # On the plane 4 points have 8 freedoms. Floor, level, on the legs twice, equal legs: 5. Three are left for three sizes.
    drawn = made(*TRESTLE)
    assert drawn.freedoms == 3
    answer = then(drawn, size("leg", "length", 900, lines=["leg1"]), size("foot", "slope", 75, lines=["leg1"], plane="front"),
                  size("up", "along", 250, ["origin", "p"], axis="y"))  # fmt: skip
    assert answer.freedoms == 0 and answer.free_point_ids == []

    def right(a, leg, foot, up):
        x, y = leg * math.cos(math.radians(foot)), leg * math.sin(math.radians(foot))
        at = places(a.state)
        assert near(at["b"], (x, y, 0)) and near(at["c"], (2 * x, 0, 0))
        assert near(at["p"], (up * x / y, up, 0)) and near(at["q"], (2 * x - up * x / y, up, 0))

    right(answer, 900, 75, 250)
    for leg, foot, up in ((1200, 75, 250), (1200, 60, 250), (1200, 60, 40), (9000, 60, 4000), (300, 85, 10)):
        answer = then(answer, set_size("up", 5), set_size("leg", leg), set_size("foot", foot))
        answer = then(answer, set_size("up", up))
        right(answer, leg, foot, up)
    assert refusal(then(answer, set_size("up", 250)), set_size("foot", 90))["reason"] == "use_relation"


def table() -> object:
    """A goal post pulled back, and four rails between its legs."""
    goal = made(
        point("b", 0, 740, 0), point("c", 1190, 740, 0), point("d", 1190, 0, 0),
        line("l1", "origin", "b"), line("l2", "b", "c"), line("l3", "c", "d"),
        rel("up", "same", ["origin", "b"], axes="xz", inferred=True), rel("top", "same", ["b", "c"], axes="yz", inferred=True),
        rel("down", "same", ["c", "d"], axes="xz", inferred=True), rel("floor", "same", ["origin", "d"], axes="y", inferred=True),
        size("h", "length", 750, lines=["l1"]), size("w", "length", 1200, lines=["l2"]),
    )  # fmt: skip
    return then(goal, pull(["l1", "l2", "l3"], "z", -600))


def test_table():
    answer = table()
    # Two goal posts of three lines, and the two corners joined; the feet are loose ends.
    assert len(answer.state.lines) == 8 and len(answer.state.points) == 7
    assert answer.freedoms == 0 and len(answer.state.sizes) == 3  # "a table is 3 sizes and nothing else"
    (depth,) = [s for s in answer.state.sizes if s.id not in ("h", "w")]
    assert depth.id in answer.made[0] and depth.axis == "z" and depth.value == 600

    legs = [("origin", "b"), (at_place(answer, 0, 0, -600), at_place(answer, 0, 750, -600)),
            (at_place(answer, 1200, 0, -600), at_place(answer, 1200, 750, -600)), ("d", "c")]  # fmt: skip
    names = {frozenset((li.a, li.b)): li.id for li in answer.state.lines}
    steps = [size("low", "along", 150, ["origin", "k0"], axis="y")]
    for n, (foot, top) in enumerate(legs):
        x, _, z = places(answer.state)[foot]
        steps.insert(n, point(f"k{n}", x, 150, z))
        steps.append(rel(f"on{n}", "on_line", [f"k{n}"], [names[frozenset((foot, top))]], inferred=True))
        if n:
            steps.append(rel(f"level{n}", "same", [f"k{n - 1}", f"k{n}"], axes="y", inferred=True))
    steps += [line(f"rail{n}", f"k{n}", f"k{(n + 1) % 4}") for n in range(4)]
    answer = then(answer, *steps)
    assert len(answer.state.lines) == 12 and answer.freedoms == 0 and answer.dropped == []

    for height, width, deep, low in ((900, 1200, 600, 150), (900, 300, 600, 150), (900, 5, 2000, 899), (400, 3000, 10, 1)):
        answer = then(answer, set_size("low", low), set_size("h", height), set_size("w", width), set_size(depth.id, deep))
        corners = {(x, y, z) for x in (0, width) for y in (0, height, low) for z in (0, -deep)}
        assert same_places(places(answer.state).values(), corners)


def half_portal() -> object:
    # Post 2 + rafter 3: the eave is over the foot (1 left), the ridge is on the plane (2 left). Three sizes: none left.
    return made(
        point("e", 0, 3900, 0), point("r", 5800, 5400, 0), line("post", "origin", "e"), line("rafter", "e", "r"),
        rel("up", "same", ["origin", "e"], axes="xz", inferred=True), rel("flat", "same", ["origin", "r"], axes="z", inferred=True),
        size("eaves", "length", 4000, lines=["post"]), size("half", "along", 6000, ["e", "r"], axis="x"),
        size("rise", "along", 1500, ["e", "r"], axis="y"),
    )  # fmt: skip


def test_portal():
    """Half a frame, mirrored about its ridge, and pulled into five."""
    half = half_portal()
    assert half.freedoms == 0
    whole = then(half, mirror(["post", "rafter"], "x", point_id="r"))
    assert whole.freedoms == 0 and len(whole.state.lines) == 4 and len(whole.state.points) == 4
    assert at_place(whole, 12000, 4000, 0) and at_place(whole, 12000, 0, 0)

    ids = [li.id for li in whole.state.lines]
    five = then(whole, pull(ids, "z", -5000, copies=4))
    # Five frames of four lines, and both eaves and the ridge joined four times: 32, as in the investigation.
    assert len(five.state.lines) == 32 and five.freedoms == 0 and len(five.state.sizes) == 4
    (bay,) = five.state.sizes[3:]
    five = then(five, set_size("half", 7500), set_size(bay.id, 6000), set_size("rise", 900), set_size("eaves", 5000))
    wanted = {(x, y, -6000.0 * n) for n in range(5) for x, y in ((0, 0), (0, 5000), (7500, 5900), (15000, 5000), (15000, 0))}
    assert same_places(places(five.state).values(), wanted)


def test_platform():
    """A box without its bottom, two joists, and a knee brace at 45 degrees at each leg."""
    start = made({"op": "box", "at": "origin", "width": 3000, "depth": 2000, "height": 2500, "feet": False})
    assert start.freedoms == 0 and len(start.state.lines) == 8 and len(start.state.points) == 7
    line_of = {frozenset((places(start.state)[li.a], places(start.state)[li.b])): li.id for li in start.state.lines}
    front = line_of[frozenset(((0, 2500, 0), (3000, 2500, 0)))]
    back = line_of[frozenset(((0, 2500, 2000), (3000, 2500, 2000)))]
    steps = [{"op": "split", "line_id": front, "parts": 3}, {"op": "split", "line_id": back, "parts": 3}]
    answer = then(start, *steps)
    assert answer.freedoms == 0 and answer.dropped == []
    steps = [line(f"joist{n}", at_place(answer, x, 2500, 0), at_place(answer, x, 2500, 2000)) for n, x in enumerate((1000, 2000))]
    for n, (x, z, turn) in enumerate(((0, 0, 1), (3000, 0, -1), (0, 2000, 1), (3000, 2000, -1))):
        leg, beam = line_of[frozenset(((x, 0, z), (x, 2500, z)))], (front if z == 0 else back)
        top = at_place(answer, x, 2500, z)
        steps += [
            point(f"low{n}", x, 1950, z), point(f"high{n}", x + turn * 480, 2500, z), line(f"knee{n}", f"low{n}", f"high{n}"),
            rel(f"leg{n}", "on_line", [f"low{n}"], [leg], inferred=True), rel(f"beam{n}", "on_line", [f"high{n}"], [beam], inferred=True),
            size(f"down{n}", "along", 500, [top, f"low{n}"], axis="y"), size(f"at{n}", "slope", 45, lines=[f"knee{n}"], plane="front"),
        ]  # fmt: skip
    answer = then(answer, *steps)
    assert len(answer.state.lines) == 14 and answer.freedoms == 0
    width = next(s.id for s in answer.state.sizes if s.axis == "x")
    height = next(s.id for s in answer.state.sizes if s.axis == "y" and s.value == 2500)
    depth = next(s.id for s in answer.state.sizes if s.axis == "z")
    for w, h, d in ((6000, 2500, 2000), (1200, 3000, 900), (40000, 900, 5)):
        answer = then(answer, set_size(width, w), set_size(height, h), set_size(depth, d))
        at = places(answer.state)
        assert near(at["high1"], (w - 500, h, 0)) and near(at["low3"], (w, h - 500, d)) and near(at["high2"], (500, h, d))
        joists = [li for li in answer.state.lines if li.id.startswith("joist")]
        assert sorted(at[li.a][0] for li in joists) == pytest.approx([w / 3, 2 * w / 3])


# Changing a size.


def test_a_brace_follows_a_width_from_1500_to_5():
    answer = made(
        point("b", 1500, 0, 0), point("c", 1400, 800, 0), line("beam", "origin", "b"), line("post", "b", "c"),
        line("brace", "origin", "c"), rel("x", "same", ["origin", "b"], axes="yz"), rel("y", "same", ["b", "c"], axes="xz"),
        size("w", "length", 1500, lines=["beam"]), size("at", "slope", 30, lines=["brace"], plane="front"),
    )  # fmt: skip
    assert answer.freedoms == 0
    for w in (1500, 300, 5, 900, 40000, 5):
        answer = then(answer, set_size("w", w))
        assert near(places(answer.state)["c"], (w, w * math.tan(math.radians(30)), 0), 1e-5)


def test_a_change_that_a_straight_solve_gets_wrong_goes_in_stages():
    """Three legs of 1000 on a 900 mm triangle, brought down to 525 (the least is 519.6): the top must not fall through the floor."""
    r = 900 / math.sqrt(3)
    feet = [(r * math.cos(a), 0, r * math.sin(a)) for a in (0.2, 0.2 + 2 * math.pi / 3, 0.2 + 4 * math.pi / 3)]
    steps = [point(f"f{n}", *f) for n, f in enumerate(feet)] + [point("top", 3, 800, 4)]
    steps += [rel(f"pin{n}", "pinned", [f"f{n}"]) for n in range(3)] + [line(f"leg{n}", f"f{n}", "top") for n in range(3)]
    steps += [size(f"s{n}", "length", 1000, lines=[f"leg{n}"]) for n in range(3)]
    answer = made(*steps)
    for leg in (525, 5000, 520, 1000, 519.7):
        answer = then(answer, *(set_size(f"s{n}", leg) for n in range(3)))
        assert near(places(answer.state)["top"], (0, math.sqrt(leg**2 - r**2), 0), 1e-4)
    detail = refusal(answer, *(set_size(f"s{n}", 519) for n in range(3)))
    assert detail["type"] == "cannot_solve" and {"s0", "s1", "s2"} <= set(detail["blamed"]) and "index" not in detail


def _corners(answer) -> list[float]:
    """The signed volume at every three lines that meet, as a share of a cube of their lengths."""
    at, meeting = places(answer.state), {}
    for li in answer.state.lines:
        meeting.setdefault(li.a, []).append(li.b)
        meeting.setdefault(li.b, []).append(li.a)
    found = []
    for corner in sorted(meeting):
        ends = sorted(meeting[corner])[:3]
        if len(ends) == 3:
            u, v, w = ([p - q for p, q in zip(at[e], at[corner])] for e in ends)
            volume = sum(u[n] * (v[(n + 1) % 3] * w[(n + 2) % 3] - v[(n + 2) % 3] * w[(n + 1) % 3]) for n in range(3))
            found.append(volume / (math.hypot(*u) * math.hypot(*v) * math.hypot(*w)))
    return found


def test_500_random_changes_never_turn_a_corner_over():
    """Two pyramids on one base, one up and one down, held by lengths alone, with drags in between."""
    random_ = random.Random(3)
    steps = [point("b", 1000, 0, 0), point("c", 450, 0, 900), point("up", 480, 700, 300), point("down", 500, -650, 280)]
    steps += [rel("x", "same", ["origin", "b"], axes="yz"), rel("floor", "same", ["origin", "c"], axes="y")]
    ends = [("origin", "b"), ("b", "c"), ("c", "origin"), *((f, t) for t in ("up", "down") for f in ("origin", "b", "c"))]
    steps += [line(f"l{n}", a, b) for n, (a, b) in enumerate(ends)]
    drawn = made(*steps)
    lengths = [math.dist(places(drawn.state)[a], places(drawn.state)[b]) for a, b in ends]
    answer = then(drawn, *(size(f"s{n}", "length", v, lines=[f"l{n}"]) for n, v in enumerate(lengths)))
    assert answer.freedoms == 0
    signs = [math.copysign(1, v) for v in _corners(answer)]
    solved = refused = 0
    for _ in range(500):
        n = random_.randrange(len(ends))
        try:
            if random_.random() < 0.1:
                step = {"op": "move", "points": {random_.choice(("up", "down")): [random_.uniform(-900, 900) for _ in range(3)]}}
            else:
                step = set_size(f"s{n}", lengths[n] * random_.uniform(0.45, 1.9))
            answer = edit(answer.state, [step])
            solved += 1
        except Sketch3DError as error:
            assert error.type == "cannot_solve"
            refused += 1
        assert [math.copysign(1, v) for v in _corners(answer)] == signs
    assert solved > 150 and refused > 20  # both really happened


def _tower(points: int) -> list[dict]:
    """A skew tower of tetrahedra: every new point is held by three lengths."""
    at = [(0.0, 0.0, 0.0), (1000.0, 0.0, 0.0), (500.0, 0.0, 800.0)]
    ends = [(0, 1), (1, 2), (0, 2)]
    while len(at) < points:
        n = len(at)
        a, b, c = at[n - 3 :]
        u, v = [q - p for p, q in zip(a, b)], [q - p for p, q in zip(a, c)]
        up = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]]
        at.append(tuple((p + q + r) / 3 - 800 * w / math.hypot(*up) for p, q, r, w in zip(a, b, c, up)))
        ends += [(n - 3, n), (n - 2, n), (n - 1, n)]
    name = lambda n: f"n{n}" if n else "origin"  # noqa: E731
    steps = [point(name(n), *p) for n, p in enumerate(at) if n]
    steps += [line(f"l{n}", name(a), name(b)) for n, (a, b) in enumerate(ends)]
    steps += [rel("x", "same", ["origin", "n1"], axes="yz"), rel("floor", "same", ["origin", "n2"], axes="y")]
    return steps + [size(f"s{n}", "length", math.dist(at[a], at[b]), lines=[f"l{n}"]) for n, (a, b) in enumerate(ends)]


def test_300_members():
    answer = made(*_tower(102))
    assert len(answer.state.lines) == 300 and answer.freedoms == 0
    took = []
    for value in (1010, 1100, 960):
        begin = time.perf_counter()
        edit(answer.state, [set_size("s150", value)])
        took.append(time.perf_counter() - begin)
    print("300 members, one size changed:", [f"{t * 1000:.0f} ms" for t in took])
    assert min(took) < 2  # measured 50 to 70 ms; the target is 500 ms, and a busy CI machine is not held to it


def test_more_than_1000_lines_is_refused():
    row = [
        step for n in range(1, 1002) for step in (point(f"p{n}", n, n % 2, 0), line(f"l{n}", f"p{n - 1}" if n > 1 else "origin", f"p{n}"))
    ]
    with pytest.raises(Sketch3DError) as refused:
        edit(Sketch3D(), row)
    assert refused.value.detail == {"type": "sketch_too_large"}


# Pull, mirror, split, box.


def goal(*more):
    return made(
        point("b", 0, 700, 0), point("c", 900, 850, 0), point("d", 900, 0, 0),
        line("l1", "origin", "b"), line("l2", "b", "c"), line("l3", "c", "d"), *flat("b", "c", "d"), *more,
    )  # fmt: skip


@pytest.mark.parametrize("join", [True, False])
def test_pull_five_copies(join):
    start = goal()
    answer = then(start, pull(["l1", "l2", "l3"], "z", 400, copies=5, join=join))
    assert len(answer.state.points) == 3 + 5 * 4 and len(answer.state.lines) == 3 + 5 * 3 + (5 * 2 if join else 0)
    assert answer.freedoms == start.freedoms + 0  # the pull brings one size, which spaces all five
    assert len(answer.made[0]) == len(set(answer.made[0])) and "b" not in answer.made[0]
    (spacing,) = answer.state.sizes
    answer = then(answer, set_size(spacing.id, 550), {"op": "move", "points": {"c": [1000, 900, 0]}})
    assert sorted({round(p[2], 6) for p in places(answer.state).values()}) == [550 * n for n in range(6)]
    assert at_place(answer, 1000, 900, 2750)

    twice = then(answer, pull(["l1", "l2", "l3"], "z", 550, copies=5, join=join))
    assert twice.state == answer.state and twice.made == {0: []}


def test_pull_onto_what_is_there():
    """Three copies where there are two already: only the third is new, spaced with the others."""
    answer = then(goal(), pull(["l1", "l2", "l3"], "z", 400, copies=2))
    (spacing,) = answer.state.sizes
    more = then(answer, pull(["l1", "l2", "l3"], "z", 400, copies=3))
    assert len(more.state.points) == len(answer.state.points) + 4 and len(more.state.sizes) == 1
    more = then(more, set_size(spacing.id, 100))
    assert sorted({round(p[2], 6) for p in places(more.state).values()}) == [0, 100, 200, 300]


def test_pull_along_what_is_not_level():
    """Along X the lines of a goal post are not level: each copy keeps to its original, whatever is changed."""
    start = goal(rel("up", "same", ["origin", "b"], axes="x"), size("w", "along", 900, ["b", "c"], axis="x"))
    answer = then(start, pull(["l1", "l2", "l3"], "x", 2000, join=False))
    assert answer.freedoms == start.freedoms
    answer = then(answer, set_size("w", 500), {"op": "move", "points": {"d": [800, 0, 0], "c": [500, 300, 0]}})
    at = places(answer.state)
    copies = [p for i, p in at.items() if i not in ("origin", "b", "c", "d")]
    assert same_places(copies, [(x + 2000, y, z) for x, y, z in (at[i] for i in ("origin", "b", "c", "d"))])


def test_pull_never_lays_a_line_over_another():
    post = made(point("b", 0, 1000, 0), line("l", "origin", "b"), rel("up", "same", ["origin", "b"], axes="xz"))
    assert then(post, pull(["l"], "y", 400)).state == post.state  # half over itself
    chain = then(post, pull(["l"], "y", 1000))  # end to end
    assert len(chain.state.lines) == 2 and len(chain.state.points) == 2
    # The copy of the origin is b, so the distance of the pull now holds b as well.
    assert chain.freedoms == 0 and at_place(then(chain, set_size(chain.state.sizes[0].id, 600)), 0, 1200, 0)


def test_pull_of_two_points_in_one_place():
    """Two lines that meet without being joined: their copies share the one copied point."""
    start = made(point("b", 0, 500, 0), point("c", 0, 500, 0), point("d", 700, 500, 0), line("l", "origin", "b"), line("m", "c", "d"))
    answer = then(start, pull(["l", "m"], "z", 300))
    check_state(answer.state)
    assert len(answer.state.points) == 3 + 3


def test_mirror_about_a_point_and_about_a_middle_that_then_moves():
    start = made(
        point("b", 0, 600, 0), point("c", 1000, 600, 0), point("k", 0, 400, 0), point("n", 200, 600, 0),
        line("post", "origin", "b"), line("beam", "b", "c"), line("knee", "k", "n"),
        rel("up", "same", ["origin", "b"], axes="xz"), rel("top", "same", ["b", "c"], axes="yz"),
        rel("on1", "on_line", ["k"], ["post"]), rel("on2", "on_line", ["n"], ["beam"]),
        size("w", "length", 1000, lines=["beam"]),
    )  # fmt: skip
    answer = then(start, mirror(["post", "beam", "knee"], "x", line_id="beam"))
    assert len(answer.state.lines) == 5  # the beam is its own mirror image
    assert answer.freedoms == start.freedoms and at_place(answer, 500, 600, 0) and at_place(answer, 1000, 400, 0)
    answer = then(answer, set_size("w", 1600), {"op": "move", "points": {"n": [300, 600, 0]}})
    assert at_place(answer, 1300, 600, 0) and at_place(answer, 1600, 0, 0)
    assert then(answer, mirror(["post", "beam", "knee"], "x", line_id="beam")).state == answer.state

    about = then(start, mirror(["post", "knee"], "x", point_id="c"))
    assert at_place(about, 2000, 0, 0) and about.freedoms == start.freedoms
    about = then(about, set_size("w", 700))
    assert at_place(about, 1400, 600, 0)


def test_split():
    start = made(point("b", 900, 300, -600), line("l", "origin", "b"))
    for step, bays in (({"parts": 2}, 2), ({"parts": 5}, 5), ({"spacing": 300}, 4), ({"spacing": 1e6}, 1)):
        answer = then(start, {"op": "split", "line_id": "l", **step})  # 1122.5 long
        assert len(answer.state.lines) == 1 and len(answer.state.points) == bays and answer.freedoms == 3
        answer = then(answer, {"op": "move", "points": {"b": [100, 2000, 0]}})
        assert all(at_place(answer, 100 * n / bays, 2000 * n / bays, 0) for n in range(bays + 1))
    finer = then(then(start, {"op": "split", "line_id": "l", "parts": 2}), {"op": "split", "line_id": "l", "parts": 4})
    assert len(finer.state.points) == 4 and finer.freedoms == 3


def test_box():
    answer = made(point("k", 100, 0, 50), {"op": "box", "at": "k", "width": -400, "depth": 300, "height": 200})
    assert len(answer.state.lines) == 12 and len(answer.state.points) == 8 and answer.freedoms == 3
    answer = then(answer, {"op": "move", "points": {"k": [0, 0, 0]}})
    assert same_places(places(answer.state).values(), [(0, 0, 0), *((x, y, z) for x in (0, -400) for y in (0, 200) for z in (0, 300))])


# The plain steps.


def test_a_corner_dragged_as_far_as_it_goes():
    rod = made(point("b", 300, 0, 0), line("l", "origin", "b"), size("s", "length", 300, lines=["l"]))
    pulled = then(rod, {"op": "move", "points": {"b": [0, 900, 0]}})
    assert near(places(pulled.state)["b"], (0, 300, 0), 1e-3)
    loose = made(point("a", 0, 0, 0), point("b", 300, 0, 0), line("l", "a", "b"), size("s", "length", 300, lines=["l"]))
    pulled = then(loose, {"op": "move", "points": {"b": [1000, 40, 0]}})
    assert near(places(pulled.state)["b"], (1000, 40, 0), 1e-4)  # it goes where it is taken, and the other end comes along
    fixed = then(rod, rel("pin", "pinned", ["b"]))
    assert then(fixed, {"op": "move", "points": {"b": [0, 1, 0]}}).state == fixed.state


def test_drop_on_a_point():
    """What an app sends when a dragged end is dropped on another point: a move and a relation, in one edit."""
    start = made(point("a", 0, 0, 90), point("b", 300, 0, 0), point("c", 310, 200, 0), line("l", "a", "b"))
    answer = then(start, {"op": "move", "points": {"b": [310, 200, 0]}}, rel("on", "same", ["b", "c"], axes="xyz", inferred=True))
    assert places(answer.state) == {**places(start.state), "b": (310, 200, 0)}


def test_delete_takes_what_is_on_it_and_what_then_holds_nothing():
    answer = goal(rel("up", "same", ["origin", "b"], axes="x", inferred=True), rel("eq", "equal", lines=["l1", "l2", "l3"]),
                  size("h", "length", 700, lines=["l1"]), size("w", "along", 600, ["b", "c"], axis="x"))  # fmt: skip
    less = then(answer, {"op": "delete", "ids": ["l3"]})
    assert [p.id for p in less.state.points] == ["b", "c"]  # d was only level with the origin
    assert {r.id: r.lines for r in less.state.relations}["eq"] == ["l1", "l2"]
    less = then(less, {"op": "delete", "ids": ["l2"]})
    assert "eq" not in {r.id for r in less.state.relations} and [p.id for p in less.state.points] == ["b"]
    assert [s.id for s in less.state.sizes] == ["h"]  # w was l2's own, from its one end to the other
    assert then(less, {"op": "delete", "ids": ["b"]}).state == Sketch3D() == then(less, {"op": "delete", "ids": ["l1"]}).state
    assert refusal(answer, {"op": "delete", "ids": ["l1", "nothing"]})["reason"] == "unknown_id"


def test_a_line_where_there_is_one_does_nothing_and_its_id_still_works():
    answer = then(goal(), line("again", "b", "origin"), size("h", "length", 650, lines=["again"]))
    assert len(answer.state.lines) == 3 and answer.state.sizes[0].lines == ["l1"]
    assert refusal(goal(), point("e", 0, 350, 0), line("over", "origin", "e"))["reason"] == "line_over_line"


def test_bends():
    answer = goal({"op": "set_bend", "point_id": "b", "radius": 80})
    assert [(b.point_id, b.radius) for b in answer.state.bends] == [("b", 80)] and near(places(answer.state)["b"], (0, 700, 0))
    wide = {"op": "set_bend", "point_id": "b", "radius": 5000}
    assert refusal(answer, wide) == {"type": "invalid_step", "index": 0, "reason": "bend_too_short", "point_id": "b"}
    assert refusal(answer, {"op": "set_bend", "point_id": "d", "radius": 5})["reason"] == "bend_corner"
    # Each fits, both do not: the line between them is 912 mm.
    both = [{"op": "set_bend", "point_id": i, "radius": 500} for i in "bc"]
    then(answer, both[0])
    assert refusal(answer, *both)["reason"] == "bend_too_short"
    branch = then(answer, point("e", 0, 700, 300), line("l4", "b", "e"))
    assert branch.state.bends == [] and {"type": "bend_removed", "point_id": "b"} in branch.warnings
    assert then(answer, {"op": "set_bend", "point_id": "b", "radius": None}).state.bends == []


def test_a_bend_that_the_part_left_no_room_for_stands_in_the_way_of_nothing():
    """The state is as a sketch that followed the part: the radii were right once, and now neither fits."""
    state = goal().state
    state.bends = [Bend3D("b", 5000), Bend3D("c", 5000)]
    stuck = edit(state, [])
    assert [(w["type"], w["point_id"]) for w in stuck.warnings] == [("bend_too_short", "b"), ("bend_too_short", "c")]
    for step in ({"op": "set_bend", "point_id": "b", "radius": None}, {"op": "set_bend", "point_id": "c", "radius": None}):
        left = edit(state, [step])
        assert [b.point_id for b in left.state.bends] == [i for i in "bc" if i != step["point_id"]] and len(left.warnings) == 1
    assert len(edit(state, [point("n", 1, 2, 3)]).state.bends) == 2
    assert [b.radius for b in edit(state, [{"op": "set_bend", "point_id": "b", "radius": 80}]).state.bends] == [80, 5000]
    # What the edit itself does is still refused.
    still = {"op": "set_bend", "point_id": "c", "radius": 4000}
    assert refusal(stuck, still) == {"type": "invalid_step", "index": 0, "reason": "bend_too_short", "point_id": "c"}
    state.bends = [Bend3D("b", 5000), Bend3D("c", 500)]
    crowd = [point("n", 1, 2, 3), {"op": "set_bend", "point_id": "b", "radius": 500}]  # each fits alone, and c was there first
    assert refusal(edit(state, []), *crowd) == {"type": "invalid_step", "index": 1, "reason": "bend_too_short", "point_id": "b"}


@pytest.mark.parametrize("step", [{"op": "set_bend", "point_id": "x", "radius": None}, point("n", 1, 2, 3), {"op": "move", "points": {"x": [-130, 0, 0]}}])
def test_a_bend_that_was_left_out_does_not_push_out_one_that_is_made(step):
    """x and z are made, and y between them is not. When there is room beside x, y would fit, but then z would not."""
    places = {"w": (-100, 900, 0), "x": (-100, 0, 0), "y": (0, 0, 0), "z": (0, 0, 100), "v": (0, 900, 100)}
    names = list(places)
    state = Sketch3D(
        points=[Point3D(name, *at) for name, at in places.items()],
        lines=[Line3D(f"l{a}{b}", a, b) for a, b in zip(names, names[1:])],
        bends=[Bend3D(name, 60) for name in "xyz"],
    )
    answer = edit(state, [step])
    assert [w["point_id"] for w in answer.warnings if w["type"] == "bend_too_short"] == ["y"]
    assert {b.point_id for b in answer.state.bends} >= {"y", "z"}


@pytest.mark.parametrize(
    ("step", "reason"),
    [
        ({"op": "fly"}, "unknown_op"),
        ({"op": "add_point", "id": "n", "x": 1, "y": 2}, "missing_field"),
        (point("b", 1, 2, 3), "id_in_use"),
        (point("no spaces", 1, 2, 3), "bad_id"),
        (point("origin", 1, 2, 3), "bad_id"),
        (point("n" * 65, 1, 2, 3), "bad_id"),
        (point("n", 1, float("nan"), 3), "not_a_number"),
        (point("n", 1, 1e9, 3), "out_of_range"),
        (line("n", "b", "b"), "same_ends"),
        (line("n", "b", "z"), "unknown_id"),
        (rel("n", "touching", ["b"]), "unknown_kind"),
        (rel("n", "same", ["b", "c"]), "wrong_axes"),
        (rel("n", "same", ["b", "c"], axes="xx"), "wrong_axes"),
        (rel("n", "same", ["b", "b"], axes="x"), "used_twice"),
        (rel("n", "parallel", lines=["l1"]), "wrong_shape"),
        (rel("n", "on_line", ["b"], ["l1"]), "own_end"),
        (rel("n", "in_plane", ["b"]), "wrong_part"),
        (rel("n", "pinned", ["origin"]), "origin"),
        (size("n", "length", -5, lines=["l1"]), "out_of_range"),
        (size("n", "slope", 95, lines=["l1"], plane="front"), "out_of_range"),
        (size("n", "slope", 5, lines=["l1"]), "wrong_plane"),
        (size("n", "along", 5, ["b", "c"]), "wrong_axes"),
        (set_size("n", 5), "unknown_id"),
        (pull([], "z", 5), "wrong_shape"),
        (pull(["l1"], "z", 0), "out_of_range"),
        (mirror(["l1"], "x"), "wrong_shape"),
        ({"op": "move", "points": {"origin": [1, 2, 3]}}, "origin"),
    ],
)
def test_a_step_that_is_wrong(step, reason):
    detail = refusal(goal(), {"op": "move", "points": {}}, step)
    assert (detail["type"], detail["index"], detail["reason"]) == ("invalid_step", 1, reason)


def test_a_whole_state_is_checked():
    state = table().state
    check_state(state)
    state.lines[0].b = "nowhere"
    with pytest.raises(Sketch3DError) as refused:
        check_state(state)
    assert refused.value.detail == {"type": "invalid_step", "index": None, "reason": "unknown_id", "id": "nowhere"}
    state = table().state
    state.points[0].x, state.points[0].y = 0.0, 0.0
    with pytest.raises(Sketch3DError) as refused:
        check_state(state)
    assert refused.value.type == "collapses_line"


# Found by the first review of the pull request.


def test_two_moves_in_one_edit():
    rod = made(point("a", 0, 0, 0), point("b", 100, 0, 0), line("l", "a", "b"), rel("x", "same", ["a", "b"], axes="yz"),
               size("s", "length", 100, lines=["l"]))  # fmt: skip
    answer = then(rod, {"op": "move", "points": {"a": [50, 0, 0]}}, {"op": "move", "points": {"b": [250, 0, 0]}})
    assert near(places(answer.state)["a"], (150, 0, 0)) and near(places(answer.state)["b"], (250, 0, 0))


def test_a_move_that_would_collapse_one_line_still_moves_the_rest():
    start = made(point("b", 100, 0, 0), point("c", 0, 0, 500), line("l", "origin", "b"))
    answer = then(start, {"op": "move", "points": {"b": [0, 0, 0], "c": [0, 0, 900]}})
    assert places(answer.state) == {"origin": (0, 0, 0), "b": (100, 0, 0), "c": (0, 0, 900)}


def test_deleting_a_size_or_a_relation_leaves_the_point_that_is_still_held():
    answer = made(point("b", 900, 0, 0), line("l", "origin", "b"), point("p", 300, 0, 0), rel("on", "on_line", ["p"], ["l"]),
                  size("s", "along", 300, ["origin", "p"], axis="x"))  # fmt: skip
    less = then(answer, {"op": "delete", "ids": ["s"]})
    assert [p.id for p in less.state.points] == ["b", "p"] and [r.id for r in less.state.relations] == ["on"]
    assert [p.id for p in then(less, {"op": "delete", "ids": ["on"]}).state.points] == ["b"]


def _post(*more):
    return made(
        point("b", 0, 700, 0), point("c", 900, 700, 0), point("d", 900, 0, 0),
        line("l1", "origin", "b"), line("l2", "b", "c"), line("l3", "c", "d"),
        rel("up", "same", ["origin", "b"], axes="xz"), rel("top", "same", ["b", "c"], axes="yz"),
        rel("down", "same", ["c", "d"], axes="xz"), rel("floor", "same", ["origin", "d"], axes="y"),
        size("h", "length", 700, lines=["l1"]), size("w", "length", 900, lines=["l2"]), *more,
    )  # fmt: skip


def test_a_copy_that_lands_on_a_point_is_tied_to_its_original():
    there = _post(point("k", 0, 700, 600), point("far", -500, 90, 600), line("other", "far", "k"))
    answer = then(there, pull(["l1", "l2", "l3"], "z", 600))
    assert answer.freedoms == 3 and len(answer.state.sizes) == 3  # only the other line's far end is left
    answer = then(answer, set_size("h", 500), set_size("w", 1200))
    assert near(places(answer.state)["k"], (0, 500, 600)) and at_place(answer, 1200, 0, 600)

    there = _post(point("k", 1800, 700, 0), point("far", 1800, 90, 600), line("other", "far", "k"))
    answer = then(there, mirror(["l1", "l2"], "x", point_id="c"))
    answer = then(answer, set_size("w", 1200))
    assert near(places(answer.state)["k"], (2400, 700, 0)) and at_place(answer, 2400, 0, 0)


def test_pull_of_a_line_that_only_lies_along_the_axis():
    free = made(point("b", 0, 700, 0), line("l", "origin", "b"))
    assert then(free, pull(["l"], "y", 1000)).freedoms == free.freedoms
    answer = then(free, size("s", "length", 700, lines=["l"]), pull(["l"], "y", 1000))
    answer = then(answer, set_size("s", 500))
    assert at_place(answer, 0, 1000, 0) and at_place(answer, 0, 1500, 0)


# Found by the second review.


def test_a_blocked_move_gets_there_once_a_later_step_makes_room():
    held = made(point("b", 100, 0, 0), line("l", "origin", "b"), rel("x", "same", ["origin", "b"], axes="yz"),
                size("s", "length", 100, lines=["l"]), point("c", 0, 0, 500))  # fmt: skip
    answer = then(held, {"op": "move", "points": {"b": [200, 0, 0]}}, {"op": "move", "points": {"c": [0, 0, 900]}},
                  {"op": "delete", "ids": ["s"]})  # fmt: skip
    assert near(places(answer.state)["b"], (200, 0, 0)) and near(places(answer.state)["c"], (0, 0, 900))


@pytest.mark.parametrize("parts", [2, 3, 5])
def test_deleting_a_split_line_leaves_no_loose_points(parts):
    row = then(made(point("b", 900, 300, 0), line("l", "origin", "b")), {"op": "split", "line_id": "l", "parts": parts})
    assert then(row, {"op": "delete", "ids": ["l"]}).state == Sketch3D()


def test_the_copy_of_a_brace_follows_it_through_level():
    answer = then(made(point("b", 500, 700, 0), line("l", "origin", "b")), pull(["l"], "y", 1000))
    for height in (0, 300, 0, -200):
        answer = then(answer, {"op": "move", "points": {"b": [500, height, 0]}})
        assert near(places(answer.state)["b"], (500, height, 0)) and at_place(answer, 500, 1000 + height, 0)


@pytest.mark.parametrize("copies", [pull(["l1"], "z", 600), mirror(["l1"], "z", point_id="m")])
def test_a_copy_on_a_point_that_cannot_follow(copies):
    """The size is still to be solved when the copy is made, so k is where b was, and k is held there."""
    there = made(point("b", 0, 700, 0), line("l1", "origin", "b"), rel("up", "same", ["origin", "b"], axes="xz"),
                 size("h", "length", 700, lines=["l1"]), point("m", 0, 0, 300), point("k", 0, 700, 600), point("far", 900, 700, 600),
                 line("other", "k", "far"), rel("held", "pinned", ["k"]))  # fmt: skip
    answer = then(there, set_size("h", 500), copies)
    assert near(places(answer.state)["b"], (0, 500, 0)) and near(places(answer.state)["k"], (0, 700, 600))


# Asked by the client's session.


@pytest.mark.parametrize("copies", [1, 3])
def test_pull_the_other_way(copies):
    start = goal(size("w", "along", 900, ["b", "c"], axis="x"))
    answer = then(start, pull(["l1", "l2", "l3"], "z", -400, copies=copies))
    (spacing,) = [s for s in answer.state.sizes if s.id != "w"]
    assert spacing.value == 400 and answer.freedoms == start.freedoms
    assert {p[2] for p in places(answer.state).values()} == {-400.0 * n for n in range(copies + 1)}
    answer = then(answer, set_size(spacing.id, 250))  # it stays on that side
    assert {round(p[2], 6) for p in places(answer.state).values()} == {-250.0 * n for n in range(copies + 1)}
    assert refusal(start, pull(["l1"], "z", 0))["type"] == "invalid_step"


@pytest.mark.parametrize("axes", ["x", "z", "xz"])
@pytest.mark.parametrize("said_by", ["same", "chain", "square", "face"])
def test_a_typed_zero_or_square_that_is_implied_is_dropped(said_by, axes):
    """An app sends them as an inferred `same`: said already, it goes and is listed; it is never refused."""
    said = {
        "same": [rel("up", "same", ["origin", "b"], axes="xz")],
        "chain": [point("q", 0, 90, 0), rel("r1", "same", ["origin", "q"], axes="xz"), rel("r2", "same", ["b", "q"], axes="xz")],
        "square": [rel("r1", "same", ["origin", "b"], axes="z"), rel("r2", "same", ["origin", "k"], axes="yz"),
                   rel("r3", "square", lines=["l", "m"])],
        "face": [rel("r1", "square_to", lines=["l"], part=A_PLANE)],
    }[said_by]  # fmt: skip
    resolved = {"r1": PlaneAt((0, 0, 0), (0, 1, 0))} if said_by == "face" else None
    start = made(point("b", 0, 700, 0), point("k", 300, 0, 0), line("l", "origin", "b"), line("m", "origin", "k"), *said, resolved=resolved)
    for inferred_too in (False, True):  # said by the user's own, and by an earlier inferred one
        before = start if not inferred_too else dataclasses.replace(start, state=_inferred(start.state))
        answer = then(before, rel("typed", "same", ["origin", "b"], axes=axes, inferred=True), resolved=resolved)
        assert answer.dropped == ["typed"] and answer.state == before.state and answer.freedoms == start.freedoms


def _inferred(state):
    return dataclasses.replace(state, relations=[dataclasses.replace(r, inferred=True) for r in state.relations])


# Deleting lines leaves no stray points, and what the points that go passed on stays (brief S).


def delete(*ids):
    return {"op": "delete", "ids": list(ids)}


def without_lines(answer) -> set[str]:
    return {p.id for p in answer.state.points} - {end for li in answer.state.lines for end in (li.a, li.b)}


def as_the_app_sends_it() -> object:
    """A rectangle: each corner level with the one before it, the last with the first, two of them by the origin's plane."""
    return made(
        point("a", 100, 0, 50), point("b", 100, 700, 50), point("c", 900, 700, 50), point("d", 900, 0, 50),
        line("l1", "a", "b"), line("l2", "b", "c"), line("l3", "c", "d"), line("l4", "d", "a"),
        rel("floor", "same", ["origin", "a"], axes="y", inferred=True), rel("up", "same", ["a", "b"], axes="xz", inferred=True),
        rel("top", "same", ["b", "c"], axes="yz", inferred=True), rel("down", "same", ["c", "d"], axes="xz", inferred=True),
        rel("back", "same", ["a", "d"], axes="y", inferred=True), size("h", "length", 700, lines=["l1"]),
        size("w", "length", 800, lines=["l2"]),
    )  # fmt: skip


@pytest.mark.parametrize("order", itertools.permutations(["l1", "l2", "l3", "l4"]))
def test_a_rectangle_deleted_in_any_order_leaves_nothing(order):
    answer = as_the_app_sends_it()
    for line_id in order:
        before = places(answer.state)
        answer = then(answer, delete(line_id))
        assert not without_lines(answer)
        assert all(before[i] == p for i, p in places(answer.state).items())
    assert answer.state == Sketch3D()


def with_joists() -> object:
    """The platform without its braces."""
    start = made({"op": "box", "at": "origin", "width": 3000, "depth": 2000, "height": 2500, "feet": False})
    at = places(start.state)
    beams = [li.id for li in start.state.lines if at[li.a][1] == at[li.b][1] and at[li.a][2] == at[li.b][2]]
    start = then(start, *({"op": "split", "line_id": beam, "parts": 3} for beam in beams))
    return then(start, *(line(f"joist{n}", at_place(start, n * 1000, 2500, 0), at_place(start, n * 1000, 2500, 2000)) for n in (1, 2)))


def portal(copies=4):
    whole = then(half_portal(), mirror(["post", "rafter"], "x", point_id="r"))
    return then(whole, pull([li.id for li in whole.state.lines], "z", -5000, copies=copies))


FRAMES = {
    "trestle": lambda: made(*TRESTLE),
    "table": table,
    "portal": lambda: portal(2),
    "platform": with_joists,
    "mirrored": lambda: then(half_portal(), mirror(["post", "rafter"], "x", point_id="r")),
    "pulled": lambda: then(goal(), pull(["l1", "l2", "l3"], "z", 400, copies=3)),
    "box": lambda: made(point("k", 100, 0, 50), {"op": "box", "at": "k", "width": 400, "depth": 300, "height": 200}),
}


@pytest.mark.parametrize("frame", ["mirrored", "pulled", "box"])
def test_a_frame_of_which_every_line_is_deleted_leaves_nothing(frame):
    start = FRAMES[frame]()
    ids = [li.id for li in start.state.lines]
    assert then(start, delete(*ids)).state == Sketch3D()
    for seed in (None, 1, 2, 3):
        order = ids if seed is None else random.Random(seed).sample(ids, len(ids))
        answer = start
        for line_id in order:
            answer = then(answer, delete(line_id))
        assert answer.state == Sketch3D()


def _moves(sketch, points) -> list[np.ndarray]:
    """For x, y and z, how each of these points goes in every movement that the sketch allows (a row each). Two with the same row on an
    axis always move alike along it. By the derivatives of the equations alone: every coordinate has a column of its own."""
    problem = Problem(dataclasses.replace(sketch, relations=[], sizes=[]), {}, {})
    whole = Problem(sketch, {}, {s.id: 1.0 if s.kind != "slope" else (1.0, 1.0) for s in sketch.sizes})
    at = {i: tuple(c / whole.scale for c in p) for i, p in places(sketch).items()}
    rows = []
    for item in whole.items:
        for _, grad in whole.equation(item).rows(at):
            row = np.zeros(problem.free)
            for point_id, by in grad.items():
                for c, g in zip(problem.columns_of[point_id], by):
                    if c < problem.free:
                        row[c] += g
            rows.append(row)
    ways = np.eye(problem.free)
    if rows:
        _, size, ways = np.linalg.svd(np.array(rows))
        ways = ways[int((size > 1e-7).sum()) :]
    free = np.vstack([ways.T, np.zeros((3, len(ways)))])  # the origin's columns come last, and do not move
    return [np.array([free[problem.columns_of[p][k]] for p in points]) for k in range(3)]


@pytest.mark.parametrize("seed", [1, 2])
@pytest.mark.parametrize("frame", ["trestle", "table", "portal", "platform"])
def test_random_deletes_leave_no_stray_point_move_nothing_and_keep_what_was_level(frame, seed):
    random_, answer = random.Random(seed), FRAMES[frame]()
    split = {r.points[0] for r in answer.state.relations if r.kind == "middle"}
    while answer.state.lines:
        ids = [li.id for li in answer.state.lines]
        before, answer = answer, then(answer, delete(*random_.sample(ids, min(random_.choice([1, 1, 1, 2, 3]), len(ids)))))
        was, now = places(before.state), places(answer.state)
        assert all(was[i] == p for i, p in now.items())
        used = {end for li in answer.state.lines for end in (li.a, li.b)}
        for p in without_lines(answer):
            on_its_beam = p in split and any(from_line(now[p], now[li.a], now[li.b]) < 1e-6 for li in answer.state.lines)
            assert on_its_beam or any(p in s.points and used & set(s.points) for s in answer.state.sizes)

        # Points that always went alike along an axis still do, unless it was by a size that went.
        left = {s.id for s in answer.state.sizes}
        points = [ORIGIN, *(p.id for p in answer.state.points)]
        held = dataclasses.replace(before.state, sizes=[s for s in before.state.sizes if s.id in left])
        for k, (one, other) in enumerate(zip(_moves(held, points), _moves(answer.state, points))):
            for i, j in itertools.combinations(range(len(points)), 2):
                if np.allclose(one[i], one[j], atol=1e-7) and abs(was[points[i]][k] - was[points[j]][k]) < 1e-6:
                    assert np.allclose(other[i], other[j], atol=1e-6), (points[i], points[j], "xyz"[k])
    assert answer.state == Sketch3D()


def test_the_middle_line_of_a_chain():
    """Up, across, down, and out: the last two still go along with the first when the line across is deleted."""
    start = made(
        point("b", 0, 700, 0), point("c", 900, 700, 0), point("d", 900, 0, 0), point("e", 1500, 700, 0),
        line("l1", "origin", "b"), line("l2", "b", "c"), line("l3", "c", "d"), line("l4", "c", "e"),
        rel("up", "same", ["origin", "b"], axes="xz", inferred=True), rel("top", "same", ["b", "c"], axes="yz", inferred=True),
        rel("down", "same", ["c", "d"], axes="xz", inferred=True), rel("on", "same", ["c", "e"], axes="yz", inferred=True),
        rel("floor", "same", ["origin", "d"], axes="y", inferred=True), size("h", "length", 700, lines=["l1"]),
    )  # fmt: skip
    for gone in (["l2"], ["l2", "l3"], ["l2", "l4"], ["l3"], ["l2", "l3", "l4"]):
        answer = then(start, delete(*gone))
        assert not without_lines(answer)
        assert all(places(start.state)[i] == p for i, p in places(answer.state).items())
        for height in (300, 1100):
            changed, whole = then(answer, set_size("h", height)), then(start, set_size("h", height))
            assert all(near(places(whole.state)[i], p) for i, p in places(changed.state).items())

    # The point in the middle goes, with both its lines: what is left on either side is still level.
    row = made(
        *(point(i, 500 * n, 400, 0) for n, i in enumerate("abcd", 1)), point("under", 500, 0, 0), point("over", 2000, 900, 0),
        line("post", "under", "a"), line("l1", "a", "b"), line("l2", "b", "c"), line("l3", "c", "d"), line("last", "d", "over"),
        *(rel(f"r{i}{j}", "same", [i, j], axes="yz", inferred=True) for i, j in ("ab", "bc", "cd")),
        rel("up", "same", ["under", "a"], axes="xz"), size("h", "along", 400, ["under", "a"], axis="y"),
    )  # fmt: skip
    answer = then(row, delete("l1", "l2", "l3"))
    (level,) = [r for r in answer.state.relations if r.id != "up"]
    assert (level.kind, set(level.points), level.axes, level.inferred) == ("same", {"a", "d"}, "yz", True)
    assert answer.made == {0: [level.id]} and answer.dropped == [] and without_lines(answer) == set()
    assert near(places(then(answer, {"op": "move", "points": {"a": [500, 650, 30]}}).state)["d"], (2000, 650, 30))


def test_a_point_that_a_size_measures_from_stays_while_that_holds_something():
    """A walk of 2000 from the foot of a post, and a rafter up from there. The post goes."""
    start = made(
        point("foot", 300, 0, 0), point("top", 300, 900, 0), point("from", 2300, 0, 0), point("to", 3300, 700, 0),
        line("post", "foot", "top"), line("rafter", "from", "to"), rel("level", "same", ["foot", "from"], axes="yz", inferred=True),
        size("walk", "along", 2000, ["foot", "from"], axis="x"),
    )  # fmt: skip
    # The foot can go anywhere, so the size from it holds nothing: the rafter goes where it is taken, with or without it.
    answer = then(start, delete("post"))
    assert {p.id for p in answer.state.points} == {"from", "to"} and answer.state.sizes == []

    start = then(start, rel("floor", "same", ["origin", "foot"], axes="yz"), size("at", "along", 300, ["origin", "foot"], axis="x"))
    answer = then(start, delete("post"))
    assert without_lines(answer) == {"foot"} and [s.id for s in answer.state.sizes] == ["walk", "at"]
    assert near(places(then(answer, set_size("walk", 2500)).state)["from"], (2800, 0, 0))
    assert then(answer, delete("rafter")).state == Sketch3D()


@pytest.mark.parametrize("copies", [1, 2])
def test_deleting_the_far_end_of_a_pulled_frame_takes_the_size_of_the_pull_too(copies):
    start = goal()
    answer = then(start, pull(["l1", "l2", "l3"], "z", 400, copies=copies))
    at = places(answer.state)
    answer = then(answer, delete(*(li.id for li in answer.state.lines if at[li.a][2] or at[li.b][2])))
    assert answer.state == start.state


def test_a_box_deleted_corner_by_corner():
    """The corner that carries the width stays for the corners that take it from there, and no longer."""
    start = FRAMES["box"]()
    (width,) = [s for s in start.state.sizes if s.axis == "x"]
    corner = width.points[1]
    answer = then(start, delete(*(li.id for li in start.state.lines if corner in (li.a, li.b))))
    assert without_lines(answer) == {corner} and answer.freedoms == start.freedoms
    at = places(answer.state)
    answer = then(answer, delete(*(li.id for li in answer.state.lines if at[corner][0] in (at[li.a][0], at[li.b][0]))))
    assert not without_lines(answer) and [s.axis for s in answer.state.sizes if s.id == width.id] == []


def test_a_typed_sloping_line_goes_whole():
    """An app sends "800 along X, 500 up" as two sizes between the line's own ends."""
    start = made(
        point("b", 0, 900, 0), point("c", 800, 1400, 0), line("post", "origin", "b"), line("rafter", "b", "c"),
        rel("flat", "same", ["b", "c"], axes="z", inferred=True), size("run", "along", 800, ["b", "c"], axis="x"),
        size("rise", "along", 500, ["b", "c"], axis="y"),
    )  # fmt: skip
    answer = then(start, delete("rafter"))
    assert [p.id for p in answer.state.points] == ["b"] and answer.state.sizes == [] and answer.state.relations == []


@pytest.mark.parametrize("parts", [2, 3])
def test_a_point_that_was_put_on_a_line_stays_with_it_and_one_that_a_cursor_caught_does_not(parts):
    beam = then(made(point("b", 900, 0, 0), line("beam", "origin", "b")), {"op": "split", "line_id": "beam", "parts": parts})
    on = [p.id for p in beam.state.points if p.id != "b"]
    start = then(beam, point("caught", 80, 0, 0), rel("on", "on_line", ["caught"], ["beam"], inferred=True), point("up", 0, 700, 0),
                 *(line(f"to_{p}", p, "up") for p in ("caught", *on)))  # fmt: skip
    answer = then(start, delete(f"to_{on[0]}", "to_caught"))
    assert without_lines(answer) == {on[0]}
    answer = then(answer, delete(*(li.id for li in answer.state.lines if li.id != "beam")))
    assert without_lines(answer) == set(on) and answer.state.relations == beam.state.relations  # still evenly spaced
    assert then(answer, delete("beam")).state == Sketch3D()


def test_a_pinned_point_and_one_on_the_part_stay():
    resolved = {"on": PointAt((500, 0, 0))}
    start = made(point("a", 0, 0, 90), point("b", 500, 0, 0), point("c", 500, 60, 0), line("l", "a", "b"), line("m", "b", "c"),
                 rel("pin", "pinned", ["a"]), rel("on", "follow", ["b"], part=A_CORNER, inferred=True), resolved=resolved)  # fmt: skip
    answer = then(start, delete("l", "m"), resolved=resolved)
    assert without_lines(answer) == {"a", "b"} and {r.id for r in answer.state.relations} == {"pin", "on"}
    assert then(answer, delete("a", "b"), resolved=resolved).state == Sketch3D()


def test_what_the_first_corner_on_a_face_had_goes_to_the_next():
    """Only the first corner of a rectangle has the `in_plane`. A post beside it is at the face's height by chance, by the origin."""
    face = {"on": PlaneAt((0, 0, 0), (0, 1, 0))}
    start = made(
        point("a", 0, 0, 0), point("b", 700, 0, 0), point("c", 700, 0, 500), point("d", 0, 0, 500), point("foot", 2000, 0, 0),
        point("top", 2000, 800, 0), *(line(f"l{i}{j}", i, j) for i, j in ("ab", "bc", "cd", "da")), line("post", "foot", "top"),
        rel("on", "in_plane", ["a"], part=A_PLANE, inferred=True), rel("ab", "same", ["a", "b"], axes="yz", inferred=True),
        rel("bc", "same", ["b", "c"], axes="xy", inferred=True), rel("ad", "same", ["a", "d"], axes="xy", inferred=True),
        rel("dc", "same", ["d", "c"], axes="z", inferred=True), rel("floor", "same", ["origin", "foot"], axes="y"), resolved=face,
    )  # fmt: skip
    answer = then(start, delete("lab", "lda"), resolved=face)
    assert not without_lines(answer) and answer.freedoms == start.freedoms
    raised = {"on": PlaneAt((0, 120, 0), (0, 1, 0))}
    answer = then(answer, resolved=raised)
    assert {i: p[1] for i, p in places(answer.state).items()} == {"origin": 0, "b": 120, "c": 120, "d": 120, "foot": 0, "top": 800}


def test_a_point_dropped_on_another_leaves_it_where_it_was_held():
    start = made(point("b", 0, 800, 0), line("post", "origin", "b"), point("p", 0, 300, 0), point("q", 600, 300, 0), point("r", 0, 300, 0),
                 point("t", 0, 300, 700), line("one", "p", "q"), line("two", "r", "t"),
                 rel("on", "on_line", ["p"], ["post"], inferred=True),
                 rel("drop", "same", ["p", "r"], axes="xyz", inferred=True))  # fmt: skip
    answer = then(start, delete("one"))
    assert [(r.id, r.points) for r in answer.state.relations] == [("on", ["r"])]


def test_a_mirrored_post_stays_upright_without_the_first_and_joists_stay_square():
    half = then(half_portal(), mirror(["post", "rafter"], "x", point_id="r"))
    top, foot = at_place(half, 12000, 4000, 0), at_place(half, 12000, 0, 0)
    answer = then(half, delete("post", "rafter"))
    assert without_lines(answer) == {"e"}  # the sizes from it still place the ridge
    assert near(places(then(answer, set_size("half", 6500)).state)[top], (13000, 4000, 0))
    answer = then(then(half, delete("post", "rafter", "half", "rise")), {"op": "move", "points": {top: [13000, 4100, 0]}})
    assert not without_lines(answer)
    at = places(answer.state)
    assert near(at[top], (13000, 4100, 0)) and near(at[foot], (13000, 0, 0))

    start = with_joists()
    joist = next(li for li in start.state.lines if li.id == "joist2")
    at = places(start.state)
    beams = [li.id for li in start.state.lines if joist.id != li.id and at[li.a][1:] == at[li.b][1:]]
    answer = then(start, delete("joist1", *beams))
    answer = then(answer, {"op": "move", "points": {joist.a: [1700, 2500, 0]}})
    assert places(answer.state)[joist.a][0] == places(answer.state)[joist.b][0] == pytest.approx(1700)


def test_a_relation_deleted_with_its_line_is_not_kept():
    start = as_the_app_sends_it()
    answer = then(start, delete("l2", "l3", "l4", "back"))
    assert {p.id for p in answer.state.points} == {"a", "b"}
    answer = then(start, delete("l1", "up", "top", "h"))
    top, foot = places(answer.state)["b"], places(answer.state)["a"]
    answer = then(answer, {"op": "move", "points": {"b": [300, 700, 80]}})
    assert near(places(answer.state)["b"], (300, 700, 80)) and places(answer.state)["a"] == foot and top != foot


# Found by the first review of brief S.


def test_lines_can_be_deleted_from_a_sketch_that_cannot_follow_the_part():
    """a and c each follow a corner, and were level by way of b. One corner has gone up: that a and c are level is not asked for again."""
    level = {"va": PointAt((0, 0, 0)), "vc": PointAt((900, 0, 0))}
    start = made(point("a", 0, 0, 0), point("b", 400, 0, 300), point("c", 900, 0, 0), line("l1", "a", "b"), line("l2", "b", "c"),
                 rel("va", "follow", ["a"], part=A_CORNER), rel("vc", "follow", ["c"], part=A_CORNER),
                 rel("ab", "same", ["a", "b"], axes="y", inferred=True), resolved=level)  # fmt: skip
    start.state.relations.append(dataclasses.replace(start.state.relations[-1], id="bc", points=["b", "c"]))
    raised = {**level, "vc": PointAt((900, 10, 0))}
    assert not solve(start.state, raised).solved
    answer = then(start, delete("l1", "l2"), resolved=raised)
    assert without_lines(answer) == {"a", "c"} and {r.id for r in answer.state.relations} == {"va", "vc"}


def test_a_box_keeps_its_width_when_one_edge_goes_and_a_corner_its_place():
    start = FRAMES["box"]()
    for li in start.state.lines:
        answer = then(start, delete(li.id))
        assert answer.state.sizes == start.state.sizes and answer.freedoms == start.freedoms


def test_a_point_that_only_the_origin_has_in_common_with_a_deleted_line_stays():
    start = made(point("p", 500, 300, 0), size("x", "along", 500, ["origin", "p"], axis="x"),
                 size("y", "along", 300, ["origin", "p"], axis="y"), point("a", 0, 0, 90), point("b", 700, 50, 90),
                 line("l", "a", "b"), rel("floor", "same", ["origin", "a"], axes="y"))  # fmt: skip
    answer = then(start, delete("l"))
    assert [p.id for p in answer.state.points] == ["p"] and len(answer.state.sizes) == 2


@pytest.mark.parametrize("parts, kind, x", [(3, "on_line", 300), (2, "middle", 450), (2, "on_line", 450)])
def test_a_point_that_a_cursor_caught_and_split_then_uses_is_the_users(parts, kind, x):
    start = made(point("a", 0, 0, 0), point("b", 900, 0, 0), line("beam", "a", "b"), point("m", x, 0, 0), point("n", x, 500, 0),
                 line("post", "m", "n"), rel("caught", kind, ["m"], ["beam"], inferred=True))  # fmt: skip
    answer = then(start, {"op": "split", "line_id": "beam", "parts": parts}, delete("post"))
    assert "m" in without_lines(answer) and len(without_lines(answer)) == parts - 1
    answer = then(answer, delete("beam"))
    assert answer.state == Sketch3D()


@pytest.mark.parametrize("kind", ["parallel", "in_line", "equal"])
def test_lines_that_were_alike_by_way_of_the_one_deleted_still_are(kind):
    step = {"parallel": (0, 90, 0), "equal": (0, 90, 0), "in_line": (600, 800, 0)}[kind]
    steps = []
    for n in range(3):
        x, y, z = (n * d for d in step)
        steps += [point(f"a{n}", x, y, z), point(f"b{n}", x + 300, y + 400, z), line(f"l{n}", f"a{n}", f"b{n}")]
    start = made(*steps, rel("r1", kind, lines=["l0", "l1"]), rel("r2", kind, lines=["l1", "l2"]))
    answer = then(start, delete("l1"))
    (made_,) = answer.state.relations
    assert (made_.kind, made_.lines, made_.inferred) == (kind, ["l0", "l2"], True) and answer.made == {0: [made_.id]}
    assert then(start, delete("l1", "r1")).state.relations == []


def test_two_copies_of_a_sloping_line_stay_parallel_without_the_original():
    start = then(made(point("b", 300, 400, 600), line("l", "origin", "b")), pull(["l"], "z", 900, copies=2, join=False))
    assert [r.kind for r in then(start, delete("l")).state.relations].count("parallel") == 1


# Found by the second review of brief S.


def test_a_point_measured_from_a_corner_that_stays_is_left_alone():
    start = made(point("c", 100, 0, 0), point("d", 900, 0, 0), point("e", 100, 800, 0), line("cd", "c", "d"), line("ce", "c", "e"),
                 point("q", 300, 50, 0), size("x", "along", 200, ["c", "q"], axis="x"),
                 size("y", "along", 50, ["c", "q"], axis="y"))  # fmt: skip
    answer = then(start, delete("ce"))
    assert {p.id for p in answer.state.points} == {"c", "d", "q"} and answer.state.sizes == start.state.sizes


@pytest.mark.parametrize("parts, x", [(2, 450), (3, 300)])
def test_a_point_caught_and_a_split_in_one_edit(parts, x):
    answer = made(point("b", 900, 600, 0), line("beam", "origin", "b"), point("m", x, x / 1.5, 0),
                  rel("on", "on_line", ["m"], ["beam"], inferred=True), {"op": "split", "line_id": "beam", "parts": parts})  # fmt: skip
    assert len(answer.state.points) == parts and answer.freedoms == 3


def test_a_line_can_be_deleted_whose_own_size_is_what_cannot_hold():
    there = {"on": PointAt((0, 0, 0)), "u": PointAt((500, 0, 0)), "v": PointAt((500, 0, 900))}
    start = made(point("p", 0, 0, 0), point("q", 300, 0, 0), line("pq", "p", "q"), point("u", 500, 0, 0), point("v", 500, 0, 900),
                 line("uv", "u", "v"), *(rel(i, "follow", [p], part=A_CORNER) for i, p in (("on", "p"), ("u_", "u"), ("v_", "v"))),
                 rel("flat", "same", ["p", "q"], axes="yz"), size("x", "along", 300, ["p", "q"], axis="x"),
                 size("off", "to_line", 200, ["q"], ["uv"]), resolved={**there, "u_": there["u"], "v_": there["v"]})  # fmt: skip
    moved = {"on": there["on"], "u_": PointAt((1000, 0, 0)), "v_": PointAt((1000, 0, 900))}
    assert not solve(start.state, moved).solved
    answer = then(start, delete("pq"), resolved=moved)
    assert "q" not in places(answer.state) and answer.state.sizes == []


def test_a_point_that_only_the_second_look_sets_loose_goes_too():
    start = made(point("u", 0, 0, 0), point("v", 0, 900, 0), line("uv", "u", "v"), point("e", 400, 0, 0), point("e2", 400, 700, 50),
                 line("ee", "e", "e2"), size("ue", "along", 400, ["u", "e"], axis="x"), point("q", 400, 30, 300),
                 rel("qe", "same", ["e", "q"], axes="x"), size("uq", "along", 30, ["u", "q"], axis="y"))  # fmt: skip
    answer = then(start, delete("ee"))
    assert {p.id for p in answer.state.points} == {"u", "v"} and answer.state.sizes == [] and answer.state.relations == []


def test_two_loose_points_do_not_keep_each_other():
    """Beside them is a point that must stay: it holds two posts apart."""
    start = made(
        point("u", 0, 0, 0), point("v", 0, 900, 0), line("uv", "u", "v"), point("p1", 200, 300, 0), point("p2", 200, 300, 500),
        point("f1", 200, 700, 80), point("f2", 260, 300, 900), line("l1", "p1", "f1"), line("l2", "p2", "f2"),
        rel("both", "same", ["p1", "p2"], axes="xy"), size("s1", "along", 200, ["u", "p1"], axis="x"),
        size("s2", "along", 300, ["u", "p2"], axis="y"), point("w", 1000, 0, 0), point("w2", 1000, 900, 0), line("ww", "w", "w2"),
        point("e", 500, 40, 0), point("e2", 520, 640, 0), line("ee", "e", "e2"), size("a", "along", 500, ["u", "e"], axis="x"),
        size("b", "along", 500, ["e", "w"], axis="x"),
    )  # fmt: skip
    answer = then(start, delete("l1", "l2", "ee"))
    assert without_lines(answer) == {"e"} and {s.id for s in answer.state.sizes} == {"a", "b"} and answer.state.relations == []


@pytest.mark.parametrize("first, second", itertools.permutations(["parallel", "in_line", "square"], 2))
def test_what_a_deleted_line_was_to_two_others_of_different_kinds(first, second):
    way = {"parallel": ((0, 90, 0), (300, 400, 0)), "in_line": ((600, 800, 0), (300, 400, 0)), "square": ((0, 0, 700), (-400, 300, 0))}
    steps = [point("a", 0, 0, 0), point("b", 300, 400, 0), line("l1", "a", "b")]
    for n, kind in ((0, first), (2, second)):
        at, along = way[kind]
        steps += [point(f"a{n}", *at), point(f"b{n}", *(p + q for p, q in zip(at, along))), line(f"l{n}", f"a{n}", f"b{n}"),
                  rel(f"r{n}", kind, lines=["l1", f"l{n}"])]  # fmt: skip
    answer = then(made(*steps), delete("l1"))
    (kept,) = answer.state.relations
    assert kept.kind == ("square" if "square" in (first, second) else "parallel") and set(kept.lines) == {"l0", "l2"}


def test_a_size_changed_in_the_same_edit_as_a_delete_is_done_first():
    """The foot can go anywhere, so it goes with the size from it; the rafter has moved by then."""
    start = made(point("foot", 300, 0, 0), point("top", 300, 900, 0), point("from", 2300, 0, 0), point("to", 3300, 700, 0),
                 line("post", "foot", "top"), line("rafter", "from", "to"), rel("level", "same", ["foot", "from"], axes="yz"),
                 size("walk", "along", 2000, ["foot", "from"], axis="x"))  # fmt: skip
    two = then(then(start, set_size("walk", 2500)), delete("post"))
    assert then(start, set_size("walk", 2500), delete("post")).state == two.state
    assert two.state.sizes == [] and places(two.state)["from"][0] > 2400


def test_what_was_passed_on_refuses_a_size_that_says_otherwise():
    start = made(point("a", 0, 0, 0), point("a2", 0, 0, 500), point("b", 400, 0, 0), point("c", 900, 0, 0), point("c2", 900, 0, 500),
                 line("la", "a", "a2"), line("lc", "c", "c2"), line("ab", "a", "b"), line("bc", "b", "c"),
                 rel("r1", "same", ["a", "b"], axes="y", inferred=True),
                 rel("r2", "same", ["b", "c"], axes="y", inferred=True))  # fmt: skip
    size_ = size("s", "along", 50, ["a", "c"], axis="y")
    assert refusal(start, delete("ab", "bc"), size_)["type"] == refusal(then(start, delete("ab", "bc")), size_)["type"] == "cannot_solve"
