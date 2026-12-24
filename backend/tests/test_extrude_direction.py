"""An Extrude along a direction instead of the sketch normal (docs/extrude-scope.md, brief A), through the API on a real kernel."""

import json
import math

import pytest
from OCC.Core.BRep import BRep_Tool
from OCC.Core.TopAbs import TopAbs_EDGE
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from tests.wall_helpers import (
    assert_good,
    chain,
    chain_sketch,
    client,
    export_native,
    import_native,
    inside,
    line,
    mesh,
    new_part,
    new_sketch,
    ok,
    bodies,
    only_body,
    patch_extrude,
    point,
    post_extrude,
    volume,
)

SQUARE = [(0, 0), (20, 0), (20, 10), (0, 10)]


def _slanted_line(part_id: str, dx: float, dz: float) -> dict:
    """A direction (dx, 0, dz) in the world: a line in a sketch on XZ. Its resolved frame says which way its x and y run."""
    sketch = new_sketch(part_id, "XZ")
    x_axis, y_axis = sketch["resolved_x_axis"], sketch["resolved_y_axis"]
    u = dx * x_axis[0] + dz * x_axis[2]
    v = dx * y_axis[0] + dz * y_axis[2]
    return {"sketch_line_ref": line(sketch, point(sketch, 0, 0), point(sketch, u, v))}


def _angled(part_id: str, degrees_from_plane: float) -> dict:
    a = math.radians(degrees_from_plane)
    return _slanted_line(part_id, 50 * math.cos(a), 50 * math.sin(a))


def _reason(answer) -> dict:
    assert answer.status_code == 422, answer.text
    return answer.json()["detail"]


def test_a_solid_runs_along_a_slanted_line_and_the_distance_is_measured_along_it():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    direction = _slanted_line(part_id, 30, 40)  # 3-4-5: 10 along it is 6 across and 8 up
    made = ok(post_extrude(part_id, sketch, direction_ref=direction))
    assert made["direction_ref"]["sketch_line_ref"] == direction["sketch_line_ref"]
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(200 * 8)
    assert_good(shape)
    assert inside(shape, 20 + 5.9, 5, 7.95) and not inside(shape, 0.5, 5, 7.9) and not inside(shape, 23, 5, 8.1)


def test_a_direction_that_points_backwards_is_turned_round():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    ok(post_extrude(part_id, sketch, direction_ref=_slanted_line(part_id, -30, -40)))
    assert inside(only_body(part_id), 25, 5, 7.9)


def test_start_and_end_distance_both_run_along_the_direction():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    ok(post_extrude(part_id, sketch, direction_ref=_slanted_line(part_id, 30, 40), start_distance=-5.0, end_distance=5.0))
    shape = only_body(part_id)
    assert inside(shape, 22.5, 5, 3.9) and inside(shape, -2.5, 5, -3.9) and not inside(shape, 10, 5, 4.1)


def test_the_normal_itself_as_a_direction_gives_the_plain_extrude():
    for extra in ({}, {"thickness": 2.0, "thickness_direction": "symmetric"}):
        volumes = []
        for direction in (None, {"fixed_axis": "z"}):
            part_id = new_part()
            ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), direction_ref=direction, **extra))
            volumes.append(volume(only_body(part_id)))
        assert volumes[0] == pytest.approx(volumes[1], rel=1e-9)


@pytest.mark.parametrize("side,area", [("outward", 24 * 14 - 200), ("inward", 200 - 16 * 6), ("symmetric", 22 * 12 - 18 * 8)])
def test_a_closed_wall_along_a_direction_is_measured_in_the_sketch(side, area):
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    ok(post_extrude(part_id, sketch, direction_ref=_slanted_line(part_id, 40, 40), thickness=2.0, thickness_direction=side))
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(area * 10 / math.sqrt(2))
    assert_good(shape)


def test_a_negative_thickness_on_a_closed_wall_means_what_it_means_without_a_direction():
    volumes = []
    for direction in (None, {"fixed_axis": "z"}):
        part_id = new_part()
        sketch = chain_sketch(part_id, SQUARE, closed=True)
        ok(post_extrude(part_id, sketch, direction_ref=direction, thickness=-2.0, thickness_direction="outward"))
        volumes.append(volume(only_body(part_id)))
    assert volumes == pytest.approx([(200 - 16 * 6) * 10] * 2)


@pytest.mark.parametrize(
    "side,area",
    [
        ("outward", (44**2 - 40**2) + (16**2 - 12**2)),  # out of the material: into the hole
        ("inward", (40**2 - 36**2) + (20**2 - 16**2)),
        ("symmetric", (42**2 - 38**2) + (18**2 - 14**2)),
    ],
)
def test_holes_get_their_own_walls_along_a_direction(side, area):
    # Without a direction, a thin Extrude of a profile with a hole fails today (`thin_extrude_failed` from the hollowed prism).
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (40, 0), (40, 40), (0, 40)], closed=True)
    chain(sketch, [(12, 12), (28, 12), (28, 28), (12, 28)], closed=True)
    ok(post_extrude(part_id, sketch, direction_ref={"fixed_axis": "z"}, thickness=2.0, thickness_direction=side))
    assert sum(volume(shape) for shape in bodies(part_id).values()) == pytest.approx(area * 10)


def test_walls_that_run_into_a_holes_wall_are_refused():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (40, 0), (40, 40), (0, 40)], closed=True)
    chain(sketch, [(3, 3), (37, 3), (37, 37), (3, 37)], closed=True)
    detail = _reason(post_extrude(part_id, sketch, direction_ref={"fixed_axis": "z"}, thickness=2.0, thickness_direction="inward"))
    assert detail["type"] == "thin_extrude_failed" and detail["reason"] == "overlaps"


def test_an_open_wall_runs_along_a_direction():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (20, 0), (20, 10)])
    ok(post_extrude(part_id, sketch, direction_ref=_slanted_line(part_id, 30, 40), thickness=2.0))
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx(56 * 8)
    assert_good(shape)


def test_a_cut_runs_along_a_direction():
    part_id = new_part()
    block = ok(post_extrude(part_id, chain_sketch(part_id, [(-10, -10), (50, -10), (50, 30), (-10, 30)], closed=True)))
    hole = chain_sketch(part_id, [(0, 0), (10, 0), (10, 10), (0, 10)], closed=True)
    direction = _slanted_line(part_id, 30, 40)
    ok(post_extrude(part_id, hole, extrude_type="cut", target_body_ids=[block["id"]], direction_ref=direction, start_distance=-5.0, end_distance=30.0))
    assert volume(only_body(part_id)) == pytest.approx(60 * 40 * 10 - 100 * 10)


# --- what it may not be -------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("degrees,fine", [(0, False), (0.5, False), (-0.5, False), (1.5, True)])
def test_a_direction_in_the_sketch_plane_is_refused(degrees, fine):
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    answer = post_extrude(part_id, sketch, direction_ref=_angled(part_id, degrees))
    if fine:
        assert volume(only_body(part_id)) == pytest.approx(200 * 10 * math.sin(math.radians(degrees)), rel=1e-6)
        return
    assert _reason(answer) == {"type": "direction_in_sketch_plane"}
    assert bodies(part_id) == {}


def test_draft_and_a_direction_do_not_go_together_on_create_or_update():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    refused = {"type": "draft_not_supported", "with": "direction"}
    assert _reason(post_extrude(part_id, sketch, draft_angle=5.0, direction_ref={"fixed_axis": "z"})) == refused
    made = ok(post_extrude(part_id, sketch, draft_angle=5.0))
    assert _reason(patch_extrude(part_id, made, direction_ref={"fixed_axis": "z"})) == refused
    ok(patch_extrude(part_id, made, draft_angle=None, direction_ref={"fixed_axis": "z"}), 200)


def test_a_direction_names_exactly_one_thing():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    assert post_extrude(part_id, sketch, direction_ref={}).status_code == 422


def test_an_update_keeps_the_direction_unless_it_says_null():
    part_id = new_part()
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), direction_ref=_slanted_line(part_id, 30, 40)))
    kept = ok(patch_extrude(part_id, made, end_distance=20.0), 200)
    assert kept["direction_ref"] is not None and volume(only_body(part_id)) == pytest.approx(200 * 16)
    cleared = ok(patch_extrude(part_id, made, direction_ref=None), 200)
    assert cleared["direction_ref"] is None and volume(only_body(part_id)) == pytest.approx(200 * 20)


# --- its source: an edge, deleted, lost ------------------------------------------------------------------------------------------


def _with_edge_direction() -> tuple[str, dict, dict]:
    """A block, and a square extruded along one of its slanted edges."""
    part_id = new_part()
    side = new_sketch(part_id, "XZ")
    x_axis, y_axis = side["resolved_x_axis"], side["resolved_y_axis"]
    corners = [(100, 0), (120, 0), (150, 40), (130, 40)]  # world x and z: two of its sides run along (3, 4)
    chain(side, [(x * x_axis[0] + z * x_axis[2], x * y_axis[0] + z * y_axis[2]) for x, z in corners], closed=True)
    block = ok(post_extrude(part_id, side))
    shape = bodies(part_id)[block["id"]]
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_EDGE, edges)
    for i in range(1, edges.Size() + 1):
        edge = topods.Edge(edges.FindKey(i))
        a, b = BRep_Tool.Pnt(topexp.FirstVertex(edge)), BRep_Tool.Pnt(topexp.LastVertex(edge))
        if abs(abs(b.X() - a.X()) - 30) < 1e-6 and abs(abs(b.Z() - a.Z()) - 40) < 1e-6:
            break
    ref = {"edge_ref": {"body_id": block["id"], "shape_type": "edge", "index": i - 1}}
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), direction_ref=ref))
    return part_id, block, made


def test_an_edge_gives_the_direction():
    part_id, _, made = _with_edge_direction()
    shape = bodies(part_id)[made["id"]]
    assert volume(shape) == pytest.approx(200 * 8) and inside(shape, 25, 5, 7.9)


def _vertical_edge(shape) -> int:
    edges = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_EDGE, edges)
    for i in range(1, edges.Size() + 1):
        edge = topods.Edge(edges.FindKey(i))
        a, b = BRep_Tool.Pnt(topexp.FirstVertex(edge)), BRep_Tool.Pnt(topexp.LastVertex(edge))
        if math.hypot(a.X() - b.X(), a.Y() - b.Y()) < 1e-6:
            return i - 1
    raise AssertionError("no vertical edge")


def test_a_direction_from_something_that_depends_on_the_extrude_is_refused():
    part_id = new_part()
    first = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True)))
    # The second one is fused into the first, so it depends on it; the merged body carries the first one's id.
    plane_face = {"fixed_plane": "XY"}
    plane = ok(
        client.post(
            f"/document/parts/{part_id}/create-plane-features",
            json={
                "plane_type": "parallel_to_face_through_vertex",
                "face_refs": [plane_face],
                "vertex_ref": {"body_id": first["id"], "shape_type": "vertex", "index": 0},
            },
        )
    )
    on_it = new_sketch(part_id, None, plane_feature_id=plane["id"])
    chain(on_it, [(40, 0), (50, 0), (50, 10), (40, 10)], closed=True)
    second = ok(post_extrude(part_id, on_it))
    for body_id in (second["id"], first["id"]):
        ref = {"edge_ref": {"body_id": body_id, "shape_type": "edge", "index": _vertical_edge(bodies(part_id)[body_id])}}
        assert patch_extrude(part_id, first, direction_ref=ref).status_code == 422
    assert len(mesh(part_id)) == 2


def test_the_distance_can_still_be_edited_after_the_directions_edge_was_filleted():
    part_id, block, made = _with_edge_direction()
    edge = made["direction_ref"]["edge_ref"]
    ok(
        client.post(
            f"/document/parts/{part_id}/fillet-features",
            json={"edge_refs": [{"body_id": block["id"], "shape_type": "edge", "index": edge["index"]}], "radius": 1.0},
        )
    )
    ok(patch_extrude(part_id, made, end_distance=20.0), 200)
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(200 * 16)


def test_deleting_what_the_direction_comes_from_takes_the_extrude_along():
    part_id, block, made = _with_edge_direction()
    preview = ok(client.get(f"/document/parts/{part_id}/features/{block['id']}/cascade-preview"), 200)
    assert made["id"] in json.dumps(preview)
    ok(client.delete(f"/document/parts/{part_id}/features/{block['id']}/cascade"), 200)
    assert made["id"] not in {f["id"] for f in ok(client.get(f"/document/parts/{part_id}/features"), 200)}


def test_a_lost_edge_skips_the_extrude_and_the_mesh_still_answers():
    part_id, block, made = _with_edge_direction()
    assert len(mesh(part_id)) == 2
    # Gone for this rebuild only, as when the app rolls the part back.
    answer = client.get(f"/document/parts/{part_id}/mesh", params={"rollback_excluded_feature_ids": [block["id"]]})
    assert made["id"] not in {body["body_id"] for body in ok(answer, 200)}


def test_a_direction_that_turns_into_the_sketch_plane_later_skips_the_extrude():
    part_id = new_part()
    ok(post_extrude(part_id, chain_sketch(part_id, [(100, 0), (110, 0), (110, 10), (100, 10)], closed=True)))
    slant = new_sketch(part_id, "XZ")
    a, b = point(slant, 0, 0), point(slant, 30, 40)
    ref = {"sketch_line_ref": line(slant, a, b)}
    ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), direction_ref=ref))
    assert len(mesh(part_id)) == 2
    ok(client.patch(f"/sketch/sketches/{slant['sketch_id']}/points/{b}", json={"x": 30, "y": 0}), 200)
    assert len(mesh(part_id)) == 1


def test_a_direction_survives_saving_and_a_plain_extrude_does_not_mention_it():
    part_id = new_part()
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), direction_ref=_slanted_line(part_id, 30, 40)))
    plain = ok(post_extrude(part_id, chain_sketch(part_id, [(60, 0), (70, 0), (70, 5)] + [(60, 5)], closed=True)))
    exported = export_native(part_id)
    by_id = {f["id"]: f for f in exported["document"]["parts"][0]["features"]}
    assert "direction_ref" in by_id[made["id"]] and "direction_ref" not in by_id[plain["id"]]
    before = sorted(volume(s) for s in bodies(part_id).values())
    import_native(json.loads(json.dumps(exported)))
    assert sorted(volume(s) for s in bodies(part_id).values()) == pytest.approx(before)
    assert json.dumps(export_native(part_id)["document"]) == json.dumps(exported["document"])
