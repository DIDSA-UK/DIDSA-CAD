"""Assembly tree overhaul D3 (`docs/assembly-tree/spec.md` section 13, "A feature made while rolled back"; tree overhaul scope 14.2,
#17): `insert_before=<feature id>` on the routes that add a Feature, the coarse previews and the single delete.

The new feature is checked and built with the anchor and every later feature left out, stored just before the anchor, and the later
features rebuild after it (a lost reference is reported, not an error). Real OCCT geometry."""

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.GeomAbs import GeomAbs_Plane
from OCC.Core.TopAbs import TopAbs_FACE
from OCC.Core.TopExp import topexp
from OCC.Core.TopTools import TopTools_IndexedMapOfShape
from OCC.Core.TopoDS import topods

from app.document.router import compute_part_bodies, get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_lod_pattern_loft import _create_square_sketch_feature, _fixed_axis_direction, _pattern_payload

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _json(response, status=None):
    assert response.status_code < 300 if status is None else response.status_code == status, (response.status_code, response.text[:400])
    return response.json()


def _post(part_id, route, body, insert_before=None, status=None):
    params = {"insert_before": insert_before} if insert_before else None
    return _json(client.post(f"/document/parts/{part_id}/{route}", json=body, params=params), status)


def _order(part_id):
    return [f.id for f in get_part_or_404(part_id).features]


def _box(size=10.0, height=10.0, x0=0.0):
    part_id = _json(client.post("/document/parts", json={"name": "P"}))["id"]
    sketch = _create_square_sketch_feature(part_id, x0=x0, size=size)
    extrude = _post(part_id, "extrude-features", {"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": height, "target_body_ids": []})
    return part_id, sketch["id"], extrude["id"]


def _faces(part_id, body_id, excluded=frozenset()):
    shapes = TopTools_IndexedMapOfShape()
    topexp.MapShapes(compute_part_bodies(get_part_or_404(part_id), frozenset(excluded))[body_id], TopAbs_FACE, shapes)
    return [topods.Face(shapes.FindKey(i)) for i in range(1, shapes.Size() + 1)]


def _top_face_index(part_id, body_id, z, excluded=frozenset()):
    """The index of the planar face at height `z` facing up (the `topexp.MapShapes` order a SubShapeRef index uses)."""
    for index, face in enumerate(_faces(part_id, body_id, excluded)):
        surface = BRepAdaptor_Surface(face)
        if surface.GetType() == GeomAbs_Plane and abs(surface.Plane().Location().Z() - z) < 1e-6 and abs(abs(surface.Plane().Axis().Direction().Z()) - 1) < 1e-9:
            umin, umax, vmin, vmax = surface.FirstUParameter(), surface.LastUParameter(), surface.FirstVParameter(), surface.LastVParameter()
            if abs(surface.Value((umin + umax) / 2, (vmin + vmax) / 2).Z() - z) < 1e-6:
                return index
    raise AssertionError(f"no face at z={z}")


def _sketch_on_face(part_id, body_id, face_index, insert_before, size=4.0, x0=3.0):
    plane = _post(
        part_id,
        "create-plane-features",
        {"plane_type": "offset_face", "face_refs": [{"face_ref": {"body_id": body_id, "shape_type": "face", "index": face_index}}], "offset": 0.0},
        insert_before,
    )
    sketch = _post(part_id, "features/sketch", {"plane_feature_id": plane["id"]}, insert_before)
    corners = [
        _json(client.post(f"/sketch/sketches/{sketch['sketch_id']}/points", json={"x": x, "y": y}))
        for x, y in [(x0, x0), (x0 + size, x0), (x0 + size, x0 + size), (x0, x0 + size)]
    ]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _json(client.post(f"/sketch/sketches/{sketch['sketch_id']}/lines", json={"start_point_id": a["id"], "end_point_id": b["id"]}))
    return plane["id"], sketch["id"]


def test_an_extrude_on_a_face_inserted_before_the_fillet_that_rounds_it():
    part_id, sketch_id, box_id = _box()
    fillet = _post(part_id, "fillet-features", {"edge_refs": [{"body_id": box_id, "shape_type": "edge", "index": 0}], "radius": 2.0})
    # The top face as it is before the fillet: the index the user picked with the fillet rolled back.
    top = _top_face_index(part_id, box_id, 10.0, excluded={fillet["id"]})
    plane_id, face_sketch_id = _sketch_on_face(part_id, box_id, top, fillet["id"])
    boss = _post(
        part_id,
        "extrude-features",
        {"sketch_feature_id": face_sketch_id, "extrude_type": "boss", "start_distance": 0.0, "end_distance": 5.0, "target_body_ids": [box_id]},
        fillet["id"],
    )
    # Stored just before the fillet, in the order they were made.
    assert _order(part_id) == [sketch_id, box_id, plane_id, face_sketch_id, boss["id"], fillet["id"]]
    # Built against the unrounded box: the plane sits on its top face.
    plane = next(f for f in _json(client.get(f"/document/parts/{part_id}/features")) if f["id"] == plane_id)
    assert abs(plane["origin"][2] - 10.0) < 1e-6
    # The later fillet rebuilds after it, or shows its lost reference: never an error.
    features = {f["id"]: f for f in _json(client.get(f"/document/parts/{part_id}/features"))}
    assert fillet["id"] in features
    meshes = _json(client.get(f"/document/parts/{part_id}/mesh"))
    assert meshes
    assert _top_face_index(part_id, box_id, 15.0) is not None  # the boss is in the rebuilt body


def test_a_sketch_on_a_face_inserted_before_the_feature_that_made_a_later_face():
    part_id, sketch_id, box_id = _box()
    # A later boss on top makes a new top face at z = 20 and changes the box body's faces.
    top_sketch = _create_square_sketch_feature(part_id, x0=2.0, size=6.0)
    later = _post(part_id, "extrude-features", {"sketch_feature_id": top_sketch["id"], "extrude_type": "boss", "start_distance": 10.0, "end_distance": 20.0, "target_body_ids": [box_id]})
    index = _top_face_index(part_id, box_id, 10.0, excluded={top_sketch["id"], later["id"]})
    plane_id, face_sketch_id = _sketch_on_face(part_id, box_id, index, top_sketch["id"])
    assert _order(part_id) == [sketch_id, box_id, plane_id, face_sketch_id, top_sketch["id"], later["id"]]
    features = {f["id"]: f for f in _json(client.get(f"/document/parts/{part_id}/features"))}
    assert abs(features[plane_id]["origin"][2] - 10.0) < 1e-6
    assert not features[later["id"]].get("has_lost_reference")


def test_a_coarse_preview_with_insert_before_sees_the_part_at_that_point():
    part_id, sketch_id, box_id = _box()
    second_sketch = _create_square_sketch_feature(part_id, x0=30.0, size=5.0)
    second = _post(part_id, "extrude-features", {"sketch_feature_id": second_sketch["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 5.0, "target_body_ids": []})
    order = _order(part_id)
    payload = _pattern_payload([second["id"]], _fixed_axis_direction("x"), 3, 20.0)
    assert len(_post(part_id, "pattern-features/coarse-preview", payload)) == 2  # at the end the second body exists
    # Before its sketch, the second body is not there yet: the same preview is refused, as a create there would be.
    response = client.post(f"/document/parts/{part_id}/pattern-features/coarse-preview", json=payload, params={"insert_before": second_sketch["id"]})
    assert response.status_code == 400 and "source_body_ids" in response.text, response.text
    first = _post(part_id, "pattern-features/coarse-preview", _pattern_payload([box_id], _fixed_axis_direction("y"), 3, 20.0), second_sketch["id"])
    assert len(first) == 2
    assert _order(part_id) == order  # nothing persisted, nothing moved


def test_an_unknown_insert_before_is_refused_and_changes_nothing():
    part_id, sketch_id, box_id = _box()
    order = _order(part_id)
    response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XZ"}, params={"insert_before": "nope"})
    assert response.status_code == 422 and response.json()["detail"]["type"] == "insert_before_not_found"
    assert _order(part_id) == order


def test_a_preview_made_at_the_bar_can_be_deleted_there():
    """A client previews a create by making it and deleting it again: the single delete takes `insert_before` too, so the feature just
    above the bar counts as the last one."""
    part_id, sketch_id, box_id = _box()
    made = _post(part_id, "features/sketch", {"plane": "XZ"}, box_id)
    assert _order(part_id) == [sketch_id, made["id"], box_id]
    assert client.delete(f"/document/parts/{part_id}/features/{made['id']}").status_code == 400  # not last without it
    assert client.delete(f"/document/parts/{part_id}/features/{made['id']}", params={"insert_before": box_id}).status_code == 204
    assert _order(part_id) == [sketch_id, box_id]


def test_a_failed_create_at_the_bar_leaves_the_features_as_they_were():
    part_id, sketch_id, box_id = _box()
    # An extrude of a sketch that comes after the anchor: not there at that point.
    late = _create_square_sketch_feature(part_id, x0=40.0, size=3.0)
    order = _order(part_id)
    response = client.post(
        f"/document/parts/{part_id}/extrude-features",
        json={"sketch_feature_id": late["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 2.0, "target_body_ids": []},
        params={"insert_before": late["id"]},
    )
    assert response.status_code == 400 and "sketch_feature_id" in response.text, response.text
    assert _order(part_id) == order


@pytest.mark.parametrize("route", ["bevel-pair-features/jobs", "planetary-gear-features/jobs"])
def test_the_background_job_routes_refuse_insert_before(route):
    part_id, sketch_id, box_id = _box()
    response = client.post(f"/document/parts/{part_id}/{route}", json={}, params={"insert_before": box_id})
    assert response.status_code == 422
    assert _order(part_id) == [sketch_id, box_id]


def test_the_delete_at_the_bar_refuses_a_feature_a_later_one_depends_on():
    """High review: with `insert_before`, only a feature nothing in the whole history depends on may go (the sketch under a later
    extrude may not)."""
    part_id, sketch_id, box_id = _box()
    order = _order(part_id)
    response = client.delete(f"/document/parts/{part_id}/features/{sketch_id}", params={"insert_before": box_id})
    assert response.status_code == 400, response.text
    assert _order(part_id) == order


def test_a_background_job_finishing_during_an_insert_lands_at_the_end():
    """High review, then the manager's finding 1: a job adds its feature from its own thread. While a request inserts at the bar, the
    job sees (and appends to) the whole history, and the splice keeps its feature at the end."""
    from app.document.feature_insert import append_feature, feature_insert_point
    from app.document.models import SketchFeature

    part_id, sketch_id, box_id = _box()
    part = get_part_or_404(part_id)
    with feature_insert_point(part, box_id) as stand_in:
        assert [f.id for f in stand_in.features] == [sketch_id]
        append_feature(part, SketchFeature(id="from-a-job", sketch_id="none"))
        stand_in.add_feature(SketchFeature(id="made-at-the-bar", sketch_id="none"))
        assert [f.id for f in part.features] == [sketch_id, box_id, "from-a-job"]  # the real Part is never cut
    assert _order(part_id) == [sketch_id, "made-at-the-bar", box_id, "from-a-job"]


def test_a_read_made_while_an_inserting_create_runs_sees_the_whole_history(monkeypatch):
    """Manager review, finding 1: the presenter's own GETs are not serialised with its edits. A save (`GET /export/native`) and a
    features listing made while a create at the bar is running read the whole history, not a history cut at the bar."""
    import threading

    from app.document import router as router_module

    part_id, sketch_id, box_id = _box()
    seen: dict = {}
    real_check = router_module._validate_sketch_feature_payload

    def read_meanwhile(*args, **kwargs):
        def read():
            reader = TestClient(app)
            reader.headers.update({"X-API-Key": TEST_API_KEY})
            exported = reader.get("/document/export/native").json()
            seen["export"] = [f["id"] for p in exported["document"]["parts"] if p["id"] == part_id for f in p["features"]]
            seen["listing"] = [f["id"] for f in reader.get(f"/document/parts/{part_id}/features").json()]

        thread = threading.Thread(target=read)  # another request, as a client's GET would be
        thread.start()
        thread.join(30)
        return real_check(*args, **kwargs)

    monkeypatch.setattr(router_module, "_validate_sketch_feature_payload", read_meanwhile)
    made = _post(part_id, "features/sketch", {"plane": "XZ"}, box_id)
    assert seen["export"] == [sketch_id, box_id] and seen["listing"] == [sketch_id, box_id]
    assert _order(part_id) == [sketch_id, made["id"], box_id]


def test_a_field_another_request_replaces_during_an_insert_is_kept(monkeypatch):
    """Medium review of the fix: the splice copies back only the fields the route itself replaced on the stand-in, not every field
    that differs from the real Part (which would put back what another request had just replaced)."""
    from app.document import router as router_module
    from app.document.store import get_part_or_404 as real_part

    part_id, sketch_id, box_id = _box()
    real = real_part(part_id)
    kept: list = []  # a new list (the check is by identity); a valid value, as the document outlives the test
    real_check = router_module._validate_sketch_feature_payload

    def replace_meanwhile(*args, **kwargs):
        real.appearance_overrides = kept  # as `appearance_routes` replaces the list, from another request
        return real_check(*args, **kwargs)

    monkeypatch.setattr(router_module, "_validate_sketch_feature_payload", replace_meanwhile)
    made = _post(part_id, "features/sketch", {"plane": "XZ"}, box_id)
    assert real.appearance_overrides is kept
    assert _order(part_id) == [sketch_id, made["id"], box_id]


def test_an_empty_insert_before_means_absent():
    """Manager review, item 6: `?insert_before=` is no parameter (as `""` is for a move's `folder_id`), not a 422."""
    part_id, sketch_id, box_id = _box()
    made = _json(client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XZ"}, params={"insert_before": ""}))
    assert _order(part_id) == [sketch_id, box_id, made["id"]]


def test_a_failed_create_at_the_bar_leaves_the_real_list_untouched_even_if_it_appended(monkeypatch):
    """A route that appends and then fails changes no feature list (the stand-in is dropped)."""
    from app.document import router as router_module

    part_id, sketch_id, box_id = _box()

    def fail(*args, **kwargs):
        raise RuntimeError("after the append")

    monkeypatch.setattr(router_module, "_feature_response", fail)
    with pytest.raises(RuntimeError):
        client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XZ"}, params={"insert_before": box_id})
    assert _order(part_id) == [sketch_id, box_id]
