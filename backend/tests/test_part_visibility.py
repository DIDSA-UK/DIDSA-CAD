"""Hide / Show as saved Part state (`docs/touch-viewport-ux-plan.md` section 6.1, phase T0):
`PATCH /document/parts/{id}/visibility`, the mesh routes honouring the stored set, the native round trip and the
legacy top-level `hidden_feature_ids` key."""

import copy
import json

from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _create_part() -> dict:
    response = client.post("/document/parts", json={"name": "Visibility"})
    assert response.status_code == 201
    return response.json()


def _sketch(part_id: str, plane: str = "XY") -> dict:
    response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": plane})
    assert response.status_code == 201
    return response.json()


def _square(sketch_id: str) -> None:
    corners = [
        client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y}).json()
        for x, y in [(0.0, 0.0), (10.0, 0.0), (10.0, 10.0), (0.0, 10.0)]
    ]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        response = client.post(
            f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": a["id"], "end_point_id": b["id"]}
        )
        assert response.status_code == 201


def _extrude(part_id: str, sketch_feature_id: str) -> dict:
    response = client.post(
        f"/document/parts/{part_id}/extrude-features",
        json={
            "sketch_feature_id": sketch_feature_id,
            "extrude_type": "boss",
            "start_distance": 0.0,
            "end_distance": 10.0,
            "target_body_ids": [],
        },
    )
    assert response.status_code == 201
    return response.json()


def _midplane(part_id: str, body_id: str) -> dict:
    for i in range(6):
        for j in range(6):
            if i == j:
                continue
            response = client.post(
                f"/document/parts/{part_id}/create-plane-features",
                json={
                    "plane_type": "midplane",
                    "face_refs": [
                        {"face_ref": {"body_id": body_id, "shape_type": "face", "index": i}},
                        {"face_ref": {"body_id": body_id, "shape_type": "face", "index": j}},
                    ],
                },
            )
            if response.status_code == 201:
                return response.json()
    raise AssertionError("a box has parallel faces")


def _scene() -> dict:
    """One Part: sketch 1 -> extrude (a body) -> a midplane -> sketch 2 (on nothing else)."""
    part = _create_part()
    sketch_1 = _sketch(part["id"])
    _square(sketch_1["sketch_id"])
    extrude = _extrude(part["id"], sketch_1["id"])
    body_id = client.get(f"/document/parts/{part['id']}/mesh").json()[0]["body_id"]
    plane = _midplane(part["id"], body_id)
    sketch_2 = _sketch(part["id"], "YZ")
    return {
        "part_id": part["id"],
        "sketch_1": sketch_1["id"],
        "sketch_2": sketch_2["id"],
        "extrude": extrude["id"],
        "plane": plane["id"],
    }


def _patch(part_id: str, **body):
    return client.patch(f"/document/parts/{part_id}/visibility", json=body)


def test_new_part_has_nothing_hidden():
    part = _create_part()
    response = client.get(f"/document/parts/{part['id']}").json()
    assert response["hidden_feature_ids"] == []
    assert response["hidden_body_ids"] == []
    assert response["hidden_origin_items"] == []


def test_hide_and_show_explicit_feature_ids():
    s = _scene()
    response = _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_1"], s["extrude"]])
    assert response.status_code == 200
    assert response.json() == {
        "hidden_feature_ids": sorted([s["sketch_1"], s["extrude"]]),
        "hidden_body_ids": [],
        "hidden_origin_items": [],
    }
    # PartResponse carries the same state.
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"] == sorted(
        [s["sketch_1"], s["extrude"]]
    )
    shown = _patch(s["part_id"], hidden=False, feature_ids=[s["sketch_1"]]).json()
    assert shown["hidden_feature_ids"] == [s["extrude"]]


def test_categories_resolve_from_produces_at_call_time():
    s = _scene()
    assert _patch(s["part_id"], hidden=True, categories=["sketch"]).json()["hidden_feature_ids"] == sorted(
        [s["sketch_1"], s["sketch_2"]]
    )
    assert _patch(s["part_id"], hidden=True, categories=["plane"]).json()["hidden_feature_ids"] == sorted(
        [s["sketch_1"], s["sketch_2"], s["plane"]]
    )
    assert _patch(s["part_id"], hidden=True, categories=["body"]).json()["hidden_feature_ids"] == sorted(
        [s["sketch_1"], s["sketch_2"], s["plane"], s["extrude"]]
    )
    shown = _patch(s["part_id"], hidden=False, categories=["sketch", "plane", "body"]).json()
    assert shown["hidden_feature_ids"] == []
    # A feature made after a batch hide is visible (the batch only covers what existed).
    _patch(s["part_id"], hidden=True, categories=["sketch"])
    sketch_3 = _sketch(s["part_id"], "XZ")
    assert sketch_3["id"] not in client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"]


def test_the_three_planes_as_origin_items():
    s = _scene()
    response = _patch(s["part_id"], hidden=True, origin_item_ids=["XY", "XZ", "YZ"])
    assert response.json() == {"hidden_feature_ids": [], "hidden_body_ids": [], "hidden_origin_items": ["XY", "XZ", "YZ"]}
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_origin_items"] == ["XY", "XZ", "YZ"]
    assert _patch(s["part_id"], hidden=False, origin_item_ids=["XY", "XZ", "YZ"]).json()["hidden_origin_items"] == []


def test_the_removed_plane_fields_are_not_targets_and_not_answered():
    # O5a's cleanup (`docs/origin-scope.md` 4.2): `reference_planes` and `reference_plane_ids` were transition fields; a body that names one is a 422
    # that says what replaced it (alone or next to a real target) and the answers no longer carry `hidden_reference_planes` / `reference_planes_hidden`.
    s = _scene()
    assert _patch(s["part_id"], hidden=True, reference_planes=True).status_code == 422
    assert _patch(s["part_id"], hidden=True, reference_plane_ids=["XZ"]).status_code == 422
    stale = _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_1"]], reference_planes=True)
    assert stale.status_code == 422 and "origin_item_ids" in stale.text
    # a field that says nothing (what a build before the cleanup sent on every request) is tolerated
    tolerated = _patch(s["part_id"], hidden=False, feature_ids=[s["sketch_1"]], reference_planes=False, reference_plane_ids=[])
    assert tolerated.status_code == 200, tolerated.text
    part = client.get(f"/document/parts/{s['part_id']}").json()
    assert part["hidden_origin_items"] == []
    assert "hidden_reference_planes" not in part and "reference_planes_hidden" not in part
    answer = _patch(s["part_id"], hidden=True, origin_item_ids=["XZ"]).json()
    assert "hidden_reference_planes" not in answer and "reference_planes_hidden" not in answer


def test_invalid_requests_are_422_and_change_nothing():
    s = _scene()
    assert _patch(s["part_id"], hidden=True).status_code == 422
    unknown = _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_1"], "no-such-feature"])
    assert unknown.status_code == 422
    assert _patch(s["part_id"], hidden=True, categories=["nonsense"]).status_code == 422
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"] == []
    assert client.patch("/document/parts/no-such-part/visibility", json={"hidden": True, "origin_item_ids": ["XY"]}).status_code == 404


def test_deleting_a_feature_drops_it_from_the_hidden_set():
    s = _scene()
    _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_2"], s["sketch_1"]])
    assert client.delete(f"/document/parts/{s['part_id']}/features/{s['sketch_2']}").status_code == 204
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"] == [s["sketch_1"]]
    cascade = client.delete(f"/document/parts/{s['part_id']}/features/{s['sketch_1']}/cascade")
    assert cascade.status_code in (200, 204)
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"] == []


def test_mesh_flags_bodies_hidden_by_the_stored_set_and_unions_the_query_parameter():
    s = _scene()
    before = client.get(f"/document/parts/{s['part_id']}/mesh").json()
    assert [b["hidden"] for b in before] == [False]
    _patch(s["part_id"], hidden=True, categories=["body"])
    stored = client.get(f"/document/parts/{s['part_id']}/mesh").json()
    assert [b["hidden"] for b in stored] == [True]  # still returned, flagged
    _patch(s["part_id"], hidden=False, categories=["body"])
    query = client.get(f"/document/parts/{s['part_id']}/mesh", params={"hidden_feature_ids": [s["extrude"]]}).json()
    assert [b["hidden"] for b in query] == [True]


def test_assembly_mesh_reports_the_stored_set():
    s = _scene()
    _patch(s["part_id"], hidden=True, categories=["body"])
    response = client.get(f"/document/parts/{s['part_id']}/assembly-mesh")
    assert response.status_code == 200
    geometry = next(g for g in response.json()["geometry"] if g["part_id"] == s["part_id"])
    assert [b["hidden"] for b in geometry["bodies"]] == [True]


def test_native_round_trip_keeps_both_fields_and_writes_the_legacy_top_level_key():
    s = _scene()
    _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_1"]], origin_item_ids=["XY", "XZ", "YZ"])
    exported = client.get("/document/export/native", params={"part_id": s["part_id"]}).json()
    part_data = exported["document"]["parts"][0]
    assert part_data["hidden_feature_ids"] == [s["sketch_1"]]
    assert part_data["hidden_origin_items"] == ["XY", "XZ", "YZ"]
    assert "reference_planes_hidden" not in part_data  # version 2 writes the Origin items only
    assert exported["hidden_feature_ids"] == [s["sketch_1"]]  # legacy key: the root Part's set

    assert client.post("/document/import/native", json=exported).status_code == 200
    part = client.get(f"/document/parts/{s['part_id']}").json()
    assert part["hidden_feature_ids"] == [s["sketch_1"]]
    assert part["hidden_origin_items"] == ["XY", "XZ", "YZ"]


def test_a_part_with_nothing_hidden_exports_no_visibility_keys():
    s = _scene()
    exported = client.get("/document/export/native", params={"part_id": s["part_id"]}).json()
    assert "hidden_feature_ids" not in exported
    assert "hidden_feature_ids" not in exported["document"]["parts"][0]
    assert "hidden_origin_items" not in exported["document"]["parts"][0]


def test_a_file_with_only_the_legacy_key_moves_it_into_the_root_part():
    s = _scene()
    exported = client.get("/document/export/native", params={"part_id": s["part_id"]}).json()
    legacy = copy.deepcopy(exported)
    legacy["hidden_feature_ids"] = [s["sketch_2"], "stale-id"]
    assert client.post("/document/import/native", json=legacy).status_code == 200
    part = client.get(f"/document/parts/{s['part_id']}").json()
    assert part["hidden_feature_ids"] == [s["sketch_2"]]  # a stale id is dropped
    assert part["hidden_origin_items"] == []


def test_per_part_state_wins_over_the_legacy_key():
    s = _scene()
    _patch(s["part_id"], hidden=True, feature_ids=[s["sketch_1"]])
    exported = client.get("/document/export/native", params={"part_id": s["part_id"]}).json()
    exported["hidden_feature_ids"] = [s["sketch_2"]]
    assert client.post("/document/import/native", json=exported).status_code == 200
    assert client.get(f"/document/parts/{s['part_id']}").json()["hidden_feature_ids"] == [s["sketch_1"]]


# Per-plane hiding (`docs/flutter-testing-feedback-2026-11-05-plan.md` item 4). These use a bare Part, no geometry.


def _planes(part_id: str) -> dict:
    hidden = client.get(f"/document/parts/{part_id}").json()["hidden_origin_items"]
    ids = [item for item in hidden if item in ("XY", "XZ", "YZ")]
    return {"ids": ids, "all": len(ids) == 3}


def test_a_single_reference_plane_can_be_hidden_and_shown():
    part_id = _create_part()["id"]
    response = _patch(part_id, hidden=True, origin_item_ids=["XZ"])
    assert response.status_code == 200
    assert response.json()["hidden_origin_items"] == ["XZ"]
    assert _planes(part_id) == {"ids": ["XZ"], "all": False}
    _patch(part_id, hidden=True, origin_item_ids=["YZ", "XZ"])
    assert _planes(part_id) == {"ids": ["XZ", "YZ"], "all": False}
    _patch(part_id, hidden=True, origin_item_ids=["XY"])
    assert _planes(part_id) == {"ids": ["XY", "XZ", "YZ"], "all": True}
    _patch(part_id, hidden=False, origin_item_ids=["XZ"])
    assert _planes(part_id) == {"ids": ["XY", "YZ"], "all": False}


def test_an_unknown_origin_item_id_is_422_and_an_item_alone_is_a_valid_target():
    part_id = _create_part()["id"]
    assert _patch(part_id, hidden=True, origin_item_ids=["AB"]).status_code == 422
    assert _patch(part_id, hidden=True).status_code == 422
    assert _planes(part_id) == {"ids": [], "all": False}
    assert _patch(part_id, hidden=True, origin_item_ids=["origin"]).json()["hidden_origin_items"] == ["origin"]


def test_native_round_trip_keeps_a_single_hidden_plane():
    part_id = _create_part()["id"]
    _patch(part_id, hidden=True, origin_item_ids=["XZ"])
    exported = client.get("/document/export/native", params={"part_id": part_id}).json()
    part_data = exported["document"]["parts"][0]
    assert part_data["hidden_origin_items"] == ["XZ"]
    assert "hidden_reference_planes" not in part_data and "reference_planes_hidden" not in part_data
    assert client.post("/document/import/native", json=exported).status_code == 200
    assert _planes(part_id) == {"ids": ["XZ"], "all": False}


def test_an_unknown_origin_item_in_a_file_is_dropped():
    # Version 2 (`docs/origin-scope.md` section 4.4): `hidden_origin_items` only; the old plane keys and bool are not read (no
    # migration, so the test of the old bool's fallback was deleted with it).
    part_id = _create_part()["id"]
    exported = client.get("/document/export/native", params={"part_id": part_id}).json()
    data = copy.deepcopy(exported)
    data["document"]["parts"][0]["hidden_origin_items"] = ["YZ", "bogus", "x"]
    data["document"]["parts"][0]["reference_planes_hidden"] = True
    assert client.post("/document/import/native", json=data).status_code == 200
    assert _planes(part_id) == {"ids": ["YZ"], "all": False}
    assert client.get(f"/document/parts/{part_id}").json()["hidden_origin_items"] == ["x", "YZ"]


# One Body of a Feature that made several (bug report 2026-12-29, brief A). `<extrude>#0`, `#1`, `#2`, left to right.


def _rectangle(sketch_id: str, x: float, width: float = 10.0) -> None:
    corners = [
        client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": px, "y": py}).json()["id"]
        for px, py in [(x, 0.0), (x + width, 0.0), (x + width, 10.0), (x, 10.0)]
    ]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        assert client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": a, "end_point_id": b}).status_code == 201


def _several(count: int = 2) -> tuple[str, str, list[str]]:
    """A Part whose one Extrude makes `count` separate Bodies: the ids of the Part, the Extrude and the Bodies."""
    part_id = _create_part()["id"]
    sketch = _sketch(part_id)
    for i in range(count):
        _rectangle(sketch["sketch_id"], 20.0 * i)
    extrude = _extrude(part_id, sketch["id"])["id"]
    bodies = list(_hidden_in_mesh(part_id))
    assert bodies == [f"{extrude}#{i}" for i in range(count)]
    return part_id, extrude, bodies


def _hidden_in_mesh(part_id: str, **params) -> dict[str, bool]:
    response = client.get(f"/document/parts/{part_id}/mesh", params=params)
    assert response.status_code == 200, response.text
    return {b["body_id"]: b["hidden"] for b in response.json()}


def _state(part_id: str) -> tuple[list[str], list[str]]:
    part = client.get(f"/document/parts/{part_id}").json()
    return part["hidden_feature_ids"], part["hidden_body_ids"]


def _glb_extras(part_id: str, **params) -> dict:
    data = client.get(f"/document/parts/{part_id}/assembly-mesh.glb", params=params).content
    gltf = json.loads(data[20 : 20 + int.from_bytes(data[12:16], "little")])
    return gltf["meshes"][0]["primitives"][0]["extras"]


def test_one_of_two_bodies_is_hidden_in_every_mesh():
    part_id, extrude, (a, b) = _several()
    response = _patch(part_id, hidden=True, body_ids=[a])
    assert response.status_code == 200
    assert response.json() == {"hidden_feature_ids": [], "hidden_body_ids": [a], "hidden_origin_items": []}
    assert _state(part_id) == ([], [a])
    assert _hidden_in_mesh(part_id) == {a: True, b: False}
    assert set(_hidden_in_mesh(part_id, tier="coarse").items()) <= {(a, True), (b, False)}
    assert _hidden_in_mesh(part_id, hidden_feature_ids=[extrude]) == {a: True, b: True}
    geometry = client.get(f"/document/parts/{part_id}/assembly-mesh").json()["geometry"][0]
    assert {body["body_id"]: body["hidden"] for body in geometry["bodies"]} == {a: True, b: False}
    kept = _glb_extras(part_id, include_hidden_bodies="true")
    assert kept["hidden_body_ids"] == [a]
    left_out = _glb_extras(part_id)
    assert "hidden_body_ids" not in left_out and a in json.dumps(kept) and b in json.dumps(left_out) and a not in json.dumps(left_out)
    assert _patch(part_id, hidden=False, body_ids=[a]).json()["hidden_body_ids"] == []
    assert _hidden_in_mesh(part_id) == {a: False, b: False}


def test_showing_one_body_of_a_hidden_feature_leaves_the_others_hidden():
    part_id, extrude, (a, b, c) = _several(3)
    _patch(part_id, hidden=True, feature_ids=[extrude])
    _patch(part_id, hidden=True, body_ids=[a])  # it is hidden already
    assert _state(part_id) == ([extrude], [])
    _patch(part_id, hidden=False, body_ids=[b])
    assert _state(part_id) == ([], [a, c])
    assert _hidden_in_mesh(part_id) == {a: True, b: False, c: True}


def test_hiding_or_showing_the_feature_or_its_category_forgets_its_single_bodies():
    part_id, extrude, (a, b) = _several()
    for target in ({"feature_ids": [extrude]}, {"categories": ["body"]}):
        for hidden, expected in ((True, [extrude]), (False, [])):
            _patch(part_id, hidden=False, feature_ids=[extrude])
            _patch(part_id, hidden=True, body_ids=[a])
            assert _state(part_id) == ([], [a])
            _patch(part_id, hidden=hidden, **target)
            assert _state(part_id) == (expected, [])


def test_the_last_body_hidden_makes_it_the_hidden_feature():
    part_id, extrude, (a, b) = _several()
    _patch(part_id, hidden=True, body_ids=[a])
    assert _patch(part_id, hidden=True, body_ids=[b]).json()["hidden_feature_ids"] == [extrude]
    assert _state(part_id) == ([extrude], [])
    _patch(part_id, hidden=False, feature_ids=[extrude])
    _patch(part_id, hidden=True, body_ids=[a, b])
    assert _state(part_id) == ([extrude], [])


def test_the_only_body_of_a_feature_is_the_feature():
    s = _scene()
    _patch(s["part_id"], hidden=True, body_ids=[s["extrude"]])
    assert _state(s["part_id"]) == ([s["extrude"]], [])
    _patch(s["part_id"], hidden=False, body_ids=[s["extrude"]])
    assert _state(s["part_id"]) == ([], [])


def test_a_body_that_no_longer_exists_hides_nothing_and_is_no_error():
    part_id, extrude, (a, b) = _several()
    for gone in (f"{extrude}#7", "no-such-feature#0", "no-such-feature"):
        for hidden in (True, False):
            assert _patch(part_id, hidden=hidden, body_ids=[gone]).status_code == 200
            assert _state(part_id) == ([], [])
    # Nor does it, for a Feature that is hidden, show the rest.
    _patch(part_id, hidden=True, feature_ids=[extrude])
    _patch(part_id, hidden=False, body_ids=[f"{extrude}#7"])
    assert _state(part_id) == ([extrude], [])


def test_an_unknown_feature_beside_a_body_changes_nothing():
    part_id, _, (a, _b) = _several()
    assert _patch(part_id, hidden=True, body_ids=[a], feature_ids=["nope"]).status_code == 422
    assert _state(part_id) == ([], [])


def test_deleting_the_feature_forgets_its_hidden_bodies():
    for cascade in ("", "/cascade"):
        part_id, extrude, (a, _) = _several()
        _patch(part_id, hidden=True, body_ids=[a])
        assert client.delete(f"/document/parts/{part_id}/features/{extrude}{cascade}").status_code in (200, 204)
        assert _state(part_id) == ([], [])


def test_the_bodies_are_those_of_the_mesh_the_client_shows():
    # A bridge joins the first two Bodies, so the second is only there with the bridge rolled back.
    part_id, extrude, (a, b, c) = _several(3)
    sketch = _sketch(part_id)
    _rectangle(sketch["sketch_id"], 5.0, 20.0)
    bridge = client.post(
        f"/document/parts/{part_id}/extrude-features",
        json={"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 10.0, "target_body_ids": [a, b]},
    ).json()["id"]
    assert b not in _hidden_in_mesh(part_id)
    _patch(part_id, hidden=True, feature_ids=[extrude])
    _patch(part_id, hidden=False, body_ids=[b], rollback_excluded_feature_ids=[bridge])
    assert _state(part_id) == ([], [a, c])
    assert _hidden_in_mesh(part_id, rollback_excluded_feature_ids=[bridge]) == {a: True, b: False, c: True}


def test_native_round_trip_keeps_the_hidden_bodies_and_an_old_file_opens():
    part_id, extrude, (a, b) = _several()
    _patch(part_id, hidden=True, body_ids=[b])
    exported = client.get("/document/export/native", params={"part_id": part_id}).json()
    assert exported["document"]["parts"][0]["hidden_body_ids"] == [b]
    assert "hidden_feature_ids" not in exported and "hidden_body_ids" not in exported  # the top-level copy names Features only
    assert client.post("/document/import/native", json=exported).status_code == 200
    assert _state(part_id) == ([], [b])
    assert _hidden_in_mesh(part_id) == {a: False, b: True}
    old = copy.deepcopy(exported)
    del old["document"]["parts"][0]["hidden_body_ids"]
    assert client.post("/document/import/native", json=old).status_code == 200
    assert _state(part_id) == ([], [])
    assert "hidden_body_ids" not in client.get("/document/export/native", params={"part_id": part_id}).json()["document"]["parts"][0]


def test_the_server_says_that_it_hides_single_bodies():
    assert "visibility.bodies" in client.get("/health").json()["api_features"]
