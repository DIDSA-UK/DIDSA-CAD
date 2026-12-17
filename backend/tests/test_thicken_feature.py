"""Integration tests for `ThickenFeature` over the real HTTP API - mirrors
`test_planar_surface_feature.py`'s own shape and helper conventions (copy-
pasted, not shared via conftest, same as every other test_stage*.py file).
Needs a real pythonocc-core environment (not available in this repo's own
dev sandbox - see `app.document.thicken`'s own module docstring).

A `ThickenFeature` resolves eagerly at create/update time (same "always
raise, never return None" contract `LoftFeature` follows) - there is no
lazy-tolerant path to test the way `SurfaceFeature` itself has."""

import math

from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


# --- Helpers -----------------------------------------------------------------


def _create_part(name: str = "Part 1") -> dict:
    response = client.post("/document/parts", json={"name": name})
    assert response.status_code == 201
    return response.json()


def _create_sketch_feature(part_id: str, plane: str = "XY") -> dict:
    response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": plane})
    assert response.status_code == 201
    return response.json()


def _add_point(sketch_id: str, x: float, y: float) -> dict:
    response = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y})
    assert response.status_code == 201
    return response.json()


def _add_line(sketch_id: str, start_point_id: str, end_point_id: str) -> dict:
    response = client.post(
        f"/sketch/sketches/{sketch_id}/lines",
        json={"start_point_id": start_point_id, "end_point_id": end_point_id},
    )
    assert response.status_code == 201
    return response.json()


def _add_square(sketch_id: str, x0: float, y0: float, size: float) -> None:
    corners = [
        _add_point(sketch_id, x, y)
        for x, y in [(x0, y0), (x0 + size, y0), (x0 + size, y0 + size), (x0, y0 + size)]
    ]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _add_line(sketch_id, a["id"], b["id"])


def _create_square_sketch_feature(part_id: str, *, x0=0.0, y0=0.0, size=10.0, plane="XY") -> dict:
    feature = _create_sketch_feature(part_id, plane)
    _add_square(feature["sketch_id"], x0, y0, size)
    return feature


def _create_planar_surface(part_id: str, sketch_feature_id: str) -> dict:
    response = client.post(
        f"/document/parts/{part_id}/planar-surface-features",
        json={"sketch_feature_id": sketch_feature_id},
    )
    assert response.status_code == 201
    return response.json()


def _create_thicken(part_id: str, surface_feature_id: str, thickness: float):
    return client.post(
        f"/document/parts/{part_id}/thicken-features",
        json={"surface_feature_id": surface_feature_id, "thickness": thickness},
    )


def _get_bodies(part_id: str) -> list[dict]:
    response = client.get(f"/document/parts/{part_id}/mesh")
    assert response.status_code == 200
    return response.json()


def _body(bodies: list[dict], body_id: str) -> dict:
    return next(b for b in bodies if b["body_id"] == body_id)


# --- Creation validation -------------------------------------------------------


def test_create_thicken_on_a_planar_surface_succeeds():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])

    response = _create_thicken(part["id"], surface["id"], 2.0)

    assert response.status_code == 201
    body = response.json()
    assert body["type"] == "thicken"
    assert body["produces"] == "body"
    assert body["surface_feature_id"] == surface["id"]
    assert body["thickness"] == 2.0


def test_create_thicken_with_negative_thickness_succeeds():
    """Sign is meaningful (which side of the shell material is added to) -
    not rejected the way zero is."""
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])

    response = _create_thicken(part["id"], surface["id"], -2.0)

    assert response.status_code == 201
    assert response.json()["thickness"] == -2.0


def test_create_thicken_with_zero_thickness_is_rejected():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])

    response = _create_thicken(part["id"], surface["id"], 0.0)

    assert response.status_code == 400


def test_create_thicken_with_invalid_surface_feature_id_is_rejected():
    part = _create_part()

    response = _create_thicken(part["id"], "not-a-real-feature-id", 2.0)

    assert response.status_code == 400


def test_create_thicken_referencing_a_non_surface_feature_is_rejected():
    """`surface_feature_id` must produce a Surface - a SketchFeature (which
    produces `Produces.SKETCH`) is a real Feature id but the wrong kind."""
    part = _create_part()
    sketch = _create_sketch_feature(part["id"])

    response = _create_thicken(part["id"], sketch["id"], 2.0)

    assert response.status_code == 400


def test_create_thicken_referencing_a_deleted_surface_feature_is_rejected():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])
    delete_response = client.delete(f"/document/parts/{part['id']}/features/{surface['id']}/cascade")
    assert delete_response.status_code == 200

    response = _create_thicken(part["id"], surface["id"], 2.0)

    assert response.status_code == 400


# --- Geometry --------------------------------------------------------------


def test_thicken_produces_a_solid_body_in_the_mesh_response():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])
    thicken = _create_thicken(part["id"], surface["id"], 2.0).json()

    bodies = _get_bodies(part["id"])
    thicken_body = _body(bodies, thicken["id"])
    assert thicken_body["is_surface"] is False


# --- Update ------------------------------------------------------------------


def test_update_thicken_feature_thickness():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])
    thicken = _create_thicken(part["id"], surface["id"], 2.0).json()

    response = client.patch(
        f"/document/parts/{part['id']}/thicken-features/{thicken['id']}",
        json={"thickness": 3.5},
    )

    assert response.status_code == 200
    assert response.json()["thickness"] == 3.5


def test_update_thicken_feature_with_zero_thickness_is_rejected():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])
    thicken = _create_thicken(part["id"], surface["id"], 2.0).json()

    response = client.patch(
        f"/document/parts/{part['id']}/thicken-features/{thicken['id']}",
        json={"thickness": 0.0},
    )

    assert response.status_code == 400


# --- native_format round-trip -------------------------------------------------


def test_thicken_feature_round_trips_through_native_export_import():
    from app.document.store import get_document, replace_document
    from app.sketch.store import all_sketches, replace_all_sketches

    saved_document = get_document()
    saved_sketches = dict(all_sketches())
    try:
        part = _create_part()
        sketch = _create_square_sketch_feature(part["id"])
        surface = _create_planar_surface(part["id"], sketch["id"])
        thicken = _create_thicken(part["id"], surface["id"], 2.0).json()

        exported = client.get("/document/export/native")
        assert exported.status_code == 200

        imported = client.post("/document/import/native", json=exported.json())
        assert imported.status_code == 200

        features = client.get(f"/document/parts/{part['id']}/features").json()
        round_tripped = next(f for f in features if f["type"] == "thicken")
        assert round_tripped["surface_feature_id"] == thicken["surface_feature_id"]
        assert round_tripped["thickness"] == thicken["thickness"]
    finally:
        replace_document(saved_document)
        replace_all_sketches(saved_sketches)


# --- Cascade delete ------------------------------------------------------------


def test_deleting_the_backing_surface_feature_cascade_deletes_the_thicken_feature():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])
    thicken = _create_thicken(part["id"], surface["id"], 2.0).json()

    response = client.delete(f"/document/parts/{part['id']}/features/{surface['id']}/cascade")

    assert response.status_code == 200
    assert set(response.json()["deleted_feature_ids"]) == {surface["id"], thicken["id"]}


# --- self_intersecting warning (bug-report 2026-12-16, W3) ------------------------


def _arc_and_kinked_polyline_ruled_surface(part_id: str) -> dict:
    """The owner's shape, rebuilt: a ruled surface between a quarter arc (XY) and a
    kinked open polyline of four lines (XZ). Thickened by 1 mm it overlaps itself:
    `BRepCheck_Analyzer` passes it, `BRepAlgoAPI_Check(shape, False, True)` does not."""
    arc_sketch = _create_sketch_feature(part_id, "XY")
    centre = _add_point(arc_sketch["sketch_id"], 0.0, 0.0)
    start = _add_point(arc_sketch["sketch_id"], 5.0, 0.0)
    response = client.post(
        f"/sketch/sketches/{arc_sketch['sketch_id']}/arcs",
        json={"center_point_id": centre["id"], "start_point_id": start["id"], "end_angle": math.pi / 2},
    )
    assert response.status_code == 201
    line_sketch = _create_sketch_feature(part_id, "XZ")
    points = [_add_point(line_sketch["sketch_id"], x, y) for x, y in [(0, 10), (5, 10), (5, 15), (0, 15), (-3, 12)]]
    for a, b in zip(points, points[1:]):
        _add_line(line_sketch["sketch_id"], a["id"], b["id"])
    response = client.post(
        f"/document/parts/{part_id}/ruled-surface-features",
        json={"sections": [{"sketch_feature_id": arc_sketch["id"]}, {"sketch_feature_id": line_sketch["id"]}]},
    )
    assert response.status_code == 201, response.json()
    return response.json()


def _feature_from_list(part_id: str, feature_id: str) -> dict:
    response = client.get(f"/document/parts/{part_id}/features")
    assert response.status_code == 200
    return next(f for f in response.json() if f["id"] == feature_id)


def test_thicken_of_a_ruled_arc_and_kinked_polyline_warns_self_intersecting_but_still_builds():
    part = _create_part()
    surface = _arc_and_kinked_polyline_ruled_surface(part["id"])

    response = _create_thicken(part["id"], surface["id"], 1.0)

    assert response.status_code == 201, response.json()
    created = response.json()
    assert len(created["warnings"]) == 1 and created["warnings"][0].startswith("self_intersecting")
    # The feature is kept: it still produces a solid Body.
    assert _body(_get_bodies(part["id"]), created["id"])["is_surface"] is False
    # A plain re-read (served from the warnings cache) carries the same warning.
    assert _feature_from_list(part["id"], created["id"])["warnings"] == created["warnings"]
    # And so does an edit that keeps the overlap.
    patched = client.patch(
        f"/document/parts/{part['id']}/thicken-features/{created['id']}", json={"thickness": 1.1}
    )
    assert patched.status_code == 200
    assert patched.json()["warnings"][0].startswith("self_intersecting")


def test_clean_thicken_has_no_warnings():
    part = _create_part()
    sketch = _create_square_sketch_feature(part["id"])
    surface = _create_planar_surface(part["id"], sketch["id"])

    created = _create_thicken(part["id"], surface["id"], 2.0).json()

    assert created["warnings"] == []
    assert _feature_from_list(part["id"], created["id"])["warnings"] == []


def test_self_intersection_check_is_skipped_above_the_face_cap(monkeypatch):
    from app.document import thicken

    monkeypatch.setattr(thicken, "SELF_INTERSECTION_CHECK_MAX_FACES", 1)
    part = _create_part()
    surface = _arc_and_kinked_polyline_ruled_surface(part["id"])

    created = _create_thicken(part["id"], surface["id"], 1.0).json()

    assert created["warnings"] == []


def test_self_intersecting_warning_is_replaced_when_the_thicken_is_edited_to_a_clean_surface():
    """No stale cache entry: a PATCH to a clean surface clears the warning on the
    response and on a later list read."""
    part = _create_part()
    bad = _arc_and_kinked_polyline_ruled_surface(part["id"])
    created = _create_thicken(part["id"], bad["id"], 1.0).json()
    assert created["warnings"]
    clean = _create_planar_surface(part["id"], _create_square_sketch_feature(part["id"])["id"])

    patched = client.patch(
        f"/document/parts/{part['id']}/thicken-features/{created['id']}",
        json={"surface_feature_id": clean["id"]},
    )

    assert patched.status_code == 200, patched.json()
    assert patched.json()["warnings"] == []
    assert _feature_from_list(part["id"], created["id"])["warnings"] == []


def test_self_intersection_check_does_not_run_in_a_validation_compute(monkeypatch):
    """A rollback preview / validation compute (`excluded_feature_ids` non-empty)
    would drop the answer, so it must not pay for it."""
    from app.document import thicken

    calls = []
    real = thicken.BRepAlgoAPI_Check
    monkeypatch.setattr(thicken, "BRepAlgoAPI_Check", lambda *a: calls.append(a) or real(*a))
    part = _create_part()
    surface = _arc_and_kinked_polyline_ruled_surface(part["id"])
    feature = _create_thicken(part["id"], surface["id"], 1.0).json()
    assert len(calls) == 1  # one real rebuild; the create's validation compute ran none

    from app.document.router import get_part_or_404

    live_part = get_part_or_404(part["id"])
    thicken.resolve_thicken(live_part, live_part.get_feature(feature["id"]))
    assert len(calls) == 1
