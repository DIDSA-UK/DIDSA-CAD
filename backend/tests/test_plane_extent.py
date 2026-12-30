"""The size a made plane is drawn and picked at (bug report 29 Dec, brief C): `extent` on a Create Plane, `app.document.plane_extent`. Needs a
real pythonocc-core environment."""

import pytest
from OCC.Core.TopAbs import TopAbs_FACE
from OCC.Core.TopExp import topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.document import body_cache, plane_extent
from app.document.create_plane import _resolve_planar_face
from app.document.models import PlaneRef, SubShapeRef, SubShapeType
from app.document.store import get_part_or_404
from tests.sketch3d_support import line, point
from tests.test_create_plane_sketch_3d import body as square_to_line, patch, post
from tests.test_extrude_end_conditions import refused
from tests.test_sketch_3d_feature import new_sketch_3d
from tests.wall_helpers import bodies, chain_sketch, client, export_native, import_native, new_part, ok, post_extrude

SQUARE_20 = (-10, -10, 10, 10)


def block(part_id: str, x0=0.0, y0=0.0, x1=100.0, y1=50.0, height=20.0) -> str:
    """A block standing on XY; its id is its Body's."""
    sketch = chain_sketch(part_id, [(x0, y0), (x1, y0), (x1, y1), (x0, y1)], closed=True)
    return ok(post_extrude(part_id, sketch, end_distance=height))["id"]


def planes(part_id: str) -> list[dict]:
    return [f for f in ok(client.get(f"/document/parts/{part_id}/features"), 200) if f["type"] == "create_plane"]


def face_ref(body_id: str, index: int) -> dict:
    return {"face_ref": {"body_id": body_id, "shape_type": "face", "index": index}}


def offset_from(ref: dict, offset: float = 5.0, **more) -> dict:
    return {"plane_type": "offset_face", "face_refs": [ref], "offset": offset, **more}


def face_towards(part_id: str, body_id: str, normal: tuple) -> dict:
    """The face of a Body that looks along `normal`."""
    shape = bodies(part_id)[body_id]
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_FACE, found)
    for index in range(found.Size()):
        at = _resolve_planar_face({body_id: shape}, SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=index))
        if at.normal == pytest.approx(normal, abs=1e-9):
            return face_ref(body_id, index)
    raise AssertionError(f"no face along {normal}")


def corners(plane: dict) -> list[tuple]:
    """The corners of the plane as it is drawn, in the part's frame."""
    x0, y0, x1, y1 = plane["extent"]
    return [
        tuple(o + u * x + v * y for o, x, y in zip(plane["origin"], plane["x_axis"], plane["y_axis"])) for u, v in ((x0, y0), (x1, y0), (x1, y1), (x0, y1))
    ]


def box(plane: dict) -> tuple:
    """The least and greatest corner of the drawn plane, in the part's frame."""
    points = corners(plane)
    return tuple(min(p[i] for p in points) for i in range(3)), tuple(max(p[i] for p in points) for i in range(3))


def assert_box(plane: dict, low: tuple, high: tuple) -> None:
    got_low, got_high = box(plane)
    assert got_low == pytest.approx(low, abs=1e-4) and got_high == pytest.approx(high, abs=1e-4)


# --- Which size


def test_a_plane_off_a_face_covers_it():
    part_id = new_part()
    body_id = block(part_id, 30, 40, 130, 90)
    plane = ok(post(part_id, offset_from(face_towards(part_id, body_id, (0, 0, 1)))))
    assert_box(plane, (20, 30, 25), (140, 100, 25))  # 10 % of the longer side, 100, all round


def test_a_face_whose_origin_is_its_corner():
    part_id = new_part()
    body_id = block(part_id)
    away = chain_sketch(part_id, [(50, -10), (110, -10), (110, 60), (50, 60)], closed=True)
    ok(post_extrude(part_id, away, extrude_type="cut", end_distance=20, target_body_ids=[body_id]))
    # What is left is 0-50 by 0-50, and its plane still starts from the middle of the whole block: (50, 25).
    plane = ok(post(part_id, offset_from(face_towards(part_id, body_id, (0, 0, 1)))))
    assert plane["origin"] == pytest.approx((50, 25, 25))
    assert_box(plane, (-5, -5, 25), (55, 55, 25))


def test_a_sloping_face_is_measured_along_the_plane():
    part_id = new_part()
    # A wedge seen from the front (XZ, whose x runs backwards): its slope is 50 long, and the wedge is 200 deep.
    sketch = chain_sketch(part_id, [(0, 0), (40, 0), (0, 30)], plane="XZ", closed=True)
    body_id = ok(post_extrude(part_id, sketch, end_distance=200))["id"]
    plane = ok(post(part_id, offset_from(face_towards(part_id, body_id, (-0.6, 0, 0.8)))))
    assert abs(plane["normal"][0]) == pytest.approx(0.6)
    x0, y0, x1, y1 = plane["extent"]
    assert sorted((x1 - x0, y1 - y0)) == pytest.approx([50 + 40, 200 + 40], abs=1e-4)


def test_a_midplane_covers_both_faces():
    part_id = new_part()
    low, high = block(part_id, 0, 0, 100, 50, 20), block(part_id, 300, 0, 320, 80, 60)
    refs = [face_towards(part_id, low, (0, 0, 1)), face_towards(part_id, high, (0, 0, 1))]
    plane = ok(post(part_id, {"plane_type": "midplane", "face_refs": refs}))
    assert_box(plane, (-32, -32, 40), (352, 112, 40))


def test_through_a_vertex_covers_the_face_and_the_vertex():
    part_id = new_part()
    body_id = block(part_id, 0, 0, 100, 50, 20)
    far = block(part_id, 200, 0, 210, 10, 70)
    vertices = [ok(post(part_id, {
        "plane_type": "parallel_to_face_through_vertex", "face_refs": [face_towards(part_id, body_id, (0, 0, 1))],
        "vertex_ref": {"body_id": far, "shape_type": "vertex", "index": index}})) for index in range(8)]
    # The vertex furthest from the face: (210, 10). Both x of the far block's top corners are among them.
    assert max(box(plane)[1][0] for plane in vertices) == pytest.approx(210 + 21, abs=1e-4)
    for plane in vertices:
        x = plane["extent"]
        assert box(plane)[0][0] in (pytest.approx(-20, abs=1e-4), pytest.approx(-21, abs=1e-4)), x


def test_from_a_made_plane_it_is_as_large_as_that_one():
    part_id = new_part()
    body_id = block(part_id)
    first = ok(post(part_id, offset_from(face_towards(part_id, body_id, (0, 0, 1)))))
    ok(patch(part_id, first, {"extent": [-7, -3, 90, 55]}), 200)
    second = ok(post(part_id, offset_from({"plane_feature_id": first["id"]}, 40)))
    assert second["extent"] == pytest.approx([-7, -3, 90, 55])


def test_between_a_face_and_a_made_plane_covers_both():
    part_id = new_part()
    body_id = block(part_id)
    first = ok(post(part_id, offset_from({"fixed_plane": "XY"}, 80, extent=[-200, -5, 10, 5])))
    refs = [face_towards(part_id, body_id, (0, 0, 1)), {"plane_feature_id": first["id"]}]
    assert_box(ok(post(part_id, {"plane_type": "midplane", "face_refs": refs})), (-200, -10, 50), (110, 60, 50))


@pytest.mark.parametrize(
    "plane, low, high",
    [("XY", (20, 30, 5), (140, 100, 5)), ("XZ", (20, 5, -10), (140, 5, 30)), ("YZ", (5, 35, -5), (5, 95, 25))],
)
def test_from_an_origin_plane_it_goes_round_the_part(plane, low, high):
    part_id = new_part()
    block(part_id, 30, 40, 130, 90, 20)
    made = ok(post(part_id, offset_from({"fixed_plane": plane})))
    # An origin plane's normal may point either way; only what lies in the plane is asked here.
    across = {"XY": 2, "XZ": 1, "YZ": 0}[plane]
    got = [tuple(v for i, v in enumerate(corner) if i != across) for corner in box(made)]
    wanted = [tuple(v for i, v in enumerate(corner) if i != across) for corner in (low, high)]
    assert got[0] == pytest.approx(wanted[0], abs=1e-4) and got[1] == pytest.approx(wanted[1], abs=1e-4)


def test_a_part_that_is_only_a_3d_sketch_is_measured_by_its_lines():
    part_id = new_part()
    frame = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 2000, 0, 0), point("c", 2000, 1000, 600), line("ab", "a", "b"), line("bc", "b", "c"))
    assert_box(ok(post(part_id, offset_from({"fixed_plane": "XY"}))), (-200, -200, 5), (2200, 1200, 5))
    # Square to a line: a quarter of the largest dimension, about the origin.
    assert ok(post(part_id, square_to_line(frame, "ab", "b")))["extent"] == pytest.approx([-250, -250, 250, 250])


def test_only_what_is_before_the_plane_counts():
    part_id = new_part()
    block(part_id, 0, 0, 100, 50)
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"})))
    before = plane["extent"]
    block(part_id, 0, 0, 1000, 1000)
    new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 9000, 0, 0), line("ab", "a", "b"))
    assert planes(part_id)[0]["extent"] == before  # and it does not follow the part
    assert ok(patch(part_id, plane, {"fit_extent": True}), 200)["extent"] == pytest.approx(before)


def test_a_sketch_on_a_face_is_measured_where_it_stands():
    part_id = new_part()
    body_id = block(part_id, 0, 0, 100, 50, 20)
    top = face_towards(part_id, body_id, (0, 0, 1))
    base = ok(post(part_id, offset_from(top, 480)))
    chain_sketch(part_id, [(0, 0), (10, 0)], plane=None, plane_feature_id=base["id"])  # 500 up
    made = ok(post(part_id, offset_from({"fixed_plane": "XZ"})))
    low, high = box(made)
    assert (low[2], high[2]) == pytest.approx((-50, 550), abs=1e-3)


@pytest.mark.parametrize("data", [offset_from({"fixed_plane": "XZ"}), {"plane_type": "midplane", "face_refs": [{"fixed_plane": "XY"}, {"fixed_plane": "XY"}]}])
def test_an_empty_part_gives_20_mm(data):
    assert ok(post(new_part(), data))["extent"] == pytest.approx(SQUARE_20)


def test_never_less_than_1_mm():
    part_id = new_part()
    tiny = new_sketch_3d(part_id, point("a", 0, 0, 0), point("b", 0.2, 0, 0), line("ab", "a", "b"))
    assert ok(post(part_id, square_to_line(tiny, "ab", "a")))["extent"] == pytest.approx([-0.5, -0.5, 0.5, 0.5])
    x0, y0, x1, y1 = ok(post(part_id, offset_from({"fixed_plane": "XY"})))["extent"]
    assert (x1 - x0, y1 - y0) == pytest.approx((1, 1))


def three_points(part_id: str, *places: tuple[float, float]) -> dict:
    sketch = chain_sketch(part_id, list(places))
    made = ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/points"), 200)
    ids = {(p["x"], p["y"]): p["id"] for p in made}
    refs = [{"sketch_point_ref": {"sketch_id": sketch["sketch_id"], "entity_type": "point", "entity_id": ids[at]}} for at in places]
    return {"plane_type": "three_points", "point_refs": refs}


def test_three_points_are_covered():
    part_id = new_part()
    assert_box(ok(post(part_id, three_points(part_id, (10, 0), (110, 0), (10, 40)))), (0, -10, 0), (120, 50, 0))


def test_three_points_close_together_on_a_large_part_get_the_square():
    part_id = new_part()
    block(part_id, 0, 0, 400, 50)
    plane = ok(post(part_id, three_points(part_id, (10, 0), (12, 0), (10, 4))))
    low, high = box(plane)
    assert (high[0] - low[0], high[1] - low[1]) == pytest.approx((100, 100), abs=1e-3)
    assert low[0] < 10 and low[1] < 0 and high[0] > 12 and high[1] > 4


def test_small_part_and_large_frame_each_get_their_own_size():
    small, large = new_part(), new_part()
    block(small, 0, 0, 10, 10, 10)
    block(large, 0, 0, 2000, 40, 40)
    assert_box(ok(post(small, offset_from({"fixed_plane": "XY"}))), (-1, -1, 5), (11, 11, 5))
    assert_box(ok(post(large, offset_from({"fixed_plane": "XY"}))), (-200, -200, 5), (2200, 240, 5))


# --- Kept


def test_it_is_the_same_after_save_and_open():
    part_id = new_part()
    block(part_id)
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"})))
    ok(patch(part_id, plane, {"extent": [-1.5, -2, 30, 40.25]}), 200)
    saved = export_native(part_id)
    import_native(saved)
    assert planes(part_id)[0]["extent"] == [-1.5, -2, 30, 40.25]


def stored_plane(saved: dict) -> dict:
    return next(f for part in saved["document"]["parts"] for f in part["features"] if f["type"] == "create_plane")


@pytest.mark.parametrize("old", [None, [1, 2, 3], [0, 0, 0, 0], "wide", [0, 0, "a", 5]])
def test_a_plane_from_an_older_file_gets_one_when_it_is_answered(old):
    part_id = new_part()
    body_id = block(part_id)
    ok(post(part_id, offset_from(face_towards(part_id, body_id, (0, 0, 1)))))
    ok(post(part_id, offset_from({"plane_feature_id": planes(part_id)[0]["id"]})))
    block(part_id, 0, 0, 900, 900)
    saved = export_native(part_id)
    wanted = [f["extent"] for f in planes(part_id)]
    for f in saved["document"]["parts"][0]["features"]:
        if f["type"] == "create_plane":
            del f["extent"]
            if old is not None:
                f["extent"] = old
    import_native(saved)
    part = get_part_or_404(part_id)
    assert [f.extent for f in part.features if f.type == "create_plane"] == [None, None]
    assert "extent" not in stored_plane(export_native(part_id))
    assert [f["extent"] for f in planes(part_id)] == wanted
    assert [list(f.extent) for f in part.features if f.type == "create_plane"] == wanted  # kept on the Feature


def test_an_update_of_the_offset_keeps_it():
    part_id = new_part()
    block(part_id)
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"}, extent=[0, 0, 7, 8])))
    assert plane["extent"] == [0, 0, 7, 8]
    moved = ok(patch(part_id, plane, {"offset": 30}), 200)
    assert moved["extent"] == [0, 0, 7, 8] and moved["origin"][2] == pytest.approx(30)
    both = ok(patch(part_id, plane, {"offset": 31, "extent": [0, 0, 9, 9]}), 200)
    assert both["extent"] == [0, 0, 9, 9] and both["offset"] == 31
    assert_box(ok(patch(part_id, plane, {"offset": 32, "fit_extent": True}), 200), (-10, -10, 32), (110, 60, 32))


def test_a_refused_update_changes_no_size():
    part_id = new_part()
    block(part_id)
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"}, extent=[0, 0, 7, 8])))
    lost = {"plane_feature_id": "gone"}
    assert patch(part_id, plane, {"face_refs": [lost], "extent": [0, 0, 9, 9]}).status_code >= 400
    assert planes(part_id)[0]["extent"] == [0, 0, 7, 8]


def test_a_plane_whose_reference_is_lost_can_be_sized():
    part_id = new_part()
    body_id = block(part_id)
    plane = ok(post(part_id, offset_from(face_towards(part_id, body_id, (0, 0, 1)))))
    stored = get_part_or_404(part_id).get_feature(plane["id"])
    stored.face_refs = [PlaneRef(face_ref=SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=99))]
    sized = ok(patch(part_id, plane, {"extent": [0, 0, 5, 6]}), 200)
    assert sized["extent"] == [0, 0, 5, 6] and sized["origin"] is None
    assert patch(part_id, plane, {"offset": 3}).status_code == 422
    # There is nothing to fit it to: said, and the size it has stays.
    assert patch(part_id, plane, {"fit_extent": True}).status_code == 422
    assert planes(part_id)[0]["extent"] == [0, 0, 5, 6]


@pytest.mark.parametrize("bad", ["[NaN, 0, 5, 5]", "[0, 0, Infinity, 5]", "[0, 0, 0.05, 5]", "[5, 0, 0, 5]", "[-1.7e308, 0, 1.7e308, 5]"])
def test_numbers_that_are_no_size_are_refused_in_words(bad):
    part_id = new_part()
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"})))
    where = f"/document/parts/{part_id}/create-plane-features"
    headers = {"content-type": "application/json"}
    changed = client.patch(f"{where}/{plane['id']}", content=f'{{"extent": {bad}}}', headers=headers)
    made = client.post(where, content=f'{{"plane_type": "offset_face", "face_refs": [{{"fixed_plane": "XY"}}], "offset": 1, "extent": {bad}}}', headers=headers)
    for answer in (changed, made):
        detail = refused(answer)
        assert detail["type"] == "invalid_plane_extent" and detail["message"].endswith(".")
    assert planes(part_id)[0]["extent"] == plane["extent"] and len(planes(part_id)) == 1


def test_the_least_side_and_both_at_once():
    part_id = new_part()
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"})))
    ok(patch(part_id, plane, {"extent": [10.2, 0, 10.3, plane_extent.LEAST_SIDE]}), 200)
    assert refused(patch(part_id, plane, {"extent": [0, 0, 5, 5], "fit_extent": True}))["type"] == "invalid_plane_extent"


# --- No body is rebuilt


def test_a_resize_keeps_the_cached_bodies():
    part_id = new_part()
    block(part_id)
    plane = ok(post(part_id, offset_from({"fixed_plane": "XY"}, 60)))
    ok(post_extrude(part_id, chain_sketch(part_id, [(0, 0), (9, 0), (9, 9), (0, 9)], plane=None, closed=True, plane_feature_id=plane["id"])))
    before = bodies(part_id)
    snapshots = list(body_cache.chain_for(part_id).snapshots)
    ok(patch(part_id, plane, {"extent": [0, 0, 500, 500]}), 200)
    ok(patch(part_id, plane, {"fit_extent": True}), 200)
    after = bodies(part_id)
    assert after.keys() == before.keys() and all(after[body_id] is before[body_id] for body_id in before)
    assert all(now is then for now, then in zip(body_cache.chain_for(part_id).snapshots, snapshots, strict=True))
    ok(patch(part_id, plane, {"offset": 61}), 200)  # and a real change does rebuild
    assert any(bodies(part_id)[body_id] is not before[body_id] for body_id in before)


def test_the_server_says_it_can():
    assert "plane.extent" in client.get("/health").json()["api_features"]
