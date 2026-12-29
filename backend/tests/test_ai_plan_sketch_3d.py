"""An AI plan's `sketch_3d` step and `box_frame`, and Sweep along its lines: the schema, the dry run, and the call that builds it for
real (docs/3d-sketch-worker-briefs.md, brief F)."""

import math

import pytest

from app.document import ai_plan_sketch_3d
from app.sketch.store import all_sketches
from tests.wall_helpers import client, new_part, ok, only_body, post_sweep, volume

# A handrail: two posts and a rail, bent at the top corners.
RAIL = {
    "local_id": "rail",
    "kind": "sketch_3d",
    "points": {"foot_a": [0, 0, 0], "top_a": [0, 900, 0], "top_b": [1500, 900, 0], "foot_b": [1500, 0, 0]},
    "lines": [["foot_a", "top_a"], ["top_a", "top_b"], ["top_b", "foot_b"]],
    "bends": {"top_a": 100, "top_b": 100},
}
RUN = ["rail/foot_a-top_a", "rail/top_a-top_b", "rail/top_b-foot_b"]
PROFILE = [
    {"local_id": "s", "kind": "sketch", "plane": "XZ"},
    {"local_id": "c", "kind": "sketch_point", "sketch_feature_id": "s", "x": 0, "y": 0},
    {"local_id": "o", "kind": "sketch_circle", "sketch_feature_id": "s", "center_point_id": "c", "radius": 21.2},
]
# 42.4 x 2 tube along the run: two legs of 1500 and 900 less the two bends' corners.
TUBE_AREA = math.pi * (21.2**2 - 19.2**2)
RUN_LENGTH = 900 + 1500 + 900 - 2 * (2 * 100 - math.pi * 100 / 2)


def tube(*refs: str, **more) -> dict:
    step = {"local_id": "tube", "kind": "sweep", "sketch_feature_id": "s", "path_refs": list(refs), "mode": "boss"}
    return {**step, "thickness": 2, "thickness_direction": "inward", **more}


def validate(part_id: str, *steps, **more) -> dict[str, dict]:
    body = {"version": 1, "steps": list(steps), **more}
    response = ok(client.post(f"/document/parts/{part_id}/ai-plan/validate", json=body), 200)
    return {result["local_id"]: result for result in response["results"]}


def feature_list(part_id: str) -> list[dict]:
    return ok(client.get(f"/document/parts/{part_id}/features"), 200)


def build(part_id: str, step: dict, **params):
    return client.post(f"/document/parts/{part_id}/ai-sketch-3d-features", json=step, params=params)


def frame(**more) -> dict:
    return {"local_id": "f", "kind": "sketch_3d", "box_frame": {"width": 600, "depth": 400, "height": 500}, **more}


def square(sizes: list[dict]) -> dict:
    return {
        "local_id": "f",
        "kind": "sketch_3d",
        "points": {"a": [0, 0, 0], "b": [100, 0, 0], "c": [100, 100, 0], "d": [0, 100, 0]},
        "lines": [["a", "b"], ["b", "c"], ["c", "d"], ["d", "a"]],
        "sizes": sizes,
    }


def length(a: str, b: str, value: float) -> dict:
    return {"kind": "length", "points": [a, b], "value": value}


def places(sketch: dict) -> dict[str, tuple]:
    return {p["id"]: (p["x"], p["y"], p["z"]) for p in sketch["state"]["points"]}


def test_health_lists_it() -> None:
    assert "ai_plan.sketch_3d" in client.get("/health").json()["api_features"]


def test_dry_run_of_a_bent_handrail_and_its_tube_saves_nothing() -> None:
    part = new_part()
    sketches_before = set(all_sketches())

    results = validate(part, RAIL, *PROFILE, tube(*RUN))

    assert all(r["ok"] for r in results.values()), results
    assert results["rail"]["warnings"] == ["loose ends (only one line there): foot_a, foot_b"]
    assert feature_list(part) == []
    assert set(all_sketches()) == sketches_before


def test_a_bent_handrail_built_and_swept() -> None:
    part = new_part()
    made = ok(build(part, RAIL))
    ids = {line["id"] for line in made["state"]["lines"]}
    assert ids == {"foot_a-top_a", "top_a-top_b", "foot_b-top_b"}  # the two names in order
    assert {(b["point_id"], b["radius"]) for b in made["state"]["bends"]} == {("top_a", 100), ("top_b", 100)}
    assert sorted(r["axes"] for r in made["state"]["relations"] if r["inferred"]) == ["xz", "xz", "yz"]
    assert made["solved"] and places(made)["top_b"] == (1500, 900, 0)

    profile = ok(client.post(f"/document/parts/{part}/features/sketch", json={"plane": "XZ"}))
    sketch = profile["sketch_id"]
    centre = ok(client.post(f"/sketch/sketches/{sketch}/points", json={"x": 0, "y": 0}))["id"]
    ok(client.post(f"/sketch/sketches/{sketch}/circles", json={"center_point_id": centre, "radius": 21.2}))
    path = [{"sketch_3d_feature_id": made["id"], "sketch_3d_line_id": line_id} for line_id in ["foot_a-top_a", "top_a-top_b", "foot_b-top_b"]]
    ok(post_sweep(part, profile, path, thickness=2, thickness_direction="inward"))

    assert volume(only_body(part)) == pytest.approx(TUBE_AREA * RUN_LENGTH, rel=2e-3)


@pytest.mark.parametrize(
    "change, type_, words",
    [
        ({"lines": [["foot_a", "topp"]]}, "unknown_point_name", "lines[0]: there is no point \"topp\""),
        ({"bends": {"nope": 5}}, "unknown_point_name", "bends[\"nope\"]"),
        ({"sizes": [length("foot_a", "up", 5)]}, "unknown_point_name", "sizes[0]: there is no point \"up\""),
        ({"sizes": [length("foot_a", "top_b", 5)]}, "sketch_3d_size", "no line between \"foot_a\" and \"top_b\""),
        ({"sizes": [{"kind": "along", "points": ["foot_a", "top_b"], "value": 5}]}, "sketch_3d_size", "needs an \"axis\""),
        ({"sizes": [length("foot_a", "top_a", 0)]}, "sketch_3d_use_relation", "sizes[0] (length foot_a-top_a)"),
        ({"lines": [["foot_a", "foot_a"]]}, "sketch_3d_line", "two different points"),
        ({"lines": [["foot_a", "top_a"], ["top_a", "foot_a"]]}, "sketch_3d_line", "listed twice"),
        ({"points": {**RAIL["points"], "other": [0, 900, 0]}}, "sketch_3d_same_place", "use one name for one corner"),
        ({"points": {**RAIL["points"], "a-b": [1, 2, 3]}}, "bad_point_name", "a-b"),
        ({"points": {**RAIL["points"], "origin": [1, 2, 3]}}, "bad_point_name", "origin"),
        ({"bends": {"foot_a": 10}}, "sketch_3d_bend_corner", "bend at foot_a"),
        ({"bends": {"top_a": 2000}}, "sketch_3d_bend_too_short", "bend at top_a"),
        ({"lines": [["foot_a", "top_a"], ["foot_a", "mid"]], "points": {**RAIL["points"], "mid": [0, 400, 0]}, "bends": {}},
         "sketch_3d_line_over_line", "line foot_a-mid"),
        ({"lines": [], "bends": {}}, "sketch_3d_empty", "needs lines or a box_frame"),
    ],
)
def test_the_dry_run_says_what_is_wrong(change: dict, type_: str, words: str) -> None:
    error = validate(new_part(), {**RAIL, **change})["rail"]["error"]
    assert error["type"] == type_, error
    assert words in error["message"]


def test_the_call_refuses_what_the_dry_run_refuses() -> None:
    part = new_part()
    response = build(part, {**RAIL, "bends": {"foot_a": 10}})
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "sketch_3d_bend_corner"
    assert feature_list(part) == []


@pytest.mark.parametrize(
    "refs, type_, words",
    [
        (["rail/foot_a-top_b"], "unknown_3d_line", "its lines are foot_a-top_a, foot_b-top_b, top_a-top_b"),
        (["rail/foot_a"], "unknown_3d_line", "no line \"foot_a\""),
        (["rail"], "wrong_kind_reference", "rail/<name>-<name>"),
        (["rai/foot_a-top_a"], "unknown_local_id", ""),
        (["rail/foot_a-top_a", "rail/top_b-foot_b"], "disconnected_path", "path_refs[1]"),
    ],
)
def test_the_dry_run_says_which_path_ref_is_wrong(refs: list[str], type_: str, words: str) -> None:
    error = validate(new_part(), RAIL, *PROFILE, tube(*refs))["tube"]["error"]
    assert error["type"] == type_, error
    assert words in error.get("message", "")


def test_a_path_ref_may_name_the_ends_either_way_round() -> None:
    results = validate(new_part(), RAIL, *PROFILE, tube("rail/top_a-foot_a", "rail/top_b-top_a", "rail/foot_b-top_b"))
    assert results["tube"]["ok"], results["tube"]


def test_a_failed_sketch_fails_the_sweep_along_it() -> None:
    results = validate(new_part(), {**RAIL, "bends": {"foot_a": 10}}, *PROFILE, tube(*RUN))
    assert results["tube"]["error"]["type"] == "depends_on_failed_step"


def test_a_disabled_3d_sketch() -> None:
    results = validate(new_part(), RAIL, disabled_kinds=["sketch_3d"])
    assert results["rail"]["error"] == {"type": "kind_disabled", "kind": "sketch_3d"}


def test_a_large_frame_with_every_member_sized_is_not_solved_once_for_each_size(monkeypatch) -> None:
    places = {f"p{i}_{j}_{k}": [1000 * i, 800 * j, 1200 * k] for i in range(4) for j in range(3) for k in range(3)}
    lines = [[a, b] for a in places for b in places if sum(int(p != q) for p, q in zip(a[1:].split("_"), b[1:].split("_"))) == 1]
    lines = [[a, b] for a, b in lines if sum(int(q) - int(p) for p, q in zip(a[1:].split("_"), b[1:].split("_"))) == 1]
    sizes = [{"kind": "length", "points": [a, b], "value": math.dist(places[a], places[b])} for a, b in lines]
    edits = []
    really = ai_plan_sketch_3d.sketch_steps.edit
    monkeypatch.setattr(ai_plan_sketch_3d.sketch_steps, "edit", lambda *a, **more: edits.append(1) or really(*a, **more))
    made = ok(build(new_part(), {"local_id": "f", "kind": "sketch_3d", "points": places, "lines": lines, "sizes": sizes}))
    assert len(lines) == 75 and len(made["state"]["sizes"]) == 7  # one for each step of the grid
    assert len(edits) < 10


def test_a_box_frame() -> None:
    made = ok(build(new_part(), frame()))
    at = places(made)
    assert at["bottom_back_left"] == (0, 0, 0)
    assert at["top_front_right"] == (600, 500, 400)
    assert at["bottom_front_left"] == (0, 0, 400)
    assert len(made["state"]["lines"]) == 12
    assert sorted(s["value"] for s in made["state"]["sizes"]) == [400, 500, 600]
    assert made["freedoms"] == 3  # it can only be moved


def test_a_box_frame_on_feet_with_a_brace_and_a_further_leg() -> None:
    step = frame(
        points={"ground": [0, -100, 0]},
        lines=[["bottom_back_left", "top_front_right"], ["bottom_back_left", "ground"], ["top_back_left", "top_back_right"]],
    )
    step["box_frame"]["feet"] = False
    part = new_part()
    results = validate(part, step)
    assert results["f"]["ok"], results["f"]
    assert "bottom_front_left" in results["f"]["warnings"][0]

    made = ok(build(part, step))
    ids = {line["id"] for line in made["state"]["lines"]}
    assert len(ids) == 10  # 8 of the box, the brace and the leg; the top edge listed again is the one there is
    assert {"bottom_back_left-top_front_right", "bottom_back_left-ground"} <= ids
    assert "bottom_back_left-bottom_back_right" not in ids


@pytest.mark.parametrize(
    "step, type_, words",
    [
        (frame(points={"top_back_left": [1, 1, 1]}), "bad_point_name", "corner of the box_frame"),
        (frame(lines=[["origin", "top_back_left"]]), "sketch_3d_same_place", "use one name"),
        (frame(bends={"top_back_left": 10}), "sketch_3d_bend_corner", "bend at top_back_left"),
        ({"local_id": "f", "kind": "sketch_3d", "box_frame": {"width": 0, "depth": 4, "height": 4}}, "sketch_3d_value", "more than 0"),
    ],
)
def test_a_box_frame_that_is_wrong(step: dict, type_: str, words: str) -> None:
    error = validate(new_part(), step)["f"]["error"]
    assert error["type"] == type_, error
    assert words in error["message"]


def test_a_size_that_says_what_is_already_so_is_left_out() -> None:
    # Opposite sides of a rectangle: the second says nothing new, which the edit call refuses.
    step = square([length("a", "b", 100), length("c", "d", 100), length("b", "c", 80)])
    made = ok(build(new_part(), step))
    assert sorted(s["value"] for s in made["state"]["sizes"]) == [80, 100]
    at = places(made)
    assert math.dist(at["b"], at["c"]) == pytest.approx(80)
    assert math.dist(at["c"], at["d"]) == pytest.approx(100)
    # Every line still along its axis, as inferred as before: nothing was pushed out by the second size.
    assert all(r["inferred"] for r in made["state"]["relations"])
    assert at["a"][1] == at["b"][1] and at["c"][1] == at["d"][1] and at["a"][0] == at["d"][0] and at["b"][0] == at["c"][0]
    assert made["freedoms"] == 3


@pytest.mark.parametrize("diagonal", [141.42, 141.4])
@pytest.mark.parametrize("first", [True, False])
def test_a_rounded_diagonal_is_left_out_not_a_side(diagonal: float, first: bool) -> None:
    sides = [length("a", "b", 100), length("b", "c", 100)]
    brace = [length("a", "c", diagonal)]
    step = {
        "local_id": "f",
        "kind": "sketch_3d",
        "points": {"a": [0, 0, 0], "b": [100, 0, 0], "c": [100, 100, 0]},
        "lines": [["a", "b"], ["b", "c"], ["a", "c"]],
        "sizes": brace + sides if first else sides + brace,
    }
    result = validate(new_part(), step)["f"]
    assert result["ok"] and not result.get("warnings"), result
    made = ok(build(new_part(), step))
    assert sorted(s["value"] for s in made["state"]["sizes"]) == [100, 100]
    at = places(made)
    assert at["c"] == pytest.approx((100, 100, 0), abs=1e-6)


@pytest.mark.parametrize("diagonal", [141.42, 141.4])
def test_two_rounded_diagonals_are_both_left_out(diagonal: float) -> None:
    step = square([length("a", "b", 100), length("b", "c", 100), length("a", "c", diagonal), length("b", "d", diagonal)])
    step["lines"] += [["a", "c"], ["b", "d"]]
    result = validate(new_part(), step)["f"]
    assert result["ok"] and not result.get("warnings"), result
    made = ok(build(new_part(), step))
    assert sorted(s["value"] for s in made["state"]["sizes"]) == [100, 100]


def test_rounded_rafters_of_a_gable_are_left_out() -> None:
    along = [{"kind": "along", "points": ["l", "a"], "axis": axis, "value": v} for axis, v in (("x", 1000), ("y", 500))]
    step = {
        "local_id": "g",
        "kind": "sketch_3d",
        "points": {"l": [0, 0, 0], "r": [2000, 0, 0], "a": [1000, 500, 0]},
        "lines": [["l", "r"], ["l", "a"], ["r", "a"]],
        "sizes": along + [length("l", "r", 2000), length("l", "a", 1118.03), length("r", "a", 1118.03)],
    }
    result = validate(new_part(), step)["g"]
    assert result["ok"] and not result.get("warnings"), result
    step["sizes"][3]["value"] = 1200
    assert not validate(new_part(), step)["g"]["ok"]


def test_sizes_that_move_points_are_said() -> None:
    result = validate(new_part(), square([length("b", "c", 80)]))["f"]
    assert result["ok"]
    assert "points were moved" in result["warnings"][0]


def test_sizes_that_contradict_each_other_are_refused() -> None:
    error = validate(new_part(), square([length("a", "b", 100), length("c", "d", 150)]))["f"]["error"]
    assert error["type"].startswith("sketch_3d_")
    assert "asks for 100, but the lines and the other sizes already make it 150" in error["message"]


def test_an_existing_3d_sketch_cannot_anchor_a_2d_step() -> None:
    part = new_part()
    made = ok(build(part, RAIL))
    step = {"local_id": "p", "kind": "sketch_point", "sketch_feature_id": f"existing:{made['id']}", "x": 0, "y": 0}
    error = validate(part, step)["p"]["error"]
    assert error["type"] == "existing_id_not_allowed_here"
    assert "3D sketch" in error["message"]


def test_it_goes_in_at_the_bar() -> None:
    part = new_part()
    first = ok(build(part, RAIL))
    second = ok(build(part, frame(), insert_before=first["id"]))
    assert [f["id"] for f in feature_list(part)] == [second["id"], first["id"]]


def test_a_sweep_along_one_made_at_the_bar() -> None:
    # As the app builds a plan on a rolled-back Part: every call takes the same `insert_before`.
    part = new_part()
    later = ok(build(part, frame()))["id"]
    bar = {"insert_before": later}
    made = ok(build(part, RAIL, **bar))["id"]
    profile = ok(client.post(f"/document/parts/{part}/features/sketch", json={"plane": "XZ"}, params=bar))
    point = ok(client.post(f"/sketch/sketches/{profile['sketch_id']}/points", json={"x": 0, "y": 0}))
    ok(client.post(f"/sketch/sketches/{profile['sketch_id']}/circles", json={"center_point_id": point["id"], "radius": 21.2}))
    swept = ok(
        client.post(
            f"/document/parts/{part}/sweep-features",
            json={
                "sketch_feature_id": profile["id"],
                "path_refs": [{"sketch_3d_feature_id": made, "sketch_3d_line_id": line} for line in ("foot_a-top_a", "top_a-top_b")],
                "mode": "boss",
            },
            params=bar,
        )
    )
    assert [f["id"] for f in feature_list(part)] == [made, profile["id"], swept["id"], later]
