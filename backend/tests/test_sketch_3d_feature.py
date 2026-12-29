"""3D sketch Features through the API: the four calls and their errors, what is made along a 3D line, the native file, AI plans
(docs/3d-sketch-worker-briefs.md, brief B). What a sketch follows in the Part is in `test_sketch_3d_references.py`."""

import copy
import json
import math

import pytest
from OCC.Core.BRepCheck import BRepCheck_Analyzer

from app.document.remint_identity import remint_native_identity
from tests.sketch3d_support import line, point, rel, set_size, size
from tests.test_extrude_end_conditions import block, feature, refused
from tests.wall_helpers import bodies, chain_sketch, client, export_native, import_native, mesh, new_part, new_sketch, ok, only_body
from tests.wall_helpers import line as flat_line
from tests.wall_helpers import point as flat_point
from tests.wall_helpers import post_extrude, post_sweep, volume

SQUARE = [(-5, -5), (5, -5), (5, 5), (-5, 5)]
# Up Z, along X, then up Y: three corners that are not in one plane.
BENT = [point("a", 0, 0, 0), point("b", 0, 0, 100), point("c", 80, 0, 100), point("d", 80, 60, 100)]
BENT += [line("ab", "a", "b"), line("bc", "b", "c"), line("cd", "c", "d")]
# Every line of it along its axis, from the origin; `s` is the length of the last.
SQUARED = [rel("o", "same", ["a", "origin"], axes="xyz"), rel("z", "same", ["a", "b"], axes="xy"), rel("x", "same", ["b", "c"], axes="yz")]
SQUARED += [rel("y", "same", ["c", "d"], axes="xz"), size("s", "length", 60, lines=["cd"])]
ANSWER = {"id", "type", "state", "solved", "freedoms", "free_point_ids", "shared", "dropped", "made", "warnings"}


def url(part_id: str, sketch: dict | None = None, call: str = "") -> str:
    return f"/document/parts/{part_id}/sketch-3d-features" + (f"/{sketch['id']}{call}" if sketch else "")


def new_sketch_3d(part_id: str, *steps, **params) -> dict:
    made = ok(client.post(url(part_id), json={}, params=params))
    return edited(part_id, made, *steps) if steps else made


def edit(part_id: str, sketch: dict, *steps, **more):
    return client.post(url(part_id, sketch, "/edit"), json={"steps": list(steps), **more})


def edited(part_id: str, sketch: dict, *steps, **more) -> dict:
    return ok(edit(part_id, sketch, *steps, **more), 200)


def read(part_id: str, sketch: dict) -> dict:
    return ok(client.get(url(part_id, sketch)), 200)


def put_state(part_id: str, sketch: dict, state: dict):
    return client.put(url(part_id, sketch, "/state"), json={"state": state})


def at(sketch: dict) -> dict[str, tuple]:
    return {p["id"]: (p["x"], p["y"], p["z"]) for p in sketch["state"]["points"]}


def path_3d(sketch: dict, *line_ids: str) -> list[dict]:
    return [{"sketch_3d_feature_id": sketch["id"], "sketch_3d_line_id": line_id} for line_id in line_ids]


def ref_3d(sketch: dict, kind: str, entity_id: str) -> dict:
    return {"sketch_3d_ref": {"feature_id": sketch["id"], "entity_type": kind, "entity_id": entity_id}}


def feature_ids(part_id: str) -> list[str]:
    return [f["id"] for f in ok(client.get(f"/document/parts/{part_id}/features"), 200)]


def bent_tube(part_id: str, *more, line_ids=("ab", "bc", "cd")) -> tuple[dict, dict]:
    sketch = new_sketch_3d(part_id, *BENT, *more)
    return sketch, ok(post_sweep(part_id, chain_sketch(part_id, SQUARE, closed=True), path_3d(sketch, *line_ids)))


# --- The calls


def test_a_new_sketch_is_empty_and_listed_with_its_state():
    part_id = new_part()
    made = new_sketch_3d(part_id)
    assert ANSWER <= set(made)
    assert (made["type"], made["solved"], made["freedoms"], made["warnings"]) == ("sketch_3d", True, 0, [])
    assert made["state"] == {"points": [], "lines": [], "bends": [], "relations": [], "sizes": []}
    assert read(part_id, made) == made == feature(part_id, made["id"])


def test_a_sketch_can_be_made_from_a_whole_state():
    part_id = new_part()
    first = new_sketch_3d(part_id, *BENT, size("s", "length", 100, lines=["ab"]))
    second = ok(client.post(url(part_id), json={"state": first["state"]}))
    assert second["id"] != first["id"]
    assert {k: v for k, v in second.items() if k not in ("id", "made")} == {k: v for k, v in first.items() if k not in ("id", "made")}


def test_an_edit_is_solved_and_saved_and_the_list_has_what_an_app_draws():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT, rel("r", "same", ["a", "origin"], axes="xyz"), rel("z", "same", ["a", "b"], axes="xy"))
    answer = edited(part_id, sketch, size("s", "length", 100, lines=["ab"]), set_size("s", 250))
    assert at(answer)["b"] == pytest.approx((0, 0, 250))
    assert answer["shared"]["a"] == [0, 0, 0] and answer["shared"]["b"] == [0, 0, 0] and answer["freedoms"] == 6
    listed = feature(part_id, sketch["id"])
    assert (listed["state"], listed["shared"]) == (answer["state"], answer["shared"])


def test_steps_with_every_field_as_the_app_sends_them():
    """`client/lib/sketch3d/sketch_3d_steps.dart` and `Sketch3DRelation.toJson`: what is not used is empty or null."""
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT[:4], line("ab", "a", "b", construction=False))
    relation = {"id": "r", "kind": "same", "points": ["a", "b"], "lines": [], "axes": "xy", "part": None, "inferred": True}
    length = {"id": "s", "kind": "length", "points": [], "lines": ["ab"], "axis": "", "plane": "", "part": None, "value": 120.0, "label": None}
    answer = edited(part_id, sketch, {"op": "add_relation", **relation}, {"op": "add_size", **length}, dry_run=False)
    assert (answer["state"]["relations"], answer["state"]["sizes"]) == ([relation], [length])
    assert ok(put_state(part_id, sketch, answer["state"]), 200)["state"] == answer["state"]


def test_made_and_dropped_are_what_the_edit_did():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    answer = edited(part_id, sketch, {"op": "split", "line_id": "ab", "parts": 2}, rel("i", "same", ["a", "b"], axes="x", inferred=True), rel("j", "same", ["b", "a"], axes="x", inferred=True))
    assert set(answer["made"]) == {"0"} and answer["made"]["0"]
    assert answer["dropped"] == ["j"]
    assert read(part_id, sketch)["dropped"] == [] and read(part_id, sketch)["made"] == {}


def test_a_dry_run_does_not_tell_the_guests_of_a_session_that_something_changed():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 1, 2, 3))
    revision = client.get(url(part_id, sketch)).headers["x-document-revision"]
    assert edit(part_id, sketch, point("b", 4, 5, 6), dry_run=True).headers["x-document-revision"] == revision
    assert edit(part_id, sketch, point("b", 4, 5, 6)).headers["x-document-revision"] != revision


def test_a_dry_run_answers_and_saves_nothing():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    before = export_native(part_id)
    answer = edited(part_id, sketch, {"op": "move", "points": {"d": [80, 90, 100]}}, dry_run=True)
    assert at(answer)["d"] == (80, 90, 100) and answer["id"] == sketch["id"]
    assert export_native(part_id) == before
    assert at(read(part_id, sketch))["d"] == (80, 60, 100)


@pytest.mark.parametrize(
    "steps, wanted",
    [
        ([{"op": "move", "points": {"a": [1, 0, 0]}}, {"op": "delete", "ids": ["nothing"]}], {"type": "invalid_step", "index": 1}),
        ([{"op": "move", "points": ["a"]}], {"type": "invalid_step", "index": 0, "reason": "wrong_shape"}),
        ([size("s", "to_line", 0, ["d"], ["ab"])], {"type": "invalid_step", "index": 0, "reason": "use_relation"}),
        ([point("e", 0, 0, 0), line("ae", "a", "e")], {"type": "collapses_line", "index": 1, "line_id": "ae"}),
        ([size("s", "length", 100, lines=["ab"])], {"type": "already_implied", "index": 0, "measured": pytest.approx(100)}),
        ([size("s", "length", 90, lines=["ab"])], {"type": "already_implied", "index": 0, "measured": pytest.approx(100)}),
        ([line("ca", "c", "a"), size("s", "length", 5, lines=["bc"]), size("t", "length", 50, lines=["ca"])], {"type": "cannot_solve"}),
    ],
)
def test_a_refused_edit_says_which_step_and_saves_nothing(steps, wanted):
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT, rel("p", "pinned", ["a"]), rel("q", "pinned", ["b"]))
    before = export_native(part_id)
    detail = refused(edit(part_id, sketch, *steps))
    assert {key: detail.get(key) for key in wanted} == wanted
    assert export_native(part_id) == before


def test_a_sketch_of_over_a_thousand_lines_is_refused():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    pull = {"op": "pull", "line_ids": ["ab", "bc", "cd"], "axis": "x", "distance": 7, "copies": 600, "join": False}
    assert refused(edit(part_id, sketch, pull))["type"] == "sketch_too_large"
    state = copy.deepcopy(sketch["state"])
    state["points"] += [{"id": f"p{i}", "x": i, "y": 0, "z": -5} for i in range(1001)]
    state["lines"] += [{"id": f"l{i}", "a": f"p{i}", "b": f"p{i + 1}"} for i in range(1000)]
    assert refused(put_state(part_id, sketch, state))["type"] == "sketch_too_large"


def test_a_state_that_is_not_a_sketch_is_refused_by_both_calls_that_take_one():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    state = copy.deepcopy(sketch["state"])
    state["lines"][0]["b"] = "nobody"
    assert "type" in refused(put_state(part_id, sketch, state))
    assert "type" in refused(client.post(url(part_id), json={"state": state}))
    assert feature_ids(part_id) == [sketch["id"]] and read(part_id, sketch)["state"] == sketch["state"]


def test_the_calls_do_not_know_another_kind_of_feature():
    part_id = new_part()
    flat = chain_sketch(part_id, SQUARE, closed=True)
    for answer in (client.get(url(part_id, flat)), edit(part_id, flat), put_state(part_id, flat, {})):
        assert answer.status_code == 404


def test_putting_a_state_back_brings_back_exactly_that_answer():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT, rel("r", "same", ["a", "b"], axes="xy"), size("s", "length", 100, lines=["ab"]))
    before = read(part_id, sketch)
    edited(part_id, sketch, set_size("s", 40), {"op": "set_bend", "point_id": "c", "radius": 5}, {"op": "delete", "ids": ["ab"]})
    assert ok(put_state(part_id, sketch, before["state"]), 200) == before == read(part_id, sketch)


def test_a_rectangle_deleted_line_by_line_is_empty_and_putting_the_state_back_brings_it_all_back():
    part_id = new_part()
    corners = {"a": (0, 0, 0), "b": (0, 700, 0), "c": (900, 700, 0), "d": (900, 0, 0)}
    steps = [{"op": "add_point", "id": i, "x": x, "y": y, "z": z} for i, (x, y, z) in corners.items()]
    steps += [{"op": "add_line", "id": a + b, "a": a, "b": b} for a, b in ("ab", "bc", "cd", "da")]
    level = {"ab": "xz", "bc": "yz", "cd": "xz", "ad": "y"}
    steps += [rel(f"r{pair}", "same", list(pair), axes=axes, inferred=True) for pair, axes in level.items()]
    sketch = new_sketch_3d(part_id, *steps, size("h", "length", 700, lines=["ab"]), size("w", "length", 900, lines=["bc"]))
    before = read(part_id, sketch)
    less = edited(part_id, sketch, {"op": "delete", "ids": ["ab", "bc"]})
    assert {p["id"] for p in less["state"]["points"]} == {"a", "c", "d"}
    for line_id in ("cd", "da"):
        less = edited(part_id, sketch, {"op": "delete", "ids": [line_id]})
    assert less["state"] == {"points": [], "lines": [], "bends": [], "relations": [], "sizes": []} and less["freedoms"] == 0
    assert ok(put_state(part_id, sketch, before["state"]), 200) == before == read(part_id, sketch)


def test_insert_before_puts_it_there_and_a_rolled_back_part_does_without_it():
    part_id = new_part()
    base = block(part_id)
    sketch = new_sketch_3d(part_id, insert_before=base["id"])
    assert feature_ids(part_id).index(sketch["id"]) == feature_ids(part_id).index(base["id"]) - 1
    sketch = new_sketch_3d(part_id, *BENT)
    profile = chain_sketch(part_id, SQUARE, closed=True)
    tube = ok(post_sweep(part_id, profile, path_3d(sketch, "ab", "bc", "cd")))
    left_out = [sketch["id"], profile["id"], tube["id"]]
    shown = ok(client.get(f"/document/parts/{part_id}/mesh", params={"rollback_excluded_feature_ids": left_out}), 200)
    assert [body["body_id"] for body in shown] == [base["id"]]


# --- What is made along it


def test_a_tube_along_a_bent_3d_line_has_the_volume_of_its_area_times_its_length():
    part_id = new_part()
    bent_tube(part_id)
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(100 * (100 + 80 + 60)) and BRepCheck_Analyzer(shape).IsValid()


BENDS = [{"op": "set_bend", "point_id": "b", "radius": 20}, {"op": "set_bend", "point_id": "c", "radius": 30}]


@pytest.mark.parametrize("line_ids", [("ab", "bc", "cd"), ("bc", "cd", "ab"), ("cd", "bc", "ab"), ("bc", "ab", "cd")])
def test_bends_are_arcs_whatever_the_order_of_the_lines(line_ids):
    part_id = new_part()
    bent_tube(part_id, *BENDS, line_ids=line_ids)
    length = 240 - (2 - math.pi / 2) * (20 + 30)
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(100 * length) and BRepCheck_Analyzer(shape).IsValid()


def test_a_bend_whose_other_line_is_not_in_the_path_is_left_out():
    part_id = new_part()
    bent_tube(part_id, *BENDS, line_ids=("ab",))
    assert volume(only_body(part_id)) == pytest.approx(100 * 100)


LOOP = [point("m", 0, 0, 0), point("a", 0, 0, 100), point("b", 80, 0, 100), point("c", 80, 0, -50), point("d", 0, 0, -50)]
LOOP += [line("ma", "m", "a"), line("ab", "a", "b"), line("bc", "b", "c"), line("cd", "c", "d"), line("dm", "d", "m")]


@pytest.mark.parametrize("radius", [None, 15])
def test_a_frame_goes_all_the_way_round(radius):
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *LOOP, *({"op": "set_bend", "point_id": i, "radius": radius} for i in "abcd" if radius))
    ok(post_sweep(part_id, chain_sketch(part_id, SQUARE, closed=True), path_3d(sketch, "ma", "ab", "bc", "cd", "dm")))
    assert volume(only_body(part_id)) == pytest.approx(100 * (460 - 4 * (2 - math.pi / 2) * (radius or 0)))
    assert BRepCheck_Analyzer(only_body(part_id)).IsValid()


def test_a_loop_that_is_not_flat_is_refused_when_the_profile_comes_back_turned():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *LOOP, {"op": "move", "points": {"c": [80, 60, -50], "d": [0, 60, -50]}})
    answer = post_sweep(part_id, chain_sketch(part_id, SQUARE, closed=True), path_3d(sketch, "ma", "ab", "bc", "cd", "dm"))
    assert refused(answer) == {"type": "sweep_failed"}


def test_a_path_that_cannot_be_swept_is_refused_and_leaves_a_built_sweep_out():
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    profile = chain_sketch(part_id, SQUARE, closed=True)
    assert refused(post_sweep(part_id, profile, path_3d(sketch, "ab", "ab"))) == {"type": "sweep_failed"}
    wanted = {"type": "disconnected_path", "index": 1, **ref_3d(sketch, "line", "cd")["sketch_3d_ref"]}
    assert refused(post_sweep(part_id, profile, path_3d(sketch, "ab", "cd"))) == wanted
    edited(part_id, sketch, {"op": "move", "points": {"c": [0, 0, 40], "d": [0, 0, 70]}})  # straight back on itself, twice
    base = block(part_id, 200, 240)
    assert {body["body_id"] for body in mesh(part_id)} <= {base["id"], tube["id"]}


def test_a_path_can_go_from_a_3d_line_to_a_line_of_a_sketch_and_to_a_surface():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0, 0, 100), line("ab", "a", "b"))
    body = {"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 100}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))
    flat = new_sketch(part_id, None, plane_feature_id=plane["id"])
    along = flat_line(flat, flat_point(flat, 0, 0), flat_point(flat, 70, 0))
    profile = chain_sketch(part_id, SQUARE, closed=True)
    ok(post_sweep(part_id, profile, [*path_3d(sketch, "ab"), along]))
    assert volume(only_body(part_id)) == pytest.approx(100 * 170)
    surface = {"sketch_feature_id": profile["id"], "path_refs": path_3d(sketch, "ab")}
    ok(client.post(f"/document/parts/{part_id}/swept-surface-features", json=surface))
    assert len(bodies(part_id)) == 2


def test_a_surface_fills_a_ring_of_3d_lines():
    part_id = new_part()
    steps = [point("a", 0, 0, 0), point("b", 50, 0, 20), point("c", 50, 50, 0), line("ab", "a", "b"), line("bc", "b", "c"), line("ca", "c", "a")]
    sketch = new_sketch_3d(part_id, *steps)
    made = ok(client.post(f"/document/parts/{part_id}/fill-surface-features", json={"boundary_refs": path_3d(sketch, "ab", "bc", "ca")}))
    assert [ref["sketch_3d_line_id"] for ref in made["boundary_refs"]] == ["ab", "bc", "ca"]
    assert [shown["body_id"] for shown in mesh(part_id)] == [made["id"]]


def test_the_body_cache_notices_a_changed_size():
    part_id = new_part()
    sketch, _ = bent_tube(part_id, *SQUARED)
    assert volume(only_body(part_id)) == pytest.approx(100 * 240)
    edited(part_id, sketch, set_size("s", 90))
    assert volume(only_body(part_id)) == pytest.approx(100 * 270)


def test_a_plane_through_three_points_of_a_3d_sketch():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    body = {"plane_type": "three_points", "point_refs": [ref_3d(sketch, "point", i) for i in ("origin", "c", "d")]}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))
    for place in at(sketch)["c"], at(sketch)["d"]:
        assert sum(n * c for n, c in zip(plane["normal"], place)) == pytest.approx(0, abs=1e-9)
    profile = chain_sketch(part_id, SQUARE, plane=None, closed=True, plane_feature_id=plane["id"])
    ok(post_extrude(part_id, profile))
    assert volume(only_body(part_id)) == pytest.approx(1000)


def test_a_revolve_and_a_pattern_about_a_3d_line():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0, 50, 0), line("ab", "a", "b"))
    axis = ref_3d(sketch, "line", "ab")
    profile = chain_sketch(part_id, [(20, 0), (30, 0), (30, 10), (20, 10)], closed=True)
    body = {"sketch_feature_id": profile["id"], "axis": axis, "angle": 360, "mode": "boss"}
    made = ok(client.post(f"/document/parts/{part_id}/revolve-features", json=body))
    assert made["axis"]["sketch_3d_ref"] == axis["sketch_3d_ref"]
    assert volume(only_body(part_id)) == pytest.approx(math.pi * (900 - 400) * 10)

    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0, 50, 0), line("ab", "a", "b"))
    base = block(part_id, 20, 30, 0, 10, 0, 5)
    body = {"source_body_ids": [base["id"]], "pattern_type": "circular", "axis": ref_3d(sketch, "line", "ab"), "count_angular": 4, "angle_total": 360}
    ok(client.post(f"/document/parts/{part_id}/pattern-features", json=body))
    assert [volume(shape) for shape in bodies(part_id).values()] == pytest.approx([500] * 4)


def test_a_reference_of_the_wrong_kind_or_to_nothing_is_refused():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *BENT)
    profile = chain_sketch(part_id, SQUARE, closed=True)
    assert refused(post_sweep(part_id, profile, path_3d(sketch, "nobody")))["type"] == "missing_reference"
    for axis in (ref_3d(sketch, "point", "a"), ref_3d(profile, "line", "ab")):
        body = {"sketch_feature_id": profile["id"], "axis": axis, "angle": 360, "mode": "boss"}
        assert client.post(f"/document/parts/{part_id}/revolve-features", json=body).status_code in (404, 422)
    assert len(feature_ids(part_id)) == 2


# --- Saved, copied, planned


def state_of_part(part_id: str) -> list[dict]:
    return ok(client.get(f"/document/parts/{part_id}/features"), 200)


def test_a_part_with_a_3d_sketch_is_the_same_after_a_round_trip():
    part_id = new_part()
    base = block(part_id, 200, 240)
    flat = rel("f", "in_plane", ["a"], part={"plane": {"fixed_plane": "XY"}})
    corner = rel("v", "follow", ["e"], part={"vertex": {"body_id": base["id"], "shape_type": "vertex", "index": 0}})
    bent_tube(part_id, *BENDS, point("e", 0, 0, 0), flat, corner, size("s", "slope", 10, lines=["cd"], plane="right"), {"op": "set_line", "id": "ab", "construction": True})
    saved, before, shapes = export_native(part_id), state_of_part(part_id), mesh(part_id)
    import_native(json.loads(json.dumps(saved)))
    assert export_native(part_id) == saved
    assert state_of_part(part_id) == before
    assert mesh(part_id) == shapes


def test_a_file_without_a_3d_sketch_does_not_mention_one():
    part_id = new_part()
    base = block(part_id)
    edge = {"edge_ref": {"body_id": base["id"], "shape_type": "edge", "index": 0}}
    ok(post_sweep(part_id, chain_sketch(part_id, SQUARE, closed=True), [edge]))
    assert "sketch_3d" not in json.dumps(export_native(part_id))


@pytest.mark.parametrize(
    "spoil",
    [
        lambda state: state["lines"][0].update(b="nobody"),
        lambda state: state["relations"][0].update(kind="unheard_of"),
        lambda state: state.update(points=3),
        lambda state: state["points"][0].pop("x"),
    ],
)
def test_a_file_with_a_broken_3d_sketch_is_refused(spoil):
    part_id = new_part()
    new_sketch_3d(part_id, *BENT, rel("r", "same", ["a", "b"], axes="xy"))
    saved = export_native(part_id)
    spoil(next(f for f in saved["document"]["parts"][0]["features"] if f["type"] == "sketch_3d")["state"])
    assert client.post("/document/import/native", json=saved).status_code == 422
    assert client.get(f"/document/parts/{part_id}").status_code == 200


def test_a_copy_of_a_part_is_a_part_of_its_own():
    part_id = new_part()
    sketch, _ = bent_tube(part_id, *SQUARED)
    saved = export_native(part_id)
    twin = remint_native_identity(saved)
    twin_id = twin["document"]["parts"][0]["id"]
    assert twin_id != part_id
    both = copy.deepcopy(saved)
    both["document"]["parts"] += twin["document"]["parts"]
    both["sketches"] += twin["sketches"]
    import_native(both)
    edited(twin_id, sketch, set_size("s", 90))
    assert volume(only_body(part_id)) == pytest.approx(100 * 240)
    assert volume(only_body(twin_id)) == pytest.approx(100 * 270)


def test_a_file_that_the_session_already_holds_can_be_added_to_it():
    part_id = new_part()
    bent_tube(part_id)
    component = remint_native_identity(export_native(part_id))
    body = {"component": component, "external_ref": "tube.didsa"}
    ok(client.post(f"/document/parts/{part_id}/add-component", json=body), 200)
    other = component["document"]["parts"][0]["id"]
    assert other != part_id
    assert volume(only_body(other)) == pytest.approx(100 * 240) == volume(only_body(part_id))


def test_an_ai_plan_can_be_tried_on_a_part_that_has_a_3d_sketch():
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    before = export_native(part_id)
    steps = [
        {"local_id": "sk", "kind": "sketch", "plane": "XY"},
        {"local_id": "p", "kind": "sketch_point", "sketch_feature_id": "sk", "x": 0, "y": 0},
        {"local_id": "c", "kind": "sketch_circle", "sketch_feature_id": "sk", "center_point_id": "p", "radius": 30},
        {"local_id": "ex", "kind": "extrude", "sketch_feature_id": "sk", "extrude_type": "boss", "start_distance": 0, "end_distance": 5, "target_body_ids": [f"existing:{tube['id']}"]},
    ]
    answer = ok(client.post(f"/document/parts/{part_id}/ai-plan/validate", json={"version": 1, "steps": steps}), 200)
    assert [(step["local_id"], step["ok"], step["error"]) for step in answer["results"]] == [(step["local_id"], True, None) for step in steps]
    assert export_native(part_id) == before
    assert volume(only_body(part_id)) == pytest.approx(100 * 240)


def test_the_server_says_that_it_has_3d_sketches():
    assert "sketch_3d" in ok(client.get("/health"), 200)["api_features"]
