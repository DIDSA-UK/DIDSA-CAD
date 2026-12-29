"""What a 3D sketch follows in the Part, what follows the sketch, and what happens when either is lost
(docs/3d-sketch-worker-briefs.md, brief B)."""

import json
import math

import pytest
from OCC.Core.BRep import BRep_Tool
from OCC.Core.TopAbs import TopAbs_EDGE, TopAbs_VERTEX
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.document import body_cache, extrude
from tests.sketch3d_support import line, point, rel, set_size, size
from tests.test_extrude_end_conditions import block, feature, flat_face_at, refused
from tests.test_sketch_3d_feature import SQUARE, at, bent_tube, edit, edited, feature_ids, new_sketch_3d, path_3d, put_state, read, ref_3d
from tests.wall_helpers import (
    bodies,
    chain_sketch,
    client,
    export_native,
    import_native,
    mesh,
    new_part,
    new_sketch,
    ok,
    patch_extrude,
    post_extrude,
    post_sweep,
    volume,
)
from tests.wall_helpers import point as flat_point


def subshapes(shape, kind) -> list:
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, kind, found)
    return [found.FindKey(i) for i in range(1, found.Size() + 1)]


def place_of(vertex) -> tuple:
    p = BRep_Tool.Pnt(topods.Vertex(vertex))
    return (p.X(), p.Y(), p.Z())


def corner(part_id: str, body_id: str, *place) -> dict:
    """`part` for the body's corner at `place`."""
    corners = [place_of(v) for v in subshapes(bodies(part_id)[body_id], TopAbs_VERTEX)]
    index = next(i for i, there in enumerate(corners) if math.dist(there, place) < 1e-6)
    return {"vertex": {"body_id": body_id, "shape_type": "vertex", "index": index}}


def edge_ref(part_id: str, body_id: str, a: tuple, b: tuple) -> dict:
    for index, edge in enumerate(subshapes(bodies(part_id)[body_id], TopAbs_EDGE)):
        ends = {tuple(round(c, 6) for c in place_of(v)) for v in subshapes(edge, TopAbs_VERTEX)}
        if ends == {a, b}:
            return {"body_id": body_id, "shape_type": "edge", "index": index}
    raise AssertionError("no such edge")


def round_edge(part_id: str, body_id: str, a: tuple, b: tuple, **params) -> dict:
    body = {"edge_refs": [edge_ref(part_id, body_id, a, b)], "radius": 3}
    return ok(client.post(f"/document/parts/{part_id}/fillet-features", json=body, params=params))


def from_a_corner(part_id: str) -> tuple[dict, dict, dict]:
    """A block 40 x 40 x 20; a sketch from its top corner (20, 20, 20), 100 up to `b`, and from there 60 along X to `c`; the tube along it."""
    base = block(part_id)
    follow = rel("f", "follow", ["a"], part=corner(part_id, base["id"], 20, 20, 20))
    steps = [point("a", 20, 20, 20), point("b", 20, 20, 120), point("c", 80, 20, 120), line("ab", "a", "b"), line("bc", "b", "c")]
    steps += [rel("up", "same", ["a", "b"], axes="xy"), rel("x", "same", ["b", "c"], axes="yz")]
    sketch = new_sketch_3d(part_id, *steps, follow, size("s", "length", 100, lines=["ab"]), size("t", "length", 60, lines=["bc"]))
    profile = chain_sketch(part_id, [(18, 18), (22, 18), (22, 22), (18, 22)], closed=True)
    return base, sketch, ok(post_sweep(part_id, profile, path_3d(sketch, "ab", "bc")))


# --- Following the Part


def test_a_point_on_a_corner_and_one_on_a_face_follow_the_body_and_so_does_the_sweep():
    part_id = new_part()
    base, sketch, tube = from_a_corner(part_id)
    top = {"plane": flat_face_at(part_id, base["id"], 20)}
    edited(part_id, sketch, point("e", 5, 5, 20), rel("g", "in_plane", ["e"], part=top))
    before = bodies(part_id)[tube["id"]]
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    now = at(read(part_id, sketch))
    assert now["a"] == pytest.approx((20, 20, 50)) and now["b"] == pytest.approx((20, 20, 150)) and now["e"] == pytest.approx((5, 5, 50))
    assert feature(part_id, sketch["id"])["state"] == read(part_id, sketch)["state"]
    after = bodies(part_id)[tube["id"]]
    assert volume(after) == pytest.approx(16 * 160) == volume(before)
    highest = lambda shape: max(place_of(v)[2] for v in subshapes(shape, TopAbs_VERTEX))  # noqa: E731
    assert highest(after) == pytest.approx(highest(before) + 30)


def test_a_rebuild_does_not_change_the_saved_sketch():
    part_id = new_part()
    base, sketch, _ = from_a_corner(part_id)
    saved = lambda: [(p["x"], p["y"], p["z"]) for p in next(f for f in export_native(part_id)["document"]["parts"][0]["features"] if f["id"] == sketch["id"])["state"]["points"]]  # noqa: E731,E501
    before = saved()
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    mesh(part_id), read(part_id, sketch)
    assert saved() == before
    ok(patch_extrude(part_id, base, end_distance=20.0), 200)
    assert at(read(part_id, sketch)) == at(sketch)


@pytest.mark.parametrize("wanted", ["edge_middle", "on_edge"])
def test_a_point_on_an_edge(wanted):
    part_id = new_part()
    base = block(part_id)
    ref = edge_ref(part_id, base["id"], (20, 20, 0), (20, 20, 20))
    relation = rel("r", "follow", ["a"], part={"edge_middle": ref}) if wanted == "edge_middle" else rel("r", "on_edge", ["a"], part={"edge": ref})
    sketch = new_sketch_3d(part_id, point("a", 19, 18, 7), relation)
    assert at(sketch)["a"] == pytest.approx((20, 20, 10 if wanted == "edge_middle" else 7))
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    assert at(read(part_id, sketch))["a"] == pytest.approx((20, 20, 25 if wanted == "edge_middle" else 7))


def test_a_size_from_a_plane_keeps_its_side_when_the_plane_moves_past_the_point():
    part_id = new_part()
    base = block(part_id)
    top = {"plane": flat_face_at(part_id, base["id"], 20)}
    steps = [point("a", 0, 0, 10), rel("p", "same", ["a", "origin"], axes="xy"), size("s", "to_plane", 10, ["a"], part=top)]
    sketch = new_sketch_3d(part_id, *steps)
    ok(patch_extrude(part_id, base, end_distance=5.0), 200)  # the point was at 10, below the face, and is now above it
    assert at(read(part_id, sketch))["a"] == pytest.approx((0, 0, -5))
    assert at(edited(part_id, sketch, set_size("s", 3)))["a"] == pytest.approx((0, 0, 2))
    ok(patch_extrude(part_id, base, end_distance=1.0), 200)
    import_native(export_native(part_id))
    assert at(read(part_id, sketch))["a"] == pytest.approx((0, 0, -2))


@pytest.mark.parametrize("name, reason", [("round", "not_flat"), ("ring", "not_straight"), ("straight", "not_round")])
def test_a_reference_to_the_wrong_kind_of_thing_is_refused(name, reason):
    part_id = new_part()
    sketch_2d = new_sketch(part_id)
    centre = ok(client.post(f"/sketch/sketches/{sketch_2d['sketch_id']}/points", json={"x": 0, "y": 0}))["id"]
    ok(client.post(f"/sketch/sketches/{sketch_2d['sketch_id']}/circles", json={"center_point_id": centre, "radius": 5}))
    rod = ok(post_extrude(part_id, sketch_2d))
    shape = bodies(part_id)[rod["id"]]
    edges = subshapes(shape, TopAbs_EDGE)
    is_ring = [len(subshapes(e, TopAbs_VERTEX)) == 1 for e in edges]
    ring, seam = is_ring.index(True), is_ring.index(False)
    ref = lambda kind, index: {"body_id": rod["id"], "shape_type": kind, "index": index}  # noqa: E731
    sketch = new_sketch_3d(part_id, point("a", 1, 2, 3))
    if name == "round":
        side = next(i for i in range(3) if not _is_flat(shape, i))
        step = rel("r", "in_plane", ["a"], part={"plane": {"face_ref": ref("face", side)}})
    elif name == "ring":
        step = rel("r", "on_edge", ["a"], part={"edge": ref("edge", ring)})
    else:
        step = rel("r", "follow", ["a"], part={"circle_centre": ref("edge", seam)})
    assert refused(edit(part_id, sketch, step)) == {"type": "invalid_step", "index": 0, "reason": reason}
    centre_of_ring = edited(part_id, sketch, rel("r", "follow", ["a"], part={"circle_centre": ref("edge", ring)}))
    assert at(centre_of_ring)["a"][:2] == pytest.approx((0, 0))


def _is_flat(shape, index: int) -> bool:
    from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
    from OCC.Core.GeomAbs import GeomAbs_Plane

    from tests.test_extrude_end_conditions import faces

    return BRepAdaptor_Surface(faces(shape)[index]).GetType() == GeomAbs_Plane


def test_a_corner_that_is_not_there_is_refused():
    part_id = new_part()
    base = block(part_id)
    sketch = new_sketch_3d(part_id, point("a", 1, 2, 3))
    nothing = {"vertex": {"body_id": base["id"], "shape_type": "vertex", "index": 99}}
    detail = refused(edit(part_id, sketch, rel("r", "follow", ["a"], part=nothing)))
    assert detail["index"] == 0


# --- Lost


def test_a_corner_that_goes_is_reported_and_everything_stays_where_it_was():
    part_id = new_part()
    base, sketch, tube = from_a_corner(part_id)
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    followed = at(read(part_id, sketch))
    ok(client.patch(f"/document/parts/{part_id}/extrude-features/{base['id']}", json={"end_distance": 50.0}), 200)
    round_edge(part_id, base["id"], (20, 20, 0), (20, 20, 50), insert_before=sketch["id"])
    now = read(part_id, sketch)
    assert now["warnings"] == [{"type": "lost_reference", "id": "f"}]
    assert now["has_lost_reference"] and now["lost_references"] == ["state.relations[2].part.vertex"]
    assert at(now) == pytest.approx(followed)
    assert {body["body_id"] for body in mesh(part_id)} >= {base["id"], tube["id"]}
    assert volume(bodies(part_id)[tube["id"]]) == pytest.approx(16 * 160)
    # It can still be changed, and the lost relation taken out.
    assert at(edited(part_id, sketch, set_size("s", 40)))["b"][2] == pytest.approx(followed["a"][2] + 40)
    assert edited(part_id, sketch, {"op": "delete", "ids": ["f"]})["warnings"] == []


def test_a_sketch_that_cannot_follow_keeps_its_last_shape_and_says_so():
    part_id = new_part()
    base = block(part_id)
    foot = rel("f", "follow", ["a"], part=corner(part_id, base["id"], 20, 20, 0))
    head = rel("g", "follow", ["b"], part=corner(part_id, base["id"], 20, 20, 20))
    steps = [point("a", 20, 20, 0), point("b", 20, 20, 20), point("c", 32, 20, 10), line("ac", "a", "c"), line("cb", "c", "b"), foot, head]
    length = math.dist((20, 20, 0), (32, 20, 10))
    sketch = new_sketch_3d(part_id, *steps, size("s", "length", round(length, 6), lines=["ac"]), size("t", "length", round(length, 6), lines=["cb"]))
    ok(patch_extrude(part_id, base, end_distance=500.0), 200)
    now = read(part_id, sketch)
    assert not now["solved"] and "cannot_solve" in [w["type"] for w in now["warnings"]]
    assert at(now) == at(sketch)
    mesh(part_id)
    ok(patch_extrude(part_id, base, end_distance=20.0), 200)
    assert read(part_id, sketch)["solved"]


def test_a_bend_that_no_longer_fits_can_be_taken_off_and_does_not_lock_the_sketch():
    part_id = new_part()
    base = block(part_id)
    foot = rel("f", "follow", ["a"], part=corner(part_id, base["id"], 20, 20, 20))
    steps = [point("a", 20, 20, 20), point("b", 20, 20, 400), point("c", 80, 20, 400), point("d", 80, 20, 20)]
    steps += [line("ab", "a", "b"), line("bc", "b", "c"), line("cd", "c", "d"), foot, rel("l", "same", ["a", "d"], axes="yz")]
    steps += [rel("pb", "pinned", ["b"]), rel("pc", "pinned", ["c"]), *({"op": "set_bend", "point_id": i, "radius": 20} for i in "bc")]
    sketch = new_sketch_3d(part_id, *steps)
    ok(patch_extrude(part_id, base, end_distance=390.0), 200)
    assert [w["point_id"] for w in read(part_id, sketch)["warnings"]] == ["b", "c"]
    edited(part_id, sketch, point("e", 500, 0, 0))
    assert [b["point_id"] for b in edited(part_id, sketch, {"op": "set_bend", "point_id": "b", "radius": None})["state"]["bends"]] == ["c"]
    assert edited(part_id, sketch, {"op": "set_bend", "point_id": "c", "radius": None})["warnings"] == []


@pytest.mark.parametrize("broken", ["before", "after"])
def test_the_sketch_and_the_list_can_be_read_when_occt_throws_in_another_feature(monkeypatch, broken):
    part_id = new_part()
    base, sketch, tube = from_a_corner(part_id)
    really = extrude._apply_feature_to_bodies_impl

    def throws(feature, *rest, **more):
        if feature.id == (base if broken == "before" else tube)["id"]:
            raise RuntimeError("Standard_Failure")
        return really(feature, *rest, **more)

    monkeypatch.setattr(extrude, "_apply_feature_to_bodies_impl", throws)
    body_cache.clear()
    now = read(part_id, sketch)
    assert at(now) == at(sketch) and now["has_lost_reference"] == (broken == "before")
    assert feature(part_id, sketch["id"])["state"]["points"] == now["state"]["points"]
    assert at(edited(part_id, sketch, set_size("t", 90)))["c"] == pytest.approx((110, 20, 120))


def test_a_deleted_line_is_the_later_features_lost_reference():
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    base = block(part_id, 200, 240)
    answer = edited(part_id, sketch, {"op": "delete", "ids": ["cd"]})
    assert [li["id"] for li in answer["state"]["lines"]] == ["ab", "bc"]
    listed = feature(part_id, tube["id"])
    assert listed["has_lost_reference"] and list(listed["reference_reasons"].values()) == ["line_missing"]
    assert [body["body_id"] for body in mesh(part_id)] == [base["id"]]
    ok(put_state(part_id, sketch, sketch["state"]), 200)
    assert volume(bodies(part_id)[tube["id"]]) == pytest.approx(100 * 240)


def test_the_coarse_mesh_answers_too_when_a_line_is_gone():
    part_id = new_part()
    base = block(part_id, 20, 30, 0, 10, 0, 5)
    sketch, _ = bent_tube(part_id)
    body = {"source_body_ids": [base["id"]], "pattern_type": "circular", "axis": ref_3d(sketch, "line", "ab"), "count_angular": 4, "angle_total": 360}
    copies = ok(client.post(f"/document/parts/{part_id}/pattern-features", json=body))
    coarse = lambda: ok(client.get(f"/document/parts/{part_id}/mesh", params={"tier": "coarse"}), 200)  # noqa: E731
    assert coarse()
    edited(part_id, sketch, {"op": "delete", "ids": ["ab"]})
    assert list(feature(part_id, copies["id"])["reference_reasons"].values()) == ["line_missing"]
    assert coarse() == []
    assert [shown["body_id"] for shown in mesh(part_id)] == [base["id"]]


def test_a_deleted_point_leaves_a_plane_through_it_lost_and_the_mesh_answers():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 0, 0, 10), point("b", 10, 0, 10), point("c", 0, 10, 10), line("ab", "a", "b"), line("ac", "a", "c"))
    body = {"plane_type": "three_points", "point_refs": [ref_3d(sketch, "point", i) for i in "abc"]}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))
    ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, plane=None, closed=True, plane_feature_id=plane["id"])))
    base = block(part_id, 200, 240)
    edited(part_id, sketch, {"op": "delete", "ids": ["ac"]})
    assert "point_missing" in feature(part_id, plane["id"])["reference_reasons"].values()
    assert [body["body_id"] for body in mesh(part_id)] == [base["id"]]


def test_deleting_the_sketch_takes_what_is_made_along_it():
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    answer = client.delete(f"/document/parts/{part_id}/features/{sketch['id']}/cascade")
    assert answer.status_code == 200, answer.text
    assert not {sketch["id"], tube["id"]} & set(feature_ids(part_id)) and len(feature_ids(part_id)) == 1


# --- Undo


def test_undo_after_the_corners_have_new_numbers_follows_the_same_corner():
    part_id = new_part()
    base, sketch, _ = from_a_corner(part_id)
    old = read(part_id, sketch)["state"]
    edited(part_id, sketch, set_size("s", 30))
    round_edge(part_id, base["id"], (-20, -20, 0), (-20, -20, 20), insert_before=sketch["id"])
    wanted = corner(part_id, base["id"], 20, 20, 20)["vertex"]["index"]
    was = next(r for r in old["relations"] if r["id"] == "f")["part"]["vertex"]["index"]
    assert wanted != was, "the test must renumber the corner"
    put_back = ok(put_state(part_id, sketch, old), 200)
    assert at(put_back)["a"] == pytest.approx((20, 20, 20)) and at(put_back)["b"] == pytest.approx((20, 20, 120))
    assert next(r for r in put_back["state"]["relations"] if r["id"] == "f")["part"]["vertex"]["index"] == wanted
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    assert at(read(part_id, sketch))["a"] == pytest.approx((20, 20, 50))


def test_undo_of_a_deleted_reference_follows_the_same_corner():
    part_id = new_part()
    base, sketch, _ = from_a_corner(part_id)
    old = read(part_id, sketch)["state"]
    edited(part_id, sketch, {"op": "delete", "ids": ["f"]})
    round_edge(part_id, base["id"], (-20, -20, 0), (-20, -20, 20), insert_before=sketch["id"])
    ok(put_state(part_id, sketch, old), 200)
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    assert at(read(part_id, sketch))["a"] == pytest.approx((20, 20, 50))


# --- Loops


def loop_error(answer) -> dict:
    detail = refused(answer)
    assert "depends_on_this_feature" in (detail["type"], detail.get("reason")), detail
    return detail


def test_a_sketch_cannot_follow_a_tube_swept_along_it():
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    end = corner(part_id, tube["id"], -5, -5, 0)
    before = export_native(part_id)
    step = rel("r", "follow", ["d"], part=end)
    assert loop_error(edit(part_id, sketch, {"op": "set_line", "id": "ab", "construction": False}, step))["index"] == 1
    loop_error(edit(part_id, sketch, step, dry_run=True))
    state = {**sketch["state"], "relations": [{k: v for k, v in step.items() if k != "op"}]}
    loop_error(put_state(part_id, sketch, state))
    assert export_native(part_id) == before
    assert volume(bodies(part_id)[tube["id"]]) == pytest.approx(100 * 240)


def test_a_sweep_that_a_sketch_follows_cannot_be_changed_to_run_along_it():
    part_id = new_part()
    first, tube = bent_tube(part_id)
    second = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0, 0, 50), line("ab", "a", "b"))
    edited(part_id, second, rel("r", "follow", ["a"], part=corner(part_id, tube["id"], -5, -5, 0)))
    before = export_native(part_id)
    loop_error(client.patch(f"/document/parts/{part_id}/sweep-features/{tube['id']}", json={"path_refs": path_3d(second, "ab")}))
    assert export_native(part_id) == before
    assert mesh(part_id)


def test_a_plane_an_axis_and_a_sketch_origin_cannot_make_a_loop_either():
    part_id = new_part()
    steps = [point("a", 0, 0, 0), point("b", 0, 50, 0), point("c", 30, 0, 0), line("ab", "a", "b"), line("ac", "a", "c")]
    first = new_sketch_3d(part_id, *steps)
    body = {"plane_type": "three_points", "point_refs": [ref_3d(first, "point", i) for i in "abc"]}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))
    profile = chain_sketch(part_id, [(20, 0), (30, 0), (30, 10), (20, 10)], closed=True)
    ring = ok(client.post(f"/document/parts/{part_id}/revolve-features", json={"sketch_feature_id": profile["id"], "axis": ref_3d(first, "line", "ab"), "angle": 90, "mode": "boss"}))
    second = new_sketch_3d(part_id, *steps)
    edited(part_id, second, rel("p", "in_plane", ["a"], part={"plane": {"plane_feature_id": plane["id"]}}))
    top = corner(part_id, ring["id"], 20, 10, 0)
    edited(part_id, second, rel("q", "follow", ["b"], part=top))
    # The first sketch onto the plane through its own points, and each Feature onto the second sketch, which follows them.
    loop_error(edit(part_id, first, rel("p", "in_plane", ["a"], part={"plane": {"plane_feature_id": plane["id"]}})))
    points = {"point_refs": [ref_3d(second, "point", i) for i in "abc"]}
    loop_error(client.patch(f"/document/parts/{part_id}/create-plane-features/{plane['id']}", json=points))
    loop_error(client.patch(f"/document/parts/{part_id}/revolve-features/{ring['id']}", json={"axis": ref_3d(second, "line", "ab")}))
    origin = {"origin": {"point_ref": ref_3d(second, "point", "b")}}
    answer = client.patch(f"/document/parts/{part_id}/features/{profile['id']}/sketch-origin", json=origin)
    assert refused(answer) == {"type": "origin_reference_not_upstream"}
    assert mesh(part_id)


def test_an_extrude_that_a_sketch_follows_cannot_be_joined_to_the_tube_along_it():
    part_id = new_part()
    base, _, tube = from_a_corner(part_id)
    before = export_native(part_id)
    loop_error(patch_extrude(part_id, base, target_body_ids=[tube["id"]]))
    assert export_native(part_id) == before
    assert mesh(part_id)


def plane_through(part_id: str, sketch: dict, *point_ids: str) -> dict:
    points = [{"sketch_point_ref": {"sketch_id": sketch["sketch_id"], "entity_type": "point", "entity_id": i}} for i in point_ids]
    body = {"plane_type": "three_points", "point_refs": points}
    return ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))


def test_a_sketch_cannot_follow_what_is_made_after_it():
    part_id = new_part()
    sketch, _ = bent_tube(part_id)
    flat = new_sketch(part_id)
    later = plane_through(part_id, flat, *(flat_point(flat, *at) for at in [(0, 0), (9, 0), (0, 9)]))
    after = block(part_id, 200, 240)
    wanted = {"type": "invalid_step", "index": 0, "reason": "reference_not_upstream"}
    on_plane = rel("r", "in_plane", ["d"], part={"plane": {"plane_feature_id": later["id"]}})
    on_block = rel("r", "follow", ["d"], part=corner(part_id, after["id"], 200, 20, 20))
    for step in (on_plane, on_block):
        assert refused(edit(part_id, sketch, step)) == wanted
        state = {**sketch["state"], "relations": [{k: v for k, v in step.items() if k != "op"}]}
        assert refused(put_state(part_id, sketch, state)) == {**wanted, "index": None}
        answer = client.post(f"/document/parts/{part_id}/sketch-3d-features", json={"state": state}, params={"insert_before": flat["id"]})
        assert refused(answer) == {**wanted, "index": None}
        assert ok(client.post(f"/document/parts/{part_id}/sketch-3d-features", json={"state": state}))["solved"]


@pytest.mark.parametrize("call, body", [("sketch-origin", "origin"), ("sketch-alignment", "x_axis_ref")])
def test_the_origin_and_the_direction_of_a_2d_sketch_cannot_close_a_ring(call, body):
    """The ring: this sketch, a plane through its points, a 3D sketch on that plane, a tube along it, and the tube's own corner or edge. A
    3D sketch refuses to follow what is made after it, so it takes a file to have one."""
    part_id = new_part()
    sketch, tube = bent_tube(part_id)
    flat = new_sketch(part_id)
    later = plane_through(part_id, flat, *(flat_point(flat, *at) for at in [(0, 0), (9, 0), (0, 9)]))
    saved = export_native(part_id)
    state = next(f for f in saved["document"]["parts"][0]["features"] if f["id"] == sketch["id"])["state"]
    state["relations"].append({"id": "r", "kind": "in_plane", "points": ["a"], "lines": [], "axes": "", "part": {"plane": {"plane_feature_id": later["id"]}}, "inferred": False})
    import_native(saved)
    assert mesh(part_id)
    ref = {"origin": {"point_ref": {"vertex_ref": {"body_id": tube["id"], "shape_type": "vertex", "index": 0}}}}
    if body == "x_axis_ref":
        ref = {"x_axis_ref": {"edge_ref": {"body_id": tube["id"], "shape_type": "edge", "index": 0}}}
    loop_error(client.patch(f"/document/parts/{part_id}/features/{flat['id']}/{call}", json=ref))
    assert mesh(part_id)


# --- With the history


def test_a_later_sketch_can_follow_the_tube_of_an_earlier_one():
    part_id = new_part()
    first, tube = bent_tube(part_id)
    second = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0, -60, 0), line("ab", "a", "b"))
    edited(part_id, second, rel("r", "follow", ["a"], part=corner(part_id, tube["id"], 80 - 5, 60, 95)))
    edited(part_id, first, {"op": "move", "points": {"d": [80, 90, 100]}})
    assert at(read(part_id, second))["a"] == pytest.approx((75, 90, 95))


def test_a_round_trip_keeps_the_same_corner_when_it_has_a_new_number():
    part_id = new_part()
    base, sketch, _ = from_a_corner(part_id)
    import_native(json.loads(json.dumps(export_native(part_id))))
    round_edge(part_id, base["id"], (-20, -20, 0), (-20, -20, 20), insert_before=sketch["id"])
    ok(patch_extrude(part_id, base, end_distance=50.0), 200)
    assert at(read(part_id, sketch))["a"] == pytest.approx((20, 20, 50))
