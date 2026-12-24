"""An Extrude or Sweep that can no longer be built (docs/extrude-worker-briefs.md, "Whole-plan review", R1, R2, R4, R5): Cancel and Undo can
put its values back, it always says why it is left out, and it cannot be made to depend on something later in the tree."""

import pytest
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.GeomAbs import GeomAbs_Cylinder, GeomAbs_Line
from OCC.Core.TopAbs import TopAbs_EDGE
from OCC.Core.TopExp import topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape
from OCC.Core.TopoDS import topods

from tests.test_extrude_end_conditions import SQUARE, block, cut, face_of_kind, faces, feature, flat_face_at, rect, refused, rod, slanted_line, up_to
from tests.test_sweep_thin import STRAIGHT, _path
from tests.wall_helpers import (
    bodies,
    chain,
    chain_sketch,
    client,
    export_native,
    import_native,
    line,
    point,
    mesh,
    new_part,
    new_sketch,
    ok,
    patch_extrude,
    post_extrude,
    post_sweep,
    volume,
)

NOTHING_CLOSED = "no_usable_profile: Its sketch no longer has a closed shape, so this {} is left out."
NO_ONE_LINE = "no_usable_profile: Its sketch no longer has a closed shape or one single open line, so this {} is left out."


def _open_up(sketch: dict) -> None:
    """Takes one side out of a closed shape."""
    lines = [e for e in ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/lines"), 200) if not e.get("construction")]
    ok(client.delete(f"/sketch/sketches/{sketch['sketch_id']}/lines/{lines[-1]['id']}"), 200)


def _make(kind: str, part_id: str, sketch: dict, **extra) -> dict:
    return ok(post_extrude(part_id, sketch, **extra) if kind == "extrude" else post_sweep(part_id, sketch, _path(part_id, STRAIGHT), **extra))


def _patch(kind: str, part_id: str, made: dict, **body):
    return client.patch(f"/document/parts/{part_id}/{kind}-features/{made['id']}", json=body)


# --- R5 and R4: what is left out says why


@pytest.mark.parametrize("kind", ["extrude", "sweep"])
def test_a_shape_that_was_opened_is_left_out_and_says_so(kind):
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    made = _make(kind, part_id, sketch)
    assert len(mesh(part_id)) == 1 and feature(part_id, made["id"])["warnings"] == []
    _open_up(sketch)
    # Before anything asked for a mesh, too: an app may read the list first.
    assert feature(part_id, made["id"])["warnings"] == [NOTHING_CLOSED.format(kind.capitalize())]
    assert mesh(part_id) == []


@pytest.mark.parametrize("kind", ["extrude", "sweep"])
def test_a_wall_with_a_second_line_beside_it_is_left_out_and_says_so(kind):
    part_id = new_part()
    sketch = chain_sketch(part_id, [(-5, 0), (5, 0)])
    made = _make(kind, part_id, sketch, thickness=1.0)
    chain(sketch, [(-5, 8), (5, 8)])
    assert mesh(part_id) == []
    assert feature(part_id, made["id"])["warnings"] == [NO_ONE_LINE.format(kind.capitalize())]


def test_a_thin_sweep_that_no_longer_fits_says_so_until_it_does():
    part_id = new_part()
    sketch = new_sketch(part_id)
    ids = [point(sketch, *p) for p in [(-10, 20), (-10, 0), (10, 0), (10, 20)]]
    for a, b in zip(ids, ids[1:]):
        line(sketch, a, b)
    made = _make("sweep", part_id, sketch, thickness=4.0)

    def side_at(x):
        for point_id, y in zip(ids[2:], (0, 20)):
            ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{point_id}", json={"x": x, "y": y}), 200)

    side_at(-5)
    assert feature(part_id, made["id"])["warnings"] == ["thin_sweep_failed: Its wall no longer fits, so this Sweep is left out."]
    assert mesh(part_id) == []
    side_at(10)
    assert feature(part_id, made["id"])["warnings"] == [] and len(mesh(part_id)) == 1


# --- R1: Cancel and Undo


@pytest.mark.parametrize("kind", ["extrude", "sweep"])
def test_the_old_values_can_be_put_back_after_the_sketch_was_opened(kind):
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    made = _make(kind, part_id, sketch)
    _open_up(sketch)
    ok(_patch(kind, part_id, made, thickness=2.0), 200)  # the preview
    assert len(mesh(part_id)) == 1
    assert _patch(kind, part_id, made, thickness=None).status_code == 400  # still refused as a new value

    back = ok(_patch(kind, part_id, made, thickness=None, restore=True), 200)
    assert back["thickness"] is None and back["warnings"] == [NOTHING_CLOSED.format(kind.capitalize())]
    assert mesh(part_id) == []


def test_an_end_that_no_longer_fits_and_a_lost_shape_can_be_put_back():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    sketch = chain_sketch(part_id, rect(-5, 5, -50, 50), closed=True)
    ref = {"sketch_id": sketch["sketch_id"], "entity_type": "line", "entity_id": "gone"}
    made = ok(post_extrude(part_id, sketch))
    assert refused(patch_extrude(part_id, made, **up_to(end)))["type"] == "up_to_face_misses"
    saved = ok(patch_extrude(part_id, made, **up_to(end), restore=True), 200)
    assert saved["end_type"] == "up_to_face" and saved["warnings"][0].startswith("up_to_face_misses: ")
    lost = ok(patch_extrude(part_id, made, end_type="distance", profile_refs=[ref], restore=True), 200)
    assert lost["warnings"][0].startswith("invalid_profile_ref: ")
    fine = ok(patch_extrude(part_id, made, profile_refs=[], restore=True), 200)
    assert fine["warnings"] == [] and len(mesh(part_id)) == 2


def _vertical_edge(part_id: str, body_id: str) -> dict:
    for index, edge in enumerate(edges(bodies(part_id)[body_id])):
        curve = BRepAdaptor_Curve(edge)
        if curve.GetType() == GeomAbs_Line and abs(abs(curve.Line().Direction().Z()) - 1) < 1e-9:
            return {"edge_ref": {"body_id": body_id, "shape_type": "edge", "index": index}}
    raise AssertionError("no vertical edge")


def edges(shape) -> list:
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_EDGE, found)
    return [topods.Edge(found.FindKey(i)) for i in range(1, found.Size() + 1)]


def test_a_sweep_along_an_edge_that_is_gone_can_be_put_back_and_is_left_out():
    part_id = new_part()
    other_sketch = chain_sketch(part_id, rect(100, 110, 0, 10), closed=True)
    other = ok(post_extrude(part_id, other_sketch))
    along_edge = [_vertical_edge(part_id, other["id"])]
    made = ok(post_sweep(part_id, chain_sketch(part_id, SQUARE, closed=True), along_edge))
    ok(_patch("sweep", part_id, made, path_refs=_path(part_id, STRAIGHT)), 200)
    _open_up(other_sketch)
    put_back = ok(_patch("sweep", part_id, made, path_refs=along_edge, restore=True), 200)
    assert put_back["warnings"] == ["missing_reference: The face, plane or edge it uses is lost, so this Sweep is left out."]
    assert mesh(part_id) == []  # and an answer, not an error


@pytest.mark.parametrize("picked_another", [False, True])
def test_putting_back_an_end_that_is_lost_does_not_take_the_face_with_its_number(picked_another):
    part_id = new_part()
    # A block with a rod across it (its curved side is the end) and enough pockets for the block alone to have a face with that number too.
    stock = block(part_id, z0=-40.0, z1=-20.0)
    ring = new_sketch(part_id, "XZ")
    ok(client.post(f"/sketch/sketches/{ring['sketch_id']}/circles", json={"center_point_id": point(ring, 0, -20), "radius": 8}))
    ok(post_extrude(part_id, ring, start_distance=-15.0, end_distance=15.0, target_body_ids=[stock["id"]]))
    for x in (-18, 12):
        ok(cut(part_id, [stock], points=rect(x, x + 4, -18, 18), end_type="distance", start_distance=-30.0, end_distance=-10.0))
    side = face_of_kind(part_id, stock["id"], GeomAbs_Cylinder)
    made = ok(post_extrude(part_id, chain_sketch(part_id, rect(-2, 2, -2, 2), closed=True), **up_to(side, end_side="negative")))
    assert made["warnings"] == []
    circle = ok(client.get(f"/sketch/sketches/{ring['sketch_id']}/circles"), 200)[0]
    ok(client.delete(f"/sketch/sketches/{ring['sketch_id']}/circles/{circle['id']}"), 200)
    gone = feature(part_id, made["id"])
    assert gone["lost_references"] == ["end_ref.face_ref"] and gone["warnings"][0].startswith("missing_reference: ")
    if picked_another:
        ok(patch_extrude(part_id, made, **up_to({"fixed_plane": "XY"}), restore=True), 200)
        someone_else = {"X-Document-Session": "someone-else"}
        ok(client.post("/document/new", headers=someone_else), 201)
    # The number is still a face's: only what the server remembers of the old one tells them apart.
    assert side["face_ref"]["index"] < len(faces(bodies(part_id)[stock["id"]]))
    put_back = ok(patch_extrude(part_id, made, **up_to(side, end_side="negative"), restore=True), 200)
    assert put_back["lost_references"] == ["end_ref.face_ref"] and put_back["warnings"] == gone["warnings"]


def test_the_quick_mesh_does_not_say_that_something_is_left_out():
    part_id = new_part()
    stock = block(part_id)
    beside = block(part_id, x0=20, x1=60, target_body_ids=[stock["id"]])  # its top and the stock's become one face, not so in the quick mesh
    top = flat_face_at(part_id, stock["id"], 20.0)
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), **up_to(top)))
    assert beside["id"] not in bodies(part_id) and made["id"] in bodies(part_id)
    ok(client.get(f"/document/parts/{part_id}/mesh", params={"tier": "coarse"}), 200)
    assert feature(part_id, made["id"])["warnings"] == []


def test_a_draft_on_a_sketch_that_got_a_second_shape_can_be_put_back_and_is_left_out():
    part_id = new_part()
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    made = ok(post_extrude(part_id, sketch, draft_angle=5.0))
    chain(sketch, rect(20, 30, 0, 10), closed=True)
    ok(patch_extrude(part_id, made, draft_angle=None), 200)
    assert patch_extrude(part_id, made, draft_angle=5.0).status_code == 422
    assert ok(patch_extrude(part_id, made, draft_angle=5.0, restore=True), 200)["warnings"][0].startswith("draft_multi_profile: ")
    assert mesh(part_id) == []


@pytest.mark.parametrize(
    "body, status",
    [
        ({"start_distance": 5.0, "end_distance": 5.0}, 400),
        ({"thickness": 0.0}, 400),
        ({"end_type": "up_to_face"}, 422),
        ({"end_type": "through_all"}, 422),
        ({"draft_angle": 95.0}, 400),
        ({"extrude_type": "cut"}, 422),
        ({"direction_ref": {}}, 422),
    ],
)
def test_a_payload_that_makes_no_sense_is_refused_with_restore_too(body, status):
    part_id = new_part()
    made = block(part_id)
    before = feature(part_id, made["id"])
    assert patch_extrude(part_id, made, **body, restore=True).status_code == status
    assert feature(part_id, made["id"]) == before


def test_a_loop_is_refused_with_restore_too():
    part_id = new_part()
    made = block(part_id)
    on_it = _plane_on(part_id, made, 20)
    answer = refused(patch_extrude(part_id, made, **up_to({"plane_feature_id": on_it["id"]}), restore=True))
    assert answer == {"type": "invalid_end", "reason": "depends_on_this_feature"}

    swept = _make("sweep", part_id, chain_sketch(part_id, SQUARE, closed=True))
    own_edge = {"edge_ref": {"body_id": swept["id"], "shape_type": "edge", "index": 1}}
    after = ok(post_extrude(part_id, _sketch_on(part_id, _plane_on(part_id, swept, 50))))
    later_edge = {"edge_ref": {"body_id": after["id"], "shape_type": "edge", "index": 1}}
    for path in (own_edge, later_edge):
        answer = refused(_patch("sweep", part_id, swept, path_refs=[path], restore=True))
        assert answer == {"type": "invalid_path_ref", "reason": "depends_on_this_feature"}
    assert len(mesh(part_id)) == 3


def test_the_server_says_it_can():
    assert "extrude.restore" in client.get("/health").json()["api_features"]


# --- R2: nothing later in the tree


def _plane_on(part_id: str, made: dict, z: float, offset: float = 5.0) -> dict:
    body = {"plane_type": "offset_face", "face_refs": [flat_face_at(part_id, made["id"], z)], "offset": offset}
    return ok(client.post(f"/document/parts/{part_id}/create-plane-features", json=body))


def _sketch_on(part_id: str, plane: dict) -> dict:
    sketch = new_sketch(part_id, None, plane_feature_id=plane["id"])
    chain(sketch, rect(0, 2, 0, 2), closed=True)
    return sketch


def _cut_and_later(part_id: str) -> tuple[dict, dict, dict, dict]:
    """A block, a cut in it, and after the cut: a taller block with a plane on it, and a slanted line."""
    base = block(part_id)
    made = ok(cut(part_id, [base], end_type="distance", start_distance=0.0, end_distance=8.0))
    tall = block(part_id, x0=100, x1=140, z1=7.0)
    line_ref = slanted_line(part_id, 1.0, 2.0)
    return made, _plane_on(part_id, tall, 7), flat_face_at(part_id, tall["id"], 7), line_ref


def test_an_end_or_a_direction_from_later_in_the_tree_is_refused_and_nothing_moves():
    part_id = new_part()
    made, plane, face, line_ref = _cut_and_later(part_id)
    before = feature(part_id, made["id"])
    for end in ({"plane_feature_id": plane["id"]}, face):
        assert refused(patch_extrude(part_id, made, **up_to(end))) == {"type": "reference_not_upstream", "field": "end_ref"}
    assert refused(patch_extrude(part_id, made, direction_ref=line_ref)) == {"type": "reference_not_upstream", "field": "direction_ref"}
    assert feature(part_id, made["id"]) == before


def test_a_new_extrude_put_in_earlier_cannot_use_what_comes_after_it():
    part_id = new_part()
    made, plane, face, line_ref = _cut_and_later(part_id)
    earlier = {"sketch_feature_id": made["sketch_feature_id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 1.0}
    url = f"/document/parts/{part_id}/extrude-features"
    for extra, field in ((up_to(face), "end_ref"), ({"direction_ref": line_ref}, "direction_ref")):
        answer = client.post(url, json={**earlier, **extra}, params={"insert_before": made["id"]})
        assert refused(answer) == {"type": "reference_not_upstream", "field": field}
    ok(client.post(url, json={**earlier, "direction_ref": line_ref}))  # at the end of the tree it is not later


def test_a_file_that_has_a_later_end_still_opens_and_can_be_edited():
    part_id = new_part()
    made, plane, _, line_ref = _cut_and_later(part_id)
    later_end = {"plane_feature_id": plane["id"]}
    from app.document.models import ExtrudeEnd, PlaneRef
    from app.document.store import get_part_or_404

    stored = get_part_or_404(part_id).get_feature(made["id"])
    stored.end_type, stored.end_ref = ExtrudeEnd.UP_TO_FACE, PlaneRef(plane_feature_id=plane["id"])
    exported = export_native(part_id)
    import_native(exported)
    assert export_native(part_id) == exported
    before = sorted(volume(shape) for shape in bodies(part_id).values())

    ok(patch_extrude(part_id, made, **up_to(later_end), start_distance=0.0), 200)  # sent back as it is
    ok(patch_extrude(part_id, made, end_distance=9.0), 200)  # not named at all
    assert refused(patch_extrude(part_id, made, direction_ref=line_ref))["field"] == "direction_ref"
    # Cancel after a preview that took the end away.
    ok(patch_extrude(part_id, made, end_type="distance"), 200)
    assert refused(patch_extrude(part_id, made, **up_to(later_end)))["field"] == "end_ref"
    ok(patch_extrude(part_id, made, **up_to(later_end), restore=True), 200)
    assert sorted(volume(shape) for shape in bodies(part_id).values()) == pytest.approx(before)
