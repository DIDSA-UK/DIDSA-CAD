"""A Create Plane square to a line of a 3D sketch at one of its ends (bug report 29 Dec, brief B): `sketch_3d_line_ref` with `sketch_3d_point_ref`.
Needs a real pythonocc-core environment."""

import math

import pytest

from tests.sketch3d_support import line, point, rel
from tests.test_extrude_end_conditions import feature, refused
from tests.test_sketch_3d_feature import edited, new_sketch_3d, url
from tests.wall_helpers import bodies, chain_sketch, client, export_native, import_native, new_part, ok, post_extrude, volume

SLOPE = [point("a", 0, 0, 0), point("b", 30, 40, 120), point("c", 30, 40, 200), line("ab", "a", "b"), line("bc", "b", "c")]
SLOPE_UNIT = (3 / 13, 4 / 13, 12 / 13)


def ref(sketch: dict, kind: str, entity_id: str) -> dict:
    return {"feature_id": sketch["id"], "entity_type": kind, "entity_id": entity_id}


def body(sketch: dict, line_id: str, point_id: str) -> dict:
    return {"plane_type": "normal_to_line_at_point", "sketch_3d_line_ref": ref(sketch, "line", line_id), "sketch_3d_point_ref": ref(sketch, "point", point_id)}


def post(part_id: str, data: dict):
    return client.post(f"/document/parts/{part_id}/create-plane-features", json=data)


def patch(part_id: str, plane: dict, data: dict):
    return client.patch(f"/document/parts/{part_id}/create-plane-features/{plane['id']}", json=data)


def a_sketch(*more) -> tuple[str, dict]:
    part_id = new_part()
    return part_id, new_sketch_3d(part_id, *SLOPE, *more)


@pytest.mark.parametrize("end, place", [("a", (0, 0, 0)), ("b", (30, 40, 120))])
def test_square_to_a_sloping_line_at_either_end(end, place):
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "ab", end)))
    assert plane["origin"] == pytest.approx(place) and plane["normal"] == pytest.approx(SLOPE_UNIT)
    for axis in ("x_axis", "y_axis"):
        assert sum(p * q for p, q in zip(plane[axis], plane["normal"])) == pytest.approx(0, abs=1e-9)
    assert plane["sketch_3d_line_ref"] == ref(sketch, "line", "ab") and plane["sketch_3d_point_ref"] == ref(sketch, "point", end)
    assert plane["line_ref"] is None and plane["point_ref"] is None


def test_a_line_from_the_origin():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, point("a", 0, 0, 50), line("o", "origin", "a"))
    plane = ok(post(part_id, body(sketch, "o", "origin")))
    assert plane["origin"] == pytest.approx((0, 0, 0)) and plane["normal"] == pytest.approx((0, 0, 1))


def test_a_point_that_is_not_an_end_and_one_of_another_sketch_are_refused():
    part_id, sketch = a_sketch()
    detail = refused(post(part_id, body(sketch, "ab", "c")))
    assert detail == {"type": "point_not_on_line", "feature_id": sketch["id"], "line_id": "ab", "point_id": "c"}
    other = new_sketch_3d(part_id, *SLOPE)
    data = body(sketch, "ab", "a")
    data["sketch_3d_point_ref"] = ref(other, "point", "a")
    assert refused(post(part_id, data))["type"] == "point_not_on_line"


def test_both_or_neither_and_nothing_else():
    part_id, sketch = a_sketch()
    whole = body(sketch, "ab", "a")
    for missing in ("sketch_3d_line_ref", "sketch_3d_point_ref"):
        assert post(part_id, {k: v for k, v in whole.items() if k != missing}).status_code == 422
    assert post(part_id, {**whole, "offset": 3}).status_code == 422
    assert post(part_id, {**whole, "sketch_3d_line_ref": ref(sketch, "point", "a")}).status_code == 422
    other_type = {"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 1, "sketch_3d_line_ref": ref(sketch, "line", "ab")}
    assert post(part_id, other_type).status_code == 422


def test_an_edit_of_the_3d_sketch_moves_the_plane_and_the_refs_can_be_changed():
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "bc", "c")))
    assert plane["origin"] == pytest.approx((30, 40, 200))
    edited(part_id, sketch, {"op": "move", "points": {"c": [30, 40, 260]}})
    assert feature(part_id, plane["id"])["origin"] == pytest.approx((30, 40, 260))
    changed = ok(patch(part_id, plane, {"sketch_3d_line_ref": ref(sketch, "line", "ab"), "sketch_3d_point_ref": ref(sketch, "point", "a")}), 200)
    assert changed["origin"] == pytest.approx((0, 0, 0))


def test_a_deleted_line_is_the_planes_lost_reference():
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "bc", "b")))
    edited(part_id, sketch, {"op": "delete", "ids": ["bc"]})
    listed = feature(part_id, plane["id"])
    assert listed["has_lost_reference"] and "line_missing" in listed["reference_reasons"].values()


def test_it_is_saved_and_opened_and_an_extrude_goes_on_it():
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "ab", "b")))
    flat = chain_sketch(part_id, [(-5, -5), (5, -5), (5, 5), (-5, 5)], closed=True, plane=None, plane_feature_id=plane["id"])
    made = ok(post_extrude(part_id, flat))
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(1000)
    saved = export_native(part_id)
    import_native(saved)
    listed = feature(part_id, plane["id"])
    assert listed["sketch_3d_line_ref"] == ref(sketch, "line", "ab") and listed["origin"] == pytest.approx((30, 40, 120))
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(1000)


def test_deleting_the_3d_sketch_takes_the_plane_with_it():
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "ab", "a")))
    deleted = ok(client.delete(f"/document/parts/{part_id}/features/{sketch['id']}/cascade"), 200)
    assert plane["id"] in deleted["deleted_feature_ids"]


def test_the_3d_sketch_cannot_follow_what_is_made_on_the_plane():
    part_id, sketch = a_sketch()
    plane = ok(post(part_id, body(sketch, "bc", "c")))
    step = rel("r", "in_plane", ["a"], part={"plane": {"plane_feature_id": plane["id"]}})
    answer = client.post(url(part_id, sketch, "/edit"), json={"steps": [step]})
    assert answer.status_code == 422 and "depends_on_this_feature" in answer.text
