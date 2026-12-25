"""The solver of `app.sketch3d` on small sketches: each relation and size by itself, at four sizes, and what is refused (brief A)."""

import math

import pytest

from app.sketch3d import equations
from app.sketch3d.models import EdgeAt, Line3D, PlaneAt, Point3D, PointAt, Relation3D, Size3D, Sketch3D, Sketch3DError
from app.sketch3d.slvs_system import SlvsSystem
from app.sketch3d.solver import HOLDS, Problem
from app.sketch3d.steps import edit, read, solve
from tests.sketch3d_support import A_CORNER, A_PLANE, AN_EDGE, checked, line, made, near, off, places, point, rel, set_size, size, then

# Two lines and a point, nowhere near holding anything. In space 15 freedoms; all in the plane z = 0, 10; line l along X, 13.
PLACES = {"a": (100, 50, 20), "b": (900, 210, 90), "c": (150, 500, -60), "d": (800, 900, 300), "p": (420, 300, 160)}
FREE = {"space": 15, "plane": 10, "axis": 13}


def scene(where: str, scale: float = 1.0) -> list[dict]:
    at = dict(PLACES)
    if where == "plane":
        at = {i: (x, y, 0) for i, (x, y, _) in at.items()}
    if where == "axis":
        at["b"] = (900, 50, 20)
    steps = [point(i, *(c * scale for c in xyz)) for i, xyz in at.items()]
    steps += [line("l", "a", "b"), line("m", "c", "d")]
    if where == "plane":
        steps += [rel(f"flat_{i}", "same", ["origin", i], axes="z") for i in at]
    if where == "axis":
        steps.append(rel("x", "same", ["a", "b"], axes="yz"))
    return steps


# What each takes, how many freedoms it removes in space, on a plane and with line l along X (worked out by hand), and what of the part
# it is given. The plane stands on z = 0 and the edge lies in it.
PLANE = PlaneAt((0, 80, 0), (0.3, 1, 0))
EDGE = EdgeAt((30, 10, 0), (1, 2, 0))
CASES = {
    "same": (rel("i", "same", ["p", "a"], axes="x"), (1, 1, 1), None),
    "on_line": (rel("i", "on_line", ["p"], ["l"]), (2, 1, 2), None),
    "middle": (rel("i", "middle", ["p"], ["l"]), (3, 2, 3), None),
    "middle of points": (rel("i", "middle", ["p", "a", "c"]), (3, 2, 3), None),
    "parallel": (rel("i", "parallel", lines=["l", "m"]), (2, 1, 2), None),
    "square": (rel("i", "square", lines=["l", "m"]), (1, 1, 1), None),
    "in_line": (rel("i", "in_line", lines=["l", "m"]), (4, 2, 4), None),
    "equal": (rel("i", "equal", lines=["l", "m"]), (1, 1, 1), None),
    "in_plane": (rel("i", "in_plane", ["p", "c"], part=A_PLANE), (2, 2, 2), PLANE),
    "beside": (rel("i", "beside", lines=["m"], part=A_PLANE), (1, 1, 1), PLANE),
    "square_to": (rel("i", "square_to", lines=["m"], part=A_PLANE), (2, 1, 2), PLANE),
    "on_edge": (rel("i", "on_edge", ["p"], part=AN_EDGE), (2, 1, 2), EDGE),
    "follow": (rel("i", "follow", ["p"], part=A_CORNER), (3, 2, 3), PointAt((10, 20, 0))),
    "pinned": (rel("i", "pinned", ["p"]), (3, 2, 3), None),
    "mirror": (rel("i", "mirror", ["p", "c", "d"], axes="x"), (3, 2, 3), None),
    "length": (size("i", "length", 700, lines=["m"]), (1, 1, 1), None),
    "along": (size("i", "along", 150, ["a", "p"], axis="y"), (1, 1, 1), None),
    "slope": (size("i", "slope", 20, lines=["m"], plane="front"), (1, 1, 1), None),
    "angle": (size("i", "angle", 50, lines=["l", "m"]), (1, 1, 1), None),
    "to_line": (size("i", "to_line", 120, ["p"], ["l"]), (1, 1, 1), None),
    "to_plane": (size("i", "to_plane", 90, ["p"], part=A_PLANE), (1, 1, 1), PLANE),
}


def resolved_for(name: str, scale: float = 1.0) -> dict:
    where = CASES[name][2]
    if where is None:
        return {}
    moved = tuple(c * scale for c in where.point)
    if isinstance(where, PlaneAt):
        return {i: PlaneAt(moved, where.normal) for i in ("i", "again")}
    return {i: EdgeAt(moved, where.direction) if isinstance(where, EdgeAt) else PointAt(moved) for i in ("i", "again")}


def scaled(step: dict, scale: float) -> dict:
    return {**step, "value": step["value"] * scale} if step.get("value") and step["kind"] not in ("slope", "angle") else step


@pytest.mark.parametrize("scale", [0.01, 1, 6, 40], ids=["10mm", "1m", "6m", "40m"])
@pytest.mark.parametrize("where", FREE)
@pytest.mark.parametrize("name", CASES)
def test_each_kind_by_itself(name, where, scale):
    step, removes, _ = CASES[name]
    resolved = resolved_for(name, scale)
    start = made(*scene(where, scale))
    assert start.freedoms == FREE[where]

    answer = then(start, scaled(step, scale), resolved=resolved)
    assert answer.freedoms == FREE[where] - removes[list(FREE).index(where)]

    # The same again adds nothing: dropped when a cursor adds it, refused when the user does.
    again = {**scaled(step, scale), "id": "again"}
    with pytest.raises(Sketch3DError) as refused:
        edit(answer.state, [again], resolved)
    assert refused.value.type == "already_implied" and refused.value.detail["index"] == 0
    if step["op"] == "add_size":
        assert refused.value.detail["measured"] == pytest.approx(again["value"], rel=1e-7)
        with pytest.raises(Sketch3DError) as refused:  # and so does another value
            edit(answer.state, [{**again, "value": again["value"] * 1.1}], resolved)
        assert refused.value.type == "already_implied"
        assert refused.value.detail["measured"] == pytest.approx(again["value"], rel=1e-7)
    else:
        same = then(answer, {**again, "inferred": True}, resolved=resolved)
        assert same.dropped == ["again"]
        assert same.state == answer.state


def unsolved(steps, resolved=None) -> Problem:
    """What `steps` add, as they add it, before any solve."""
    sketch = Sketch3D()
    into = {
        "add_point": (Point3D, sketch.points), "add_line": (Line3D, sketch.lines),
        "add_relation": (Relation3D, sketch.relations), "add_size": (Size3D, sketch.sizes),
    }  # fmt: skip
    for s in steps:
        kind, things = into[s["op"]]
        things.append(kind(**{k: v for k, v in s.items() if k != "op"}))
    at, lines = equations.positions(sketch), {li.id: li for li in sketch.lines}
    return Problem(sketch, resolved or {}, {s.id: equations.side_of(s, at, lines, resolved or {}) for s in sketch.sizes})


def py_slvs_says(problem: Problem) -> list[int]:
    return [problem.slvs_system(group, problem.x).solve() for group in problem.groups()]


@pytest.mark.parametrize("scale", [0.01, 1, 6, 40], ids=["10mm", "1m", "6m", "40m"])
@pytest.mark.parametrize("where", FREE)
@pytest.mark.parametrize("name", CASES)
def test_the_gate_py_slvs_agrees_at_every_size(name, where, scale):
    """In the sketch's own units, and written in a plane where one is shared, py-slvs calls none of these over-defined."""
    assert set(py_slvs_says(unsolved([*scene(where, scale), scaled(CASES[name][0], scale)], resolved_for(name, scale)))) <= {0}


def test_the_gate_a_right_answer_that_py_slvs_calls_over_defined_is_solved():
    """Parallel lines in a sloping plane: "parallel" is two equations in space, and the plane says one of them. No coordinate is
    shared, so no plane form helps, and py-slvs answers 5. The positions are right, and that is what counts."""
    slope = PlaneAt((0, 0, 0), (0, -math.sin(0.4), math.cos(0.4)))
    up = lambda x, y: (x, y * math.cos(0.4), y * math.sin(0.4))  # noqa: E731
    steps = [point("a", *up(10, 20)), point("b", *up(500, 300)), point("c", *up(0, 400)), point("d", *up(520, 690))]
    steps += [line("l", "a", "b"), line("m", "c", "d"), rel("flat", "in_plane", "abcd", part=A_PLANE), rel("par", "parallel", lines="lm")]
    resolved = {"flat": slope}

    assert py_slvs_says(unsolved(steps, resolved)) == [5]

    answer = made(*steps, resolved=resolved)
    assert answer.freedoms == 12 - 4 - 1


def test_the_gate_a_wrong_answer_that_py_slvs_calls_solved_is_not():
    """py-slvs knows a slope only up to a half turn: a line running back along it is code 0 there, and the wrong quarter here."""
    problem = unsolved([point("b", 1000, 400, 0), line("l", "origin", "b"), size("s", "slope", 15, lines=["l"], plane="front")])
    (e,) = problem.equations
    right = (math.cos(math.radians(15)), math.sin(math.radians(15)), 0.0)
    for turn, holds in ((1, True), (-1, False)):
        at = {"origin": (0.0, 0.0, 0.0), "b": tuple(turn * c for c in right)}
        system = SlvsSystem(problem.shared, at)
        system.add_item(e.item, problem.lines, e.where, e.side, problem.scale)
        assert system.solve() == 0
        found = {"origin": at["origin"], "b": tuple(system.values()[problem.shared.root("b", k)] for k in range(3))}
        assert bool(abs(problem.residuals([e], found)[0]) < HOLDS * 10) is holds


@pytest.mark.parametrize("span", [10, 1000, 6000, 40000])
def test_one_short_line_in_a_long_frame(span):
    """The units are the whole sketch's, so a 5 mm line in 40 m still has to be right."""
    answer = made(
        point("b", span, 0, 0), point("c", span + 4, 3.1, 0.2), line("l", "origin", "b"), line("m", "b", "c"),
        rel("x", "same", ["origin", "b"], axes="yz"), size("s", "length", span, lines=["l"]),
        size("t", "length", 5, lines=["m"]), size("u", "angle", 135, lines=["l", "m"]),
    )  # fmt: skip
    assert answer.freedoms == 1  # it can turn about the long line
    assert places(answer.state)["c"][0] == pytest.approx(span + 5 * math.cos(math.radians(45)), abs=1e-6)


@pytest.mark.parametrize(
    "step",
    [
        size("i", "length", 0, lines=["l"]), size("i", "along", 0, ["a", "p"], axis="x"), size("i", "to_line", 0, ["p"], ["l"]),
        size("i", "slope", 0, lines=["l"], plane="front"), size("i", "slope", 90, lines=["l"], plane="front"),
        size("i", "angle", 0, lines=["l", "m"]), size("i", "angle", 180, lines=["l", "m"]),
    ],
)  # fmt: skip
def test_a_size_that_should_be_a_relation(step):
    with pytest.raises(Sketch3DError) as refused:
        edit(Sketch3D(), [*scene("space"), step])
    index = len(scene("space"))
    assert refused.value.detail == {"type": "invalid_step", "index": index, "reason": "use_relation"}
    sketch = made(*scene("space"), {**step, "value": 40})
    with pytest.raises(Sketch3DError) as refused:
        edit(sketch.state, [set_size("i", step["value"])])
    assert refused.value.detail["reason"] == "use_relation"


@pytest.mark.parametrize("sx", [1, -1])
@pytest.mark.parametrize("sy", [1, -1])
@pytest.mark.parametrize(("plane", "h", "v"), [("front", 0, 1), ("right", 2, 1), ("top", 0, 2)])
def test_a_slope_keeps_its_quarter(plane, h, v, sx, sy):
    at = [30.0, 30.0, 30.0]
    at[h], at[v] = 1000.0 * sx, 300.0 * sy
    answer = made(point("b", *at), line("l", "origin", "b"), size("s", "slope", 60, lines=["l"], plane=plane))
    for angle in (1, 89, 30):
        answer = then(answer, set_size("s", angle))
        b = places(answer.state)["b"]
        assert math.degrees(math.atan2(sy * b[v], sx * b[h])) == pytest.approx(angle, abs=1e-6)


def test_a_distance_keeps_its_side():
    answer = made(point("p", -40, 30, 0), size("s", "along", 500, ["origin", "p"], axis="x"))
    assert near(places(answer.state)["p"], (-500, 30, 0))
    for value in (3, 90000):
        answer = then(answer, set_size("s", value))
        assert places(answer.state)["p"][0] == -value
    level = made(point("p", 0, 30, 0), size("s", "along", 500, ["origin", "p"], axis="x"))
    assert places(level.state)["p"][0] == 500  # level with each other: the positive side


def test_a_face_that_moves_past_a_point_does_not_turn_its_distance_over():
    low, high = {"s": PlaneAt((0, 0, 0), (0, 1, 0))}, {"s": PlaneAt((0, 400, 0), (0, 1, 0))}
    answer = made(point("p", 5, 90, 7), size("s", "to_plane", 100, ["p"], part=A_PLANE), resolved=low)
    assert places(answer.state)["p"] == (5, 100, 7)
    moved = solve(answer.state, high, before=low)
    assert moved.solved and near(places(moved.state)["p"], (5, 500, 7))


def test_what_follows_the_part_moves_with_it():
    corner = {"f": PointAt((100, 200, 300))}
    answer = made(
        point("p", 90, 190, 310), point("q", 500, 190, 310), line("l", "p", "q"), rel("f", "follow", ["p"], part=A_CORNER),
        rel("x", "same", ["p", "q"], axes="yz"), size("s", "length", 400, lines=["l"]), resolved=corner,
    )  # fmt: skip
    assert answer.freedoms == 0 and answer.shared == {"p": [0, 0, 0], "q": [0, 0, 0]}
    moved = solve(answer.state, {"f": PointAt((-900, 50, 0))})
    assert moved.solved and near(places(moved.state)["q"], (-500, 50, 0))
    lost = solve(answer.state, {})  # it stays where it was, and is said to be lost
    assert lost.solved and lost.state == answer.state and {"type": "lost_reference", "id": "f"} in lost.warnings


def test_a_sketch_the_part_no_longer_allows_keeps_its_shape_and_says_so():
    both = {"f": PointAt((0, 0, 0)), "g": PointAt((300, 0, 0))}
    answer = made(
        point("p", 0, 0, 0), point("q", 300, 0, 0), point("r", 150, 100, 0), line("l", "p", "r"), line("m", "r", "q"),
        rel("f", "follow", ["p"], part=A_CORNER), rel("g", "follow", ["q"], part=A_CORNER),
        size("s", "length", 200, lines=["l"]), size("t", "length", 200, lines=["m"]), resolved=both,
    )  # fmt: skip
    apart = {**both, "g": PointAt((500, 0, 0))}
    after = solve(answer.state, apart)
    assert not after.solved and after.state == answer.state
    (warning,) = after.warnings
    assert warning["type"] == "cannot_solve" and set(warning["blamed"]) == {"f", "g", "s", "t"}


def test_both_ends_of_a_line_on_one_corner_is_a_collapse():
    corner = {"f": PointAt((0, 0, 0)), "g": PointAt((0, 0, 0))}
    with pytest.raises(Sketch3DError) as refused:
        made(point("p", 0, 0, 5), point("q", 300, 0, 0), line("l", "p", "q"), rel("f", "follow", ["p"], part=A_CORNER),
             rel("g", "follow", ["q"], part=A_CORNER), resolved=corner)  # fmt: skip
    assert refused.value.detail == {"type": "collapses_line", "index": 4, "line_id": "l"}


def test_along_x_and_along_y_on_one_line_is_refused():
    start = made(point("b", 100, 100, 0), line("l", "origin", "b"), rel("x", "same", ["origin", "b"], axes="yz"))
    for step in (rel("y", "same", ["origin", "b"], axes="xz"), rel("y", "same", ["origin", "b"], axes="x", inferred=True)):
        with pytest.raises(Sketch3DError) as refused:
            edit(start.state, [step])
        assert refused.value.detail == {"type": "collapses_line", "index": 0, "line_id": "l"}


def test_a_level_line_does_not_have_to_be_said_twice():
    """A line parallel to one along X is along X: a shared coordinate, not an equation that could fight."""
    answer = made(*scene("axis"), rel("i", "parallel", lines=["m", "l"]), rel("on", "on_line", ["p"], ["m"]))
    y = {i: answer.shared[i][1] for i in "abcdp"}
    assert y["a"] == y["b"] and y["c"] == y["d"] == y["p"] != y["a"]


def test_the_users_own_come_before_what_a_cursor_added():
    """Four levels drawn by the cursor and one height. A second height the drawing already gives is the user's to add: what the cursor
    added gives way. Two heights of the user's own that say the same are refused."""
    goal = [
        point("b", 0, 700, 0), point("c", 900, 700, 0), point("d", 900, 0, 0),
        line("ab", "origin", "b"), line("bc", "b", "c"), line("cd", "c", "d"),
        rel("up", "same", ["origin", "b"], axes="xz", inferred=True), rel("top", "same", ["b", "c"], axes="yz", inferred=True),
        rel("down", "same", ["c", "d"], axes="xz", inferred=True), rel("floor", "same", ["origin", "d"], axes="y", inferred=True),
        size("h", "along", 750, ["origin", "b"], axis="y"), size("w", "length", 1200, lines=["bc"]),
    ]  # fmt: skip
    answer = made(*goal)
    assert answer.freedoms == 0 and not answer.dropped
    second = then(answer, size("h2", "along", 750, ["d", "c"], axis="y"))
    assert second.freedoms == 0 and second.dropped == ["floor"]
    with pytest.raises(Sketch3DError) as refused:
        edit(second.state, [size("h3", "along", 750, ["d", "c"], axis="y")])
    assert refused.value.detail == {"type": "already_implied", "index": 0, "measured": 750.0}
    with pytest.raises(Sketch3DError) as refused:
        edit(answer.state, [size("h2", "along", 800, ["d", "c"], axis="y")])
    assert refused.value.detail == {"type": "cannot_solve", "index": 0, "blamed": ["h", "h2", "top", "floor"]}


def test_a_straight_three_point_row_is_not_taken_for_implied():
    """200 from end to end is true only because the two lines of 100 are in line now: to first order it says nothing new."""
    answer = made(
        point("b", 100, 0, 0), point("c", 200, 0, 0), line("l", "origin", "b"), line("m", "b", "c"),
        size("s", "length", 100, lines=["l"]), size("t", "length", 100, lines=["m"]),
        size("u", "along", 200, ["origin", "c"], axis="x"),
    )  # fmt: skip
    assert [s.id for s in answer.state.sizes] == ["s", "t", "u"]


def test_a_size_that_cannot_be_had_changes_nothing_and_names_what_is_to_blame():
    triangle = [
        point("b", 300, 0, 0), point("c", 100, 200, 0), line("l", "origin", "b"), line("m", "b", "c"), line("n", "c", "origin"),
        size("s", "length", 300, lines=["l"]), size("t", "length", 250, lines=["m"]), size("u", "length", 250, lines=["n"]),
        point("far", 5000, 0, 0), point("away", 5000, 700, 0), line("o", "far", "away"), size("v", "length", 700, lines=["o"]),
    ]  # fmt: skip
    answer = made(*triangle)
    before = places(answer.state)
    with pytest.raises(Sketch3DError) as refused:
        edit(answer.state, [set_size("v", 800), set_size("s", 501)])
    assert refused.value.detail == {"type": "cannot_solve", "index": 1, "blamed": ["s", "t", "u"]}
    assert places(answer.state) == before
    then(answer, set_size("s", 499))  # this one can


def test_two_loose_frames_do_not_touch_each_other():
    frame = lambda n, x: [  # noqa: E731
        point(f"a{n}", x, 3, 5), point(f"b{n}", x + 400, 60, 9), point(f"c{n}", x + 90, 300, 40),
        line(f"l{n}", f"a{n}", f"b{n}"), line(f"m{n}", f"b{n}", f"c{n}"), line(f"n{n}", f"c{n}", f"a{n}"),
        *(size(f"{s}{n}", "length", v, lines=[f"{li}{n}"]) for s, li, v in (("s", "l", 410), ("t", "m", 390), ("u", "n", 330))),
    ]  # fmt: skip
    answer = made(*frame(1, 0), *frame(2, 9000))
    assert answer.freedoms == 12
    other = then(answer, set_size("s2", 200))
    before, after = places(answer.state), places(other.state)
    assert all(before[i] == after[i] for i in ("a1", "b1", "c1"))
    groups = lambda n: {g for i in "abc" for g in answer.shared[f"{i}{n}"]}  # noqa: E731
    assert not groups(1) & groups(2)


def test_freedoms_and_what_is_free():
    answer = made(point("b", 100, 0, 0), point("c", 100, 90, 0), point("d", 7, 8, 9), line("l", "origin", "b"), line("m", "b", "c"),
                  rel("x", "same", ["origin", "b"], axes="yz"), size("s", "length", 100, lines=["l"]),
                  rel("y", "same", ["b", "c"], axes="xz"))  # fmt: skip
    assert answer.freedoms == 4 and answer.free_point_ids == ["c", "d"]
    assert answer.shared["b"] == [0, 0, 0] and answer.shared["c"][0] == answer.shared["c"][2] == 0 != answer.shared["c"][1]
    assert len({answer.shared["c"][1], *answer.shared["d"]}) == 4


def test_solving_a_solved_sketch_again_moves_nothing():
    for scale in (0.01, 1, 40):
        steps = [*scene("space", scale), rel("i", "square", lines="lm"), size("s", "angle", 40, lines="ln")]
        steps.insert(7, line("n", "b", "c"))
        answer = made(*steps, size("t", "to_line", 77.7 * scale, ["p"], ["l"]), size("u", "length", 333.3 * scale, lines=["m"]))
        assert solve(answer.state) == read(answer.state) == answer


def test_reading_does_not_solve():
    answer = made(point("b", 100, 0, 0), line("l", "origin", "b"), size("s", "length", 100, lines=["l"]))
    assert read(answer.state) == answer
    answer.state.points[0].x = 90
    wrong = read(answer.state)
    assert not wrong.solved and places(wrong.state)["b"] == (90, 0, 0)
    assert off(solve(wrong.state).state) == {"s": 0.0}


def test_reading_says_that_a_corner_has_moved_away_from_its_point():
    """Also when nothing else is on the point: the solver has its coordinates from the corner, and would find nothing wrong."""
    answer = made(point("b", 1, 2, 3), rel("f", "follow", ["b"], part=A_CORNER), resolved={"f": PointAt((1, 2, 3))})
    now = {"f": PointAt((1, 2, 9))}
    assert not read(answer.state, now).solved
    assert places(solve(answer.state, now).state)["b"] == (1, 2, 9)


def test_a_line_that_ends_up_with_no_length_is_a_collapse():
    """ "Along X" on a line that was drawn along Y: its end may still go anywhere along X, but where it is now is the start."""
    start = made(point("b", 0, 100, 0), point("c", 0, 100, 50), line("l", "origin", "b"), line("m", "b", "c"))
    with pytest.raises(Sketch3DError) as refused:
        edit(
            start.state, [{"op": "set_line", "id": "m", "construction": True}, rel("x", "same", ["origin", "b"], axes="yz", inferred=True)]
        )
    assert refused.value.detail == {"type": "collapses_line", "index": 1, "line_id": "l"}


# Found by the first review of the pull request.


@pytest.mark.parametrize("short", [100, 20, 5, 1])
def test_a_short_line_does_not_make_a_row_look_implied(short):
    row = [
        point("b", 20000, 0, 0), point("c", 40000, 0, 0), point("k", 20000, short, 0), point("r", 40000, 900, 0),
        line("l", "origin", "b"), line("m", "b", "c"), line("n", "b", "k"), line("o", "c", "r"),
        size("s", "length", 20000, lines=["l"]), size("t", "length", 20000, lines=["m"]), size("u", "length", short, lines=["n"]),
    ]  # fmt: skip
    answer = made(*row)
    assert len(then(answer, size("w", "along", 40000, ["origin", "c"], axis="x")).state.sizes) == 4
    held = then(answer, size("w", "along", 40000, ["origin", "r"], axis="x"))
    level = then(held, rel("i", "same", ["c", "r"], axes="xz", inferred=True))
    assert level.dropped == [] and level.warnings == [] and level.state.relations[0].axes == "xz"
    # What is implied is still found.
    with pytest.raises(Sketch3DError) as refused:
        edit(answer.state, [size("again", "length", short, lines=["n"])])
    assert refused.value.type == "already_implied"


@pytest.mark.parametrize("noise", [1e-12, 1e-7, 9e-7, 2e-6])
def test_the_noise_of_a_parts_coordinates(noise):
    face = {"p": PlaneAt((0, noise, 0), (0, 1, 0))}
    level = [point("a", 0, 5, 0), point("b", 30, 5, 0), line("l", "a", "b"), rel("y", "same", ["origin", "a"], axes="y"),
             rel("p", "in_plane", ["b"], part=A_PLANE), size("s", "length", 30, lines=["l"])]  # fmt: skip
    checked(edit(Sketch3D(), level, face), face, to=1.1e-6)  # what is nearer than a millionth of a mm is one place
    corner = {"f": PointAt((0, noise, 0))}
    level = [point("a", 1, 0, 0), point("b", 30, 0, 0), line("l", "a", "b"), rel("f", "follow", ["a"], part=A_CORNER),
             rel("y", "same", ["origin", "b"], axes="y"), size("s", "length", 60, lines=["l"])]  # fmt: skip
    answer = checked(edit(Sketch3D(), level, corner), corner, to=1.1e-6)
    assert solve(answer.state, corner).solved


IN_A_ROW = [point("b", 1000, 0, 0), point("c", 1800, 0, 0), line("l", "origin", "b"), line("m", "b", "c")]
IN_AN_L = [point("b", 1000, 0, 0), point("c", 1000, 800, 0), line("l", "origin", "b"), line("m", "b", "c")]


@pytest.mark.parametrize("flat", [True, False])
@pytest.mark.parametrize(
    ("drawn", "step"),
    [
        (IN_A_ROW, size("i", "angle", 135, lines=["l", "m"])), (IN_A_ROW, rel("i", "square", lines=["l", "m"])),
        (IN_AN_L, rel("i", "parallel", lines=["l", "m"])), (IN_AN_L, rel("i", "in_line", lines=["l", "m"])),
        ([*IN_A_ROW, point("p", 300, 0, 0)], size("i", "to_line", 50, ["p"], ["l"])),
    ],
)  # fmt: skip
def test_lines_that_start_exactly_in_a_row_or_square(drawn, step, flat):
    """Nothing says which way to turn, so it goes one way, and always the same one."""
    level = [rel(f"z{i}", "same", ["origin", i], axes="z") for i in "bc"] if flat else []
    answer = made(*drawn, *level, step)
    assert made(*drawn, *level, step) == answer


def test_what_brings_a_line_together_is_named():
    apart = {"f": PointAt((0, 0, 0)), "g": PointAt((300, 0, 0))}
    answer = made(point("p", 0, 0, 0), point("q", 300, 0, 0), line("l", "p", "q"), rel("f", "follow", ["p"], part=A_CORNER),
                  rel("g", "follow", ["q"], part=A_CORNER), resolved=apart)  # fmt: skip
    after = solve(answer.state, {**apart, "g": apart["f"]})
    assert after.warnings[-1] == {"type": "cannot_solve", "blamed": ["f", "g"], "line_id": "l"} and after.state == answer.state


@pytest.mark.parametrize("slope", [0, 0.5])
def test_opening_a_corner_moves_only_what_it_must(slope):
    """Lines in a row, on the floor or sloping, with a post square to one of them."""
    row = [point("b", 1000, 1000 * slope, 0), point("c", 1800, 1800 * slope, 0), line("l", "origin", "b"), line("m", "b", "c")]
    start = made(*row, point("e", 1000, 1000 * slope, 700), line("n", "b", "e"), rel("eq", "square", lines=["l", "n"]))
    before = places(start.state)
    after = places(then(start, size("i", "angle", 135, lines=["l", "m"])).state)
    assert abs(after["b"][2]) < 50 and abs(after["c"][2]) < 50 and math.dist(after["e"], before["e"]) < 250  # it opens upwards
    for p in "bc":
        assert abs(math.hypot(*after[p]) / math.hypot(*before[p]) - 1) < 0.08
