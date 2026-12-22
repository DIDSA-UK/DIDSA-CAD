"""VR/XR recon follow-up (`docs/vr-recon-2026-09-24.md` SS2 point 2, sized in
`docs/vr-recon-2-2026-09-24.md` SS3 point 3): `GET /parts/{part_id}/
assembly-mesh.glb` - the node-instanced binary glTF sibling to `GET /parts/
{part_id}/assembly-mesh`, for a non-Flutter Quest client. Mirrors
`test_assembly_mesh.py`'s own fixtures/composed-payload convention; parses
the raw glb chunks directly (same technique `test_mesh_export.py`'s own
`_parse_glb` uses) since the response isn't JSON.

Needs a real pythonocc-core/py_slvs environment, same caveat as
`test_assembly_mesh.py`."""

import json
import math
import struct

from fastapi.testclient import TestClient

from app.document.assembly_solver import _axis_angle_from_quaternion
from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _create_part(name: str = "Part") -> dict:
    response = client.post("/document/parts", json={"name": name})
    assert response.status_code == 201
    return response.json()


def _add_point(sketch_id: str, x: float, y: float) -> dict:
    response = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": x, "y": y})
    assert response.status_code == 201
    return response.json()


def _add_line(sketch_id: str, start_point_id: str, end_point_id: str) -> None:
    response = client.post(
        f"/sketch/sketches/{sketch_id}/lines",
        json={"start_point_id": start_point_id, "end_point_id": end_point_id},
    )
    assert response.status_code == 201


def _make_box_part(name: str, *, size: float = 10.0) -> dict:
    part = _create_part(name)
    sketch_response = client.post(f"/document/parts/{part['id']}/features/sketch", json={"plane": "XY"})
    assert sketch_response.status_code == 201
    sketch_id = sketch_response.json()["sketch_id"]
    corners = [_add_point(sketch_id, x, y) for x, y in [(0, 0), (size, 0), (size, size), (0, size)]]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _add_line(sketch_id, a["id"], b["id"])
    extrude_response = client.post(
        f"/document/parts/{part['id']}/extrude-features",
        json={
            "sketch_feature_id": sketch_response.json()["id"],
            "extrude_type": "boss",
            "start_distance": 0.0,
            "end_distance": 10.0,
            "target_body_ids": [],
        },
    )
    assert extrude_response.status_code == 201
    return part


def _export_part(part_id: str) -> dict:
    response = client.get("/document/export/native", params={"part_id": part_id})
    assert response.status_code == 200
    return response.json()


def _place_occurrence(
    root: dict,
    child: dict,
    *,
    occurrence_id: str,
    translation: list[float],
    rotation_axis: list[float] | None = None,
    rotation_angle_degrees: float = 0.0,
    hidden: bool = False,
    color: str | None = None,
) -> None:
    root_export = _export_part(root["id"])
    child_export = _export_part(child["id"])
    root_part_dict = root_export["document"]["parts"][0]
    root_part_dict["occurrences"] = [
        {
            "id": occurrence_id,
            "external_ref": f"parts/{child['id']}.didsa",
            "resolved_part_id": child["id"],
            "name_override": None,
            "transform": {
                "translation": translation,
                "rotation_axis": rotation_axis or [0.0, 0.0, 1.0],
                "rotation_angle_degrees": rotation_angle_degrees,
            },
            "suppressed": False,
            "hidden": hidden,
            "color": color,
        }
    ]
    root_part_dict["mates"] = []
    composed_payload = {
        "schema_version": root_export["schema_version"],
        "document": {
            "id": "composed-doc",
            "root_part_id": root["id"],
            "parts": [root_part_dict, child_export["document"]["parts"][0]],
        },
        "sketches": [*root_export["sketches"], *child_export["sketches"]],
    }
    response = client.post("/document/import/native", json=composed_payload)
    assert response.status_code == 200


def _fetch_assembly_glb(part_id: str, **params) -> bytes:
    response = client.get(f"/document/parts/{part_id}/assembly-mesh.glb", params=params)
    assert response.status_code == 200
    assert response.headers["content-type"] == "model/gltf-binary"
    return response.content


def _parse_glb(data: bytes) -> tuple[dict, bytes]:
    magic, version, total_length = struct.unpack_from("<4sII", data, 0)
    assert magic == b"glTF"
    assert version == 2
    assert total_length == len(data)

    json_len, json_type = struct.unpack_from("<II", data, 12)
    json_bytes = data[20 : 20 + json_len]
    assert json_type == 0x4E4F534A

    bin_offset = 20 + json_len
    bin_len, bin_type = struct.unpack_from("<II", data, bin_offset)
    bin_bytes = data[bin_offset + 8 : bin_offset + 8 + bin_len]
    assert bin_type == 0x004E4942

    return json.loads(json_bytes), bin_bytes


def test_assembly_mesh_glb_for_a_plain_part_is_one_node_one_mesh():
    part = _make_box_part("Solo Part")

    data = _fetch_assembly_glb(part["id"])
    gltf, _bin_bytes = _parse_glb(data)

    assert len(gltf["nodes"]) == 1
    assert len(gltf["meshes"]) == 1
    assert gltf["nodes"][0]["translation"] == [0.0, 0.0, 0.0]


def test_assembly_mesh_glb_node_count_equals_instance_count_and_mesh_count_equals_unique_parts():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0])

    data = _fetch_assembly_glb(mount["id"])
    gltf, _bin_bytes = _parse_glb(data)

    # Root's own content + the one placed bolt occurrence.
    assert len(gltf["nodes"]) == 2
    # Two unique Parts' worth of geometry.
    assert len(gltf["meshes"]) == 2


def test_assembly_mesh_glb_deduplicates_mesh_data_across_multiple_occurrences_of_one_part():
    plate = _make_box_part("Plate", size=30.0)
    washer = _make_box_part("Washer", size=1.0)

    plate_export = _export_part(plate["id"])
    washer_export = _export_part(washer["id"])
    plate_part_dict = plate_export["document"]["parts"][0]
    plate_part_dict["occurrences"] = [
        {
            "id": f"occ-washer-{i}",
            "external_ref": "parts/washer.didsa",
            "resolved_part_id": washer["id"],
            "name_override": None,
            "transform": {
                "translation": [float(i) * 5.0, 0.0, 0.0],
                "rotation_axis": [0.0, 0.0, 1.0],
                "rotation_angle_degrees": 0.0,
            },
            "suppressed": False,
            "hidden": False,
        }
        for i in range(3)
    ]
    plate_part_dict["mates"] = []
    composed_payload = {
        "schema_version": plate_export["schema_version"],
        "document": {
            "id": "composed-doc-2",
            "root_part_id": plate["id"],
            "parts": [plate_part_dict, washer_export["document"]["parts"][0]],
        },
        "sketches": [*plate_export["sketches"], *washer_export["sketches"]],
    }
    assert client.post("/document/import/native", json=composed_payload).status_code == 200

    data = _fetch_assembly_glb(plate["id"])
    gltf, _bin_bytes = _parse_glb(data)

    # Root's own content + three washer occurrences = 4 nodes.
    assert len(gltf["nodes"]) == 4
    # Two unique Parts (plate, washer) -> two mesh entries, even though the
    # washer is placed three times - the whole point of node instancing.
    assert len(gltf["meshes"]) == 2
    washer_mesh_indices = {node["mesh"] for node in gltf["nodes"][1:]}
    assert len(washer_mesh_indices) == 1


def test_assembly_mesh_glb_transforms_round_trip_through_the_node_quaternion():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(
        mount,
        bolt,
        occurrence_id="occ-bolt-1",
        translation=[15.0, 3.0, 10.0],
        rotation_axis=[0.0, 0.0, 1.0],
        rotation_angle_degrees=90.0,
    )

    data = _fetch_assembly_glb(mount["id"])
    gltf, _bin_bytes = _parse_glb(data)

    bolt_node = next(n for n in gltf["nodes"] if n["translation"] == [15.0, 3.0, 10.0])
    qx, qy, qz, qw = bolt_node["rotation"]
    axis, angle_degrees = _axis_angle_from_quaternion((qw, qx, qy, qz))

    assert math.isclose(angle_degrees, 90.0, abs_tol=1e-4)
    assert math.isclose(axis[0], 0.0, abs_tol=1e-4)
    assert math.isclose(axis[1], 0.0, abs_tol=1e-4)
    assert math.isclose(axis[2], 1.0, abs_tol=1e-4)


def test_assembly_mesh_glb_omits_hidden_instances_by_default():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0], hidden=True)

    default_data = _fetch_assembly_glb(mount["id"])
    default_gltf, _ = _parse_glb(default_data)
    assert len(default_gltf["nodes"]) == 1

    included_data = _fetch_assembly_glb(mount["id"], include_hidden="true")
    included_gltf, _ = _parse_glb(included_data)
    assert len(included_gltf["nodes"]) == 2


def test_assembly_mesh_glb_uses_one_material_per_distinct_instance_colour():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0], color="#ff0000")

    data = _fetch_assembly_glb(mount["id"])
    gltf, _bin_bytes = _parse_glb(data)

    assert len(gltf["materials"]) == 1
    assert gltf["materials"][0]["pbrMetallicRoughness"]["baseColorFactor"] == [1.0, 0.0, 0.0, 1.0]


def test_assembly_mesh_glb_respects_the_coarse_tier():
    part = _make_box_part("Solo Part")

    full_gltf, full_bin = _parse_glb(_fetch_assembly_glb(part["id"], tier="full"))
    coarse_gltf, coarse_bin = _parse_glb(_fetch_assembly_glb(part["id"], tier="coarse"))

    assert len(full_gltf["nodes"]) == 1
    assert len(coarse_gltf["nodes"]) == 1


def test_assembly_mesh_glb_node_extras_name_the_real_occurrence():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0])

    data = _fetch_assembly_glb(mount["id"])
    gltf, _bin_bytes = _parse_glb(data)

    root_node = next(n for n in gltf["nodes"] if n["translation"] == [0.0, 0.0, 0.0])
    bolt_node = next(n for n in gltf["nodes"] if n["translation"] == [15.0, 0.0, 10.0])

    # Root's own content: a real owner (itself) but no Occurrence placed it.
    # `name` (live sessions, LS-12): the display name an observer shows; the root's own content is the root Part's name.
    assert root_node["extras"] == {"owner_part_id": mount["id"], "occurrence_id": "", "instance_path": "", "name": "Mount"}
    # The placed bolt: owned by the mount, naming the real Occurrence id -
    # exactly what POST /parts/{mount_id}/mates would need to reference it.
    # `instance_path` (the Appearance tool / scenes): the full occurrence path from the root.
    assert bolt_node["extras"] == {
        "owner_part_id": mount["id"], "occurrence_id": "occ-bolt-1", "instance_path": "occ-bolt-1", "name": "Bolt"
    }


def test_assembly_mesh_glb_primitive_extras_carry_face_and_body_ids():
    part = _make_box_part("Solo Part")

    data = _fetch_assembly_glb(part["id"])
    gltf, _bin_bytes = _parse_glb(data)

    extras = gltf["meshes"][0]["primitives"][0]["extras"]
    triangle_count = gltf["accessors"][0]["count"] // 3
    assert len(extras["face_ids"]) == triangle_count
    assert len(extras["body_ids"]) == triangle_count
    # A plain box Body has 6 faces, dense 0-based.
    assert set(extras["face_ids"]) == {0, 1, 2, 3, 4, 5}
    assert len(set(extras["body_ids"])) == 1  # one Body behind this Part


def test_assembly_mesh_glb_respects_the_quality_param():
    part = _make_box_part("Solo Part")

    fine_gltf, fine_bin = _parse_glb(_fetch_assembly_glb(part["id"], quality=1.0))
    coarse_gltf, coarse_bin = _parse_glb(_fetch_assembly_glb(part["id"], quality=0.0))

    fine_position_accessor = fine_gltf["accessors"][0]
    coarse_position_accessor = coarse_gltf["accessors"][0]
    assert fine_position_accessor["count"] >= coarse_position_accessor["count"]


def test_assembly_mesh_glb_geometry_less_root_is_a_meshless_node_not_a_placeholder_cube():
    """Bug fix: an assembly root with no Features of its own used to get the
    10x10x10 placeholder cube as its own mesh (shown at the origin in VR).
    It is now a mesh-less transform node, and no zero-count accessor is
    emitted (glTF forbids one)."""
    root = _create_part("Empty Assembly")
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(root, bolt, occurrence_id="occ-bolt-1", translation=[5.0, 0.0, 0.0])

    gltf, _bin_bytes = _parse_glb(_fetch_assembly_glb(root["id"]))

    # Two nodes (root + bolt), but only the bolt has a mesh.
    assert len(gltf["nodes"]) == 2
    assert sum(1 for n in gltf["nodes"] if "mesh" in n) == 1
    assert len(gltf["meshes"]) == 1
    assert all(accessor["count"] > 0 for accessor in gltf["accessors"])
    # The mesh-less root node still carries its Mate/Measure identity extras.
    root_node = next(n for n in gltf["nodes"] if "mesh" not in n)
    # The root instance is stamped with its own Part id as owner (see get_assembly_mesh_glb).
    assert root_node["extras"]["owner_part_id"] == root["id"]
    assert root_node["extras"]["occurrence_id"] == ""


def test_assembly_mesh_glb_primitive_extras_carry_edge_vertex_and_face_boundary_topology():
    part = _make_box_part("Solo Part")

    gltf, _bin_bytes = _parse_glb(_fetch_assembly_glb(part["id"]))

    extras = gltf["meshes"][0]["primitives"][0]["extras"]
    body_id = extras["body_ids"][0]
    topo = extras["topology"][body_id]
    assert sorted(e["i"] for e in topo["edges"]) == list(range(12))  # a box has 12 edges, named by SubShapeRef index
    assert all(len(e["s"]) % 6 == 0 and len(e["s"]) >= 6 for e in topo["edges"])  # flat start/end point pairs
    assert sorted(v["i"] for v in topo["vertices"]) == list(range(8))
    assert all(len(v["p"]) == 3 for v in topo["vertices"])
    assert len(topo["face_edges"]) == 6  # indexed by the same face id face_ids carries
    assert all(len(f) == 4 for f in topo["face_edges"])
    assert all(0 <= edge < 12 for f in topo["face_edges"] for edge in f)
    # What a mate can use: a box is all straight edges and planar faces.
    assert {e["k"] for e in topo["edges"]} == {"line"}
    assert topo["face_kinds"] == ["plane"] * 6


def test_assembly_mesh_glb_topology_can_be_left_out():
    part = _make_box_part("Solo Part")

    with_topology = _fetch_assembly_glb(part["id"])
    response = client.get(f"/document/parts/{part['id']}/assembly-mesh.glb", params={"topology": "false"})
    assert response.status_code == 200
    gltf, _bin_bytes = _parse_glb(response.content)

    extras = gltf["meshes"][0]["primitives"][0]["extras"]
    assert "topology" not in extras
    assert "face_ids" in extras  # face picking is untouched
    assert len(response.content) < len(with_topology)


# --- hidden_feature_ids / rollback_excluded_feature_ids (VR design table's build tree) ---------


def _add_boss_box(part_id: str, *, x: float, size: float = 10.0) -> str:
    """Adds one more sketch + new-body Boss to `part_id` (a square of `size` at `x` on XY, 10 tall) and returns the
    Extrude feature's id - a second, independent Body when the Part already has one."""
    sketch_response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XY"})
    assert sketch_response.status_code == 201
    sketch_id = sketch_response.json()["sketch_id"]
    corners = [_add_point(sketch_id, cx, cy) for cx, cy in [(x, 0), (x + size, 0), (x + size, size), (x, size)]]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _add_line(sketch_id, a["id"], b["id"])
    extrude_response = client.post(
        f"/document/parts/{part_id}/extrude-features",
        json={
            "sketch_feature_id": sketch_response.json()["id"],
            "extrude_type": "boss",
            "start_distance": 0.0,
            "end_distance": 10.0,
        },
    )
    assert extrude_response.status_code == 201
    return extrude_response.json()["id"]


def _first_extrude_id(part_id: str) -> str:
    features = client.get(f"/document/parts/{part_id}/features").json()
    return next(f["id"] for f in features if f["type"] == "extrude")


def _triangle_count(gltf: dict) -> int:
    return sum(accessor["count"] for accessor in gltf["accessors"][:1]) // 3 if gltf["meshes"] else 0


def _body_id_set(gltf: dict) -> set:
    if not gltf["meshes"]:
        return set()
    return set(gltf["meshes"][0]["primitives"][0]["extras"]["body_ids"])


def test_assembly_mesh_glb_hidden_and_rollback_default_to_no_change():
    part = _make_box_part("Two Bodies")
    _add_boss_box(part["id"], x=30.0)
    plain = _fetch_assembly_glb(part["id"])
    explicit = _fetch_assembly_glb(part["id"], hidden_feature_ids=[], rollback_excluded_feature_ids=[])
    assert plain == explicit


def test_assembly_mesh_glb_hidden_feature_leaves_its_body_out_of_the_mesh():
    part = _make_box_part("Two Bodies")
    first = _first_extrude_id(part["id"])
    second = _add_boss_box(part["id"], x=30.0)

    full, _ = _parse_glb(_fetch_assembly_glb(part["id"]))
    hidden_first, _ = _parse_glb(_fetch_assembly_glb(part["id"], hidden_feature_ids=[first]))

    assert len(_body_id_set(full)) == 2
    assert _body_id_set(hidden_first) == {second}
    assert _triangle_count(hidden_first) * 2 == _triangle_count(full)  # two identical boxes
    # face / body ids stay dense and consistent with the triangles that remain
    extras = hidden_first["meshes"][0]["primitives"][0]["extras"]
    assert len(extras["face_ids"]) == _triangle_count(hidden_first) == len(extras["body_ids"])


def test_assembly_mesh_glb_hiding_everything_gives_a_meshless_node():
    part = _make_box_part("Solo Part")
    gltf, _ = _parse_glb(_fetch_assembly_glb(part["id"], hidden_feature_ids=[_first_extrude_id(part["id"])]))
    assert len(gltf["nodes"]) == 1
    assert "mesh" not in gltf["nodes"][0]
    assert gltf["meshes"] == []


def test_assembly_mesh_glb_rollback_skips_the_named_feature_and_keeps_the_rest():
    part = _make_box_part("Two Bodies")
    first = _first_extrude_id(part["id"])
    second = _add_boss_box(part["id"], x=30.0)

    rolled, _ = _parse_glb(_fetch_assembly_glb(part["id"], rollback_excluded_feature_ids=[second]))

    assert _body_id_set(rolled) == {first}


def test_assembly_mesh_glb_hidden_and_rollback_work_with_the_coarse_tier():
    part = _make_box_part("Two Bodies")
    first = _first_extrude_id(part["id"])
    _add_boss_box(part["id"], x=30.0)
    response = client.get(
        f"/document/parts/{part['id']}/assembly-mesh.glb",
        params={"tier": "coarse", "hidden_feature_ids": [first]},
    )
    assert response.status_code == 200
    gltf, _ = _parse_glb(response.content)
    # Plain extrudes have no coarse stand-in at all, so the coarse mesh is empty either way: the params must not break it.
    assert isinstance(gltf["nodes"], list)


def test_assembly_mesh_glb_hidden_and_rollback_apply_to_the_requested_part_only_not_placed_children():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0])
    bolt_extrude = _first_extrude_id(bolt["id"])
    mount_extrude = _first_extrude_id(mount["id"])

    # The bolt's own feature id named while requesting the mount: the child is not the open part, so nothing changes.
    unaffected, _ = _parse_glb(_fetch_assembly_glb(mount["id"], hidden_feature_ids=[bolt_extrude], rollback_excluded_feature_ids=[bolt_extrude]))
    plain, _ = _parse_glb(_fetch_assembly_glb(mount["id"]))
    assert len(unaffected["meshes"]) == len(plain["meshes"]) == 2

    # Hiding the mount's own feature empties the mount only; the bolt keeps its mesh.
    only_bolt, _ = _parse_glb(_fetch_assembly_glb(mount["id"], hidden_feature_ids=[mount_extrude]))
    assert len(only_bolt["nodes"]) == 2
    assert sum(1 for n in only_bolt["nodes"] if "mesh" in n) == 1


# --- include_hidden_bodies (VR: what a file saved hidden can still be shown, or found) ----------


def _hide(part_id: str, *feature_ids: str, hidden: bool = True) -> None:
    response = client.patch(f"/document/parts/{part_id}/visibility", json={"feature_ids": list(feature_ids), "hidden": hidden})
    assert response.status_code == 200


def test_assembly_mesh_glb_include_hidden_bodies_keeps_them_and_names_them():
    part = _make_box_part("Two Bodies")
    first = _first_extrude_id(part["id"])
    second = _add_boss_box(part["id"], x=30.0)
    everything = _fetch_assembly_glb(part["id"])
    assert _fetch_assembly_glb(part["id"], include_hidden_bodies="true") == everything  # nothing hidden: nothing added
    _hide(part["id"], first)

    left_out, _ = _parse_glb(_fetch_assembly_glb(part["id"]))
    assert _body_id_set(left_out) == {second}
    assert "hidden_body_ids" not in left_out["meshes"][0]["primitives"][0]["extras"]

    kept, _ = _parse_glb(_fetch_assembly_glb(part["id"], include_hidden_bodies="true"))
    assert _body_id_set(kept) == {first, second}
    extras = kept["meshes"][0]["primitives"][0]["extras"]
    assert extras["hidden_body_ids"] == [first]
    assert set(extras["topology"]) == {first, second}

    # the query's own hidden set is named too, and a rolled-back Feature is simply not there
    both, _ = _parse_glb(_fetch_assembly_glb(part["id"], include_hidden_bodies="true", hidden_feature_ids=[second]))
    assert set(both["meshes"][0]["primitives"][0]["extras"]["hidden_body_ids"]) == {first, second}
    rolled, _ = _parse_glb(
        _fetch_assembly_glb(part["id"], include_hidden_bodies="true", rollback_excluded_feature_ids=[second])
    )
    assert _body_id_set(rolled) == {first}

    # reading it changed nothing
    again, _ = _parse_glb(_fetch_assembly_glb(part["id"]))
    assert _body_id_set(again) == {second}


def test_assembly_mesh_glb_include_hidden_bodies_covers_placed_parts_and_all_hidden():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0])
    bolt_extrude = _first_extrude_id(bolt["id"])
    _hide(bolt["id"], bolt_extrude)

    gltf, _ = _parse_glb(_fetch_assembly_glb(mount["id"], include_hidden_bodies="true"))
    node = next(n for n in gltf["nodes"] if n["extras"]["occurrence_id"] == "occ-bolt-1")
    assert gltf["meshes"][node["mesh"]]["primitives"][0]["extras"]["hidden_body_ids"] == [bolt_extrude]
    assert "hidden" not in node["extras"]  # the component is not hidden, its Body is


def test_assembly_mesh_glb_a_hidden_instance_says_so():
    mount = _make_box_part("Mount", size=20.0)
    bolt = _make_box_part("Bolt", size=2.0)
    _place_occurrence(mount, bolt, occurrence_id="occ-bolt-1", translation=[15.0, 0.0, 10.0], hidden=True)
    gltf, _ = _parse_glb(_fetch_assembly_glb(mount["id"], include_hidden="true"))
    assert {n["extras"]["occurrence_id"]: n["extras"].get("hidden") for n in gltf["nodes"]} == {"": None, "occ-bolt-1": True}
