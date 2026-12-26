"""`GET /parts/{id}/assembly-mesh.glb?include_sketches=true` (docs/3d-sketch-worker-briefs.md, brief G4): the lines of every Part's sketches,
so that a Part with no Body can stand in the VR world."""

import math

import pytest

from app import view_tokens
from app.document import view_glb_cache
from tests.sketch3d_support import line, point
from tests.test_assembly_mesh_glb import _parse_glb
from tests.test_extrude_end_conditions import block, flat_face_at
from tests.test_sketch_3d_feature import new_sketch_3d, path_3d
from tests.test_sketch_3d_references import corner
from tests.test_view_tokens import _observer
from tests.wall_helpers import (
    arc,
    chain_sketch,
    client,
    export_native,
    import_native,
    new_part,
    new_sketch,
    ok,
    patch_extrude,
    post_extrude,
    post_sweep,
    spline,
)
from tests.wall_helpers import point as flat_point

SQUARE = [(-5, -5), (5, -5), (5, 5), (-5, 5)]
CORNER = [point("a", 0, 0, 0), point("b", 0, 0, 100), point("c", 80, 0, 100), line("ab", "a", "b"), line("bc", "b", "c")]


@pytest.fixture(autouse=True)
def _no_tokens_left():
    yield
    view_tokens.reset()
    view_glb_cache.reset()


def glb(part_id: str, **params) -> bytes:
    answer = client.get(f"/document/parts/{part_id}/assembly-mesh.glb", params=params)
    assert answer.status_code == 200, answer.text
    return answer.content


def read(part_id: str, **params) -> dict:
    return _parse_glb(glb(part_id, include_sketches=True, **params))[0]


def sketches(part_id: str, of: str | None = None, **params) -> list[dict]:
    return read(part_id, **params).get("extras", {}).get("sketches", {}).get(of or part_id, [])


def points(polyline: list[float]) -> list[tuple]:
    return list(zip(polyline[::3], polyline[1::3], polyline[2::3]))


def ends(sketch: dict) -> set:
    """Its lines as unordered pairs of ends."""
    return {frozenset((points(polyline)[0], points(polyline)[-1])) for polyline in sketch["lines"]}


def entity(sketch: dict, kind: str, **body) -> dict:
    return ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/{kind}", json=body))


def place(root: str, child: str, occurrence_id: str, x: float = 0.0, **more) -> None:
    transform = {"translation": [x, 0.0, 0.0], "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": 0.0}
    body = {"id": occurrence_id, "external_ref": "x.didsa", "resolved_part_id": child, "transform": transform, **more}
    ok(client.post(f"/document/parts/{root}/occurrences", json=body))


def hide(part_id: str, *feature_ids: str) -> None:
    ok(client.patch(f"/document/parts/{part_id}/visibility", json={"feature_ids": list(feature_ids), "hidden": True}), 200)


def test_it_is_announced():
    assert "glb.sketches" in client.get("/health").json()["api_features"]


def test_a_part_with_only_a_2d_and_a_3d_sketch_has_a_node_without_a_mesh_and_its_lines():
    part_id = new_part()
    flat = chain_sketch(part_id, [(0, 0), (30, 0), (30, 20)], plane="XY")
    deep = new_sketch_3d(part_id, *CORNER)
    answer = read(part_id)
    (node,) = answer["nodes"]
    assert "mesh" not in node and answer["meshes"] == []
    assert node["extras"]["part_id"] == part_id
    first, second = answer["extras"]["sketches"][part_id]
    assert (first["feature_id"], first["is_3d"], first["hidden"]) == (flat["id"], False, False)
    assert (second["feature_id"], second["is_3d"], second["hidden"]) == (deep["id"], True, False)
    assert ends(first) == {frozenset({(0, 0, 0), (30, 0, 0)}), frozenset({(30, 0, 0), (30, 20, 0)})}
    assert ends(second) == {frozenset({(0, 0, 0), (0, 0, 100)}), frozenset({(0, 0, 100), (80, 0, 100)})}


def test_without_the_parameter_nothing_is_added_and_with_it_a_part_without_a_sketch_adds_nothing():
    drawn = new_part()
    chain_sketch(drawn, [(0, 0), (30, 0)])
    plain, _ = _parse_glb(glb(drawn))
    assert "extras" not in plain and "part_id" not in plain["nodes"][0]["extras"]
    assert glb(drawn) == glb(drawn, include_sketches=False)
    # With it, only those two are added.
    asked = read(drawn)
    del asked["extras"], asked["nodes"][0]["extras"]["part_id"]
    assert asked == plain
    empty = new_part()
    assert glb(empty, include_sketches=True) == glb(empty)


def test_a_sketch_with_nothing_to_show_is_left_out():
    part_id = new_part()
    new_sketch(part_id)
    new_sketch_3d(part_id)
    only_points = new_sketch(part_id)
    flat_point(only_points, 3, 4)
    only_construction = new_sketch(part_id)
    a, b = flat_point(only_construction, 0, 0), flat_point(only_construction, 9, 0)
    entity(only_construction, "lines", start_point_id=a, end_point_id=b, construction=True)
    new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 9, 0, 0), line("ab", "a", "b", construction=True))
    assert glb(part_id, include_sketches=True) == glb(part_id)


def test_curves_come_as_points():
    part_id = new_part()
    sketch = new_sketch(part_id)
    entity(sketch, "circles", center_point_id=flat_point(sketch, 100, 0), radius=10)
    arc(sketch, flat_point(sketch, 0, 0), flat_point(sketch, 20, 0), flat_point(sketch, 0, 20))
    through = spline(sketch, [(200, 0), (220, 10), (240, 0)])["through_point_ids"]
    at = {p["id"]: (p["x"], p["y"], 0) for p in ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/points"), 200)}
    (found,) = sketches(part_id)
    circle, quarter, curve = (points(polyline) for polyline in found["lines"])
    assert 30 < len(circle) < 60 and math.dist(circle[0], circle[-1]) < 1e-4
    assert all(math.dist(p, (100, 0, 0)) == pytest.approx(10, abs=1e-4) for p in circle)
    assert 8 < len(quarter) < 20 and {quarter[0], quarter[-1]} == {(20, 0, 0), (0, 20, 0)}
    assert all(math.hypot(x, y) == pytest.approx(20, abs=1e-4) and x > -1e-4 and y > -1e-4 for x, y, _ in quarter)
    assert len(curve) > 5
    assert all(min(math.dist(at[p], q) for q in curve) < 1 for p in through)  # the solver has moved the middle one
    assert math.dist(curve[0], at[through[0]]) < 1e-4 and math.dist(curve[-1], at[through[-1]]) < 1e-4


def test_a_long_shallow_curve_does_not_come_out_straight():
    part_id = new_part()
    sketch = new_sketch(part_id)
    arc(sketch, flat_point(sketch, 0, -26000), flat_point(sketch, 2000, -77), flat_point(sketch, -2000, -77))
    (found,) = sketches(part_id)
    places = points(found["lines"][0])
    assert max(y for _, y, _ in places) == pytest.approx(0, abs=4) and 4 < len(places) < 60


def test_text_comes_as_its_outlines_where_it_stands():
    part_id = new_part()
    sketch = new_sketch(part_id)
    entity(sketch, "texts", content="Io", font="Roboto", size=10, anchor_point_id=flat_point(sketch, 50, 30))
    (found,) = sketches(part_id)
    places = [p for polyline in found["lines"] for p in points(polyline)]
    assert 49 < min(x for x, _, _ in places) and max(x for x, _, _ in places) < 80
    assert 29 < min(y for _, y, _ in places) and max(y for _, y, _ in places) < 45


def test_text_in_a_font_the_server_does_not_have_leaves_the_rest_of_the_sketch():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (30, 0)])
    entity(sketch, "texts", content="Io", font="Roboto", size=10, anchor_point_id=flat_point(sketch, 50, 30))
    exported = export_native(part_id)
    (text,) = (e for e in exported["sketches"][0]["entities"] if e["type"] == "text")
    text["font"] = "Not a font"
    import_native(exported)
    (found,) = sketches(part_id)
    assert ends(found) == {frozenset({(0, 0, 0), (30, 0, 0)})}


@pytest.mark.parametrize("radius", [1, 10, 100])
@pytest.mark.parametrize("off", [1e-6, 3e-6, 1e-5, 3e-4, 1e-2])
def test_a_bend_on_an_almost_straight_corner_leaves_the_lines(off, radius):
    part_id = new_part()
    steps = [point("a", 0, 0, 0), point("b", 100, 0, 0), point("c", 200, off, 0), line("ab", "a", "b"), line("bc", "b", "c")]
    new_sketch_3d(part_id, *steps, {"op": "set_bend", "point_id": "b", "radius": radius})
    (found,) = sketches(part_id)
    assert len(found["lines"]) in (2, 3)


def test_a_bend_is_round_and_a_line_ends_where_it_begins():
    part_id = new_part()
    new_sketch_3d(part_id, *CORNER, {"op": "set_bend", "point_id": "b", "radius": 10})
    (found,) = sketches(part_id)
    polylines = [points(polyline) for polyline in found["lines"]]
    assert sorted(len(p) == 2 for p in polylines) == [False, True, True]
    (bend,) = (p for p in polylines if len(p) > 2)
    assert {bend[0], bend[-1]} == {(0, 0, 90), (10, 0, 100)}
    assert all(math.dist(p, (10, 0, 90)) == pytest.approx(10, abs=1e-4) for p in bend)
    assert (0, 0, 100) not in {p for polyline in polylines for p in polyline}


def test_a_sketch_on_a_face_stands_on_it_and_follows_it():
    part_id = new_part()
    base = block(part_id)
    plane = {"plane_type": "offset_face", "face_refs": [flat_face_at(part_id, base["id"], 20)], "offset": 0.0}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=plane))
    on_it = chain_sketch(part_id, [(0, 0), (10, 0)], plane=None, plane_feature_id=plane["id"])
    in_space = new_sketch_3d(
        part_id,
        *[point("a", 20, 20, 20), point("b", 20, 20, 60), line("ab", "a", "b")],
        {"op": "add_relation", "id": "f", "kind": "follow", "points": ["a"], "part": corner(part_id, base["id"], 20, 20, 20)},
    )

    def heights() -> dict:
        return {s["feature_id"]: points(s["lines"][0])[0][2] for s in sketches(part_id) if not s["hidden"]}

    assert heights() == {on_it["id"]: 20, in_space["id"]: 20}
    ok(patch_extrude(part_id, base, end_distance=35.0), 200)
    assert heights() == {on_it["id"]: 35, in_space["id"]: 35}
    # A quick look, and a rollback of something else, find the same places without the cache.
    other = chain_sketch(part_id, [(0, 0), (10, 0)])
    assert sketches(part_id, tier="coarse") == sketches(part_id)
    assert sketches(part_id, rollback_excluded_feature_ids=[other["id"]]) == [s for s in sketches(part_id) if s["feature_id"] != other["id"]]


def test_a_sketch_whose_plane_is_lost_is_left_out_and_the_rest_still_comes():
    part_id = new_part()
    base = block(part_id)
    plane = {"plane_type": "offset_face", "face_refs": [flat_face_at(part_id, base["id"], 20)], "offset": 0.0}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=plane))
    lost = chain_sketch(part_id, [(0, 0), (10, 0)], plane=None, plane_feature_id=plane["id"])
    kept = chain_sketch(part_id, [(0, 0), (10, 0)])
    exported = export_native(part_id)
    for feature in exported["document"]["parts"][0]["features"]:
        if feature["id"] == plane["id"]:
            feature["face_refs"][0]["face_ref"]["index"] = 99
            feature["face_refs"][0]["face_ref"].pop("signature", None)
    import_native(exported)
    ids = {s["feature_id"] for s in sketches(part_id)}
    assert kept["id"] in ids and lost["id"] not in ids


def test_hidden_is_saved_hidden_asked_hidden_or_used_up():
    part_id = new_part()
    profile = chain_sketch(part_id, SQUARE, closed=True)
    swept = chain_sketch(part_id, SQUARE, closed=True)
    path = new_sketch_3d(part_id, *CORNER)
    saved = chain_sketch(part_id, [(0, 0), (9, 0)])
    asked = chain_sketch(part_id, [(0, 0), (9, 0)])
    free = chain_sketch(part_id, [(0, 0), (9, 0)])
    hide(part_id, saved["id"])

    def hidden(**params) -> set:
        return {s["feature_id"] for s in sketches(part_id, **params) if s["hidden"]}

    assert hidden() == {saved["id"]}
    extrude = ok(post_extrude(part_id, profile))
    sweep = ok(post_sweep(part_id, swept, path_3d(path, "ab")))
    assert hidden(hidden_feature_ids=[asked["id"]]) == {saved["id"], asked["id"], profile["id"], swept["id"], path["id"]}
    assert len(sketches(part_id)) == 6
    # Rolled back: neither what was made nor the last sketch is there.
    back = {"rollback_excluded_feature_ids": [extrude["id"], sweep["id"], free["id"]]}
    assert hidden(**back) == {saved["id"]}
    assert free["id"] not in {s["feature_id"] for s in sketches(part_id, **back)}


def test_a_sketch_is_not_used_up_when_nothing_came_of_it():
    part_id = new_part()
    good, bad = chain_sketch(part_id, SQUARE, closed=True), chain_sketch(part_id, SQUARE, plane="YZ", closed=True)
    ok(post_extrude(part_id, good))
    extrude = ok(post_extrude(part_id, bad))

    def hidden(**params) -> set:
        return {s["feature_id"] for s in sketches(part_id, **params) if s["hidden"]}

    assert hidden() == hidden(tier="coarse") == {good["id"], bad["id"]}
    # A Body that is only hidden is still what the sketch became...
    hide(part_id, extrude["id"])
    assert hidden() == {good["id"], bad["id"]}
    # ...but not one that cannot be made any more.
    last = client.get(f"/sketch/sketches/{bad['sketch_id']}/lines").json()[-1]
    ok(client.delete(f"/sketch/sketches/{bad['sketch_id']}/lines/{last['id']}"), 200)
    assert hidden() == hidden(tier="coarse") == {good["id"]}
    after = chain_sketch(part_id, [(0, 0), (9, 0)])
    assert hidden(rollback_excluded_feature_ids=[after["id"]]) == {good["id"]}


def test_two_sketches_that_a_curve_runs_along_stay_in_sight():
    part_id = new_part()
    one, other = chain_sketch(part_id, [(-10, -10), (10, 10)]), chain_sketch(part_id, [(-10, -10), (10, 10)], plane="XZ")
    body = {"curve_type": "intersection", "sketch_feature_id_a": one["id"], "sketch_feature_id_b": other["id"]}
    ok(client.post(f"/document/parts/{part_id}/curve-features", json=body))
    assert [s["hidden"] for s in sketches(part_id)] == [False, False]


def test_a_line_that_only_gives_a_direction_is_not_used_up():
    part_id = new_part()
    way = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 5, 0, 50), line("ab", "a", "b"))
    profile = chain_sketch(part_id, SQUARE, closed=True)
    ref = {"sketch_3d_ref": {"feature_id": way["id"], "entity_type": "line", "entity_id": "ab"}}
    ok(post_extrude(part_id, profile, direction_ref=ref))
    assert {s["feature_id"]: s["hidden"] for s in sketches(part_id)} == {way["id"]: False, profile["id"]: True}


def test_a_part_placed_twice_and_one_inside_another_send_their_lines_once_each():
    root, group, frame = new_part(), new_part(), new_part()
    new_sketch_3d(frame, *CORNER)
    place(group, frame, "inner")
    place(root, frame, "left", -50)
    place(root, frame, "right", 50)
    place(root, group, "group", 500)
    answer = read(root)
    nodes = {n["extras"]["instance_path"]: n for n in answer["nodes"]}
    assert set(nodes) == {"", "left", "right", "group", "group/inner"}
    assert {path for path, n in nodes.items() if n["extras"].get("part_id") == frame} == {"left", "right", "group/inner"}
    assert [path for path, n in nodes.items() if "part_id" not in n["extras"]] == ["", "group"]
    assert nodes["group/inner"]["translation"] == [500, 0, 0]
    assert list(answer["extras"]["sketches"]) == [frame]
    assert len(answer["extras"]["sketches"][frame]) == 1


def test_a_hidden_component_sends_its_lines_only_when_it_is_asked_for():
    root, frame = new_part(), new_part()
    new_sketch_3d(frame, *CORNER)
    place(root, frame, "gone", hidden=True)
    assert sketches(root, frame) == []
    assert len(sketches(root, frame, include_hidden=True)) == 1


def test_an_observer_gets_them_too_but_not_the_hidden_ones():
    root = new_part()
    new_sketch_3d(root, *CORNER)
    presenters = glb(root, include_sketches=True)
    hide(root, chain_sketch(root, [(0, 0), (30, 0)])["id"])
    assert len(sketches(root)) == 2
    token = ok(client.post("/document/view-tokens", json={"root_part_id": root}))["token"]
    observer, path = _observer(token), f"/document/parts/{root}/assembly-mesh.glb"
    without = observer.get(path)
    for _ in range(2):  # made, then from the cache
        answer = observer.get(path, params={"include_sketches": True})
        assert answer.content == presenters
        assert answer.headers["etag"] != without.headers["etag"]
    assert without.content == glb(root)


def test_an_observer_cannot_ask_for_what_is_out_of_sight():
    root, child = new_part(), new_part()
    profile = chain_sketch(root, SQUARE, closed=True)
    extrude = ok(post_extrude(root, profile))
    new_sketch_3d(child, *CORNER)
    place(root, child, "gone", hidden=True)
    token = ok(client.post("/document/view-tokens", json={"root_part_id": root}))["token"]
    query = {"include_sketches": True, "include_hidden": True, "rollback_excluded_feature_ids": [extrude["id"]]}
    answer = _observer(token).get(f"/document/parts/{root}/assembly-mesh.glb", params=query)
    assert "extras" not in _parse_glb(answer.content)[0]


def test_a_file_that_is_saved_and_opened_again_has_the_same_lines():
    part_id = new_part()
    chain_sketch(part_id, [(0, 0), (30, 0), (30, 20)], plane="YZ")
    new_sketch_3d(part_id, *CORNER, {"op": "set_bend", "point_id": "b", "radius": 10})
    before = sketches(part_id)
    import_native(export_native(part_id))
    assert sketches(part_id) == before
