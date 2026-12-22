"""A Mate may reference geometry inside a sub-assembly by the `/`-joined
Occurrence path the client reads off assembly-mesh instances
(`outer_occurrence_id/inner_occurrence_id`).

Bug report 2026-10-14: mating Table_Top to a face of Frame_A, which lives
inside the Frame sub-assembly, failed with `422 occurrence_not_found` because
only a bare top-level Occurrence id used to resolve. These tests check the
*constraint* is satisfied in world space (not one arbitrary numeric answer),
with the sub-assembly placed away from the origin and rotated so a
transform-composition mistake cannot pass by accident.
"""

import math
from dataclasses import replace

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from app.document.assembly import resolve_occurrence_target
from app.document.assembly_group import bounding_radius, component_radius, tolerance_radius
from app.document.assembly_solver import _place_in_world, _resolve_local_geometry, compute_part_bodies

from app.document.store import get_document
from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_assembly_solver import _export_part, _find_planar_face, _make_box_part

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

_TOL = 1e-4


def _occurrence(occ_id: str, part_id: str, translation, angle=0.0, fixed=False) -> dict:
    return {
        "id": occ_id,
        "external_ref": f"parts/{part_id}.didsa",
        "resolved_part_id": part_id,
        "name_override": None,
        "transform": {"translation": list(translation), "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": angle},
        "suppressed": False,
        "hidden": False,
        "fixed": fixed,
    }


def _build_scene() -> dict:
    """top -> outer (sub, rotated 90deg about Z, moved to (0, 50, 0)) -> inner (leaf box at (100, 0, 0));
    top -> mover (a second box, parked far away)."""
    leaf = _make_box_part("Leaf")
    sub = _make_box_part("Sub")
    mover = _make_box_part("Mover")
    top = _make_box_part("Top")
    exports = {name: _export_part(p["id"]) for name, p in {"leaf": leaf, "sub": sub, "mover": mover, "top": top}.items()}
    parts = {name: e["document"]["parts"][0] for name, e in exports.items()}
    # The sub-assembly is a pure assembly here: drop its own box so only `inner` is in it.
    parts["sub"]["features"] = []
    parts["sub"]["occurrences"] = [_occurrence("inner", leaf["id"], (100.0, 0.0, 0.0))]
    parts["top"]["features"] = []
    parts["top"]["occurrences"] = [
        _occurrence("outer", sub["id"], (0.0, 50.0, 0.0), angle=90.0),
        _occurrence("mover", mover["id"], (500.0, 500.0, 500.0)),
    ]
    parts["top"]["mates"] = []
    payload = {
        "schema_version": exports["top"]["schema_version"],
        "document": {"id": "nested-doc", "root_part_id": top["id"], "parts": list(parts.values())},
        "sketches": [s for e in exports.values() for s in e["sketches"]],
    }
    assert client.post("/document/import/native", json=payload).status_code == 200
    return {"top": top, "leaf": leaf, "mover": mover, "sub": sub}


def _mate_payload(scene: dict, first_occurrence: str, second_occurrence: str) -> dict:
    leaf_face = _find_planar_face(scene["leaf"]["id"], scene["leaf"]["body_id"], (0.0, 0.0, 1.0))
    mover_face = _find_planar_face(scene["mover"]["id"], scene["mover"]["body_id"], (0.0, 0.0, -1.0))
    refs = {
        "mover": {"occurrence_id": "mover", "subshape_ref": {"body_id": scene["mover"]["body_id"], "shape_type": "face", "index": mover_face}},
        "outer/inner": {"occurrence_id": "outer/inner", "subshape_ref": {"body_id": scene["leaf"]["body_id"], "shape_type": "face", "index": leaf_face}},
        "outer": {"occurrence_id": "outer", "subshape_ref": {"body_id": scene["leaf"]["body_id"], "shape_type": "face", "index": leaf_face}},
    }
    return {"type": "coincident", "references": [refs[first_occurrence], refs[second_occurrence]]}


def _world_plane(scene: dict, part_id: str, ref: dict):
    document = get_document()
    part = document.parts[part_id]
    from app.document.models import MateEntityRef
    from app.document.router import _mate_entity_ref_to_domain
    from app.document.schemas import MateEntityRefResponse

    domain: MateEntityRef = _mate_entity_ref_to_domain(MateEntityRefResponse(**ref))
    target, transform = resolve_occurrence_target(document, part, domain.occurrence_id)
    local = _resolve_local_geometry(target, compute_part_bodies(target), domain)
    return _place_in_world(local, transform) if transform is not None else local


def _assert_coincident_opposed(a, b):
    na, nb = a.plane.normal, b.plane.normal
    assert abs(sum(x * y for x, y in zip(na, nb)) + 1.0) < _TOL, (na, nb)
    delta = [p - q for p, q in zip(a.point, b.point)]
    assert abs(sum(d * n for d, n in zip(delta, nb))) < _TOL, delta


def test_resolve_occurrence_target_composes_a_nested_path():
    scene = _build_scene()
    document = get_document()
    top = document.parts[scene["top"]["id"]]
    leaf_part, transform = resolve_occurrence_target(document, top, "outer/inner")
    assert leaf_part.id == scene["leaf"]["id"]
    # inner (100, 0, 0) rotated 90deg about Z -> (0, 100, 0), then outer's (0, 50, 0).
    assert all(abs(a - b) < _TOL for a, b in zip(transform.translation, (0.0, 150.0, 0.0)))
    assert transform.rotation_angle_degrees == 90.0 or abs(transform.rotation_angle_degrees - 90.0) < _TOL


def test_mate_to_geometry_inside_a_sub_assembly_is_accepted_and_satisfied_after_solve():
    scene = _build_scene()
    top_id = scene["top"]["id"]
    payload = _mate_payload(scene, "mover", "outer/inner")
    response = client.post(f"/document/parts/{top_id}/mates", json=payload)
    assert response.status_code == 201, response.text

    solve = client.post(f"/document/parts/{top_id}/occurrences/mover/solve", json={})
    assert solve.status_code == 200, solve.text

    driven = _world_plane(scene, top_id, payload["references"][0])
    fixed = _world_plane(scene, top_id, payload["references"][1])
    _assert_coincident_opposed(driven, fixed)


def test_driving_the_sub_assembly_against_a_fixed_part_moves_the_nested_face():
    scene = _build_scene()
    top_id = scene["top"]["id"]
    # mover is the fixed peer (flag it fixed), outer/inner's face is the driven side.
    assert client.patch(f"/document/parts/{top_id}/occurrences/mover", json={"fixed": True}).status_code == 200
    payload = _mate_payload(scene, "outer/inner", "mover")
    response = client.post(f"/document/parts/{top_id}/mates", json=payload)
    assert response.status_code == 201, response.text

    solve = client.post(f"/document/parts/{top_id}/occurrences/outer/solve", json={})
    assert solve.status_code == 200, solve.text

    driven = _world_plane(scene, top_id, payload["references"][0])
    fixed = _world_plane(scene, top_id, payload["references"][1])
    _assert_coincident_opposed(driven, fixed)


def test_unknown_nested_segment_is_rejected():
    scene = _build_scene()
    payload = _mate_payload(scene, "mover", "outer/inner")
    payload["references"][1]["occurrence_id"] = "outer/does-not-exist"
    response = client.post(f"/document/parts/{scene['top']['id']}/mates", json=payload)
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "occurrence_not_found"


def test_two_references_inside_the_same_top_level_occurrence_are_rejected():
    scene = _build_scene()
    payload = _mate_payload(scene, "outer", "outer/inner")
    response = client.post(f"/document/parts/{scene['top']['id']}/mates", json=payload)
    assert response.status_code == 422


def test_deleting_the_top_level_occurrence_removes_mates_into_it():
    scene = _build_scene()
    top_id = scene["top"]["id"]
    assert client.post(f"/document/parts/{top_id}/mates", json=_mate_payload(scene, "mover", "outer/inner")).status_code == 201
    assert client.delete(f"/document/parts/{top_id}/occurrences/outer").status_code == 204
    assert client.get(f"/document/parts/{top_id}/mates").json() == []


# --- F9(b) (docs/assembly-tree-overhaul-scope.md 13.6 X1): a mate posted to a focused sub-assembly's Part ---------------------------------------
# The client (focused in a sub-assembly) reads root-based paths (`asm-1/c1`) off the root's assembly-mesh. The mate is posted to the focused
# Part (`sub`), which knows its occurrences as `c1` / `c2`: the root-based path does not exist there. The client must send the relative one.


def _build_focused_scene() -> dict:
    """top -> asm-1 (part `sub`); sub -> c1, c2 (two boxes)."""
    box_a = _make_box_part("BoxA")
    box_b = _make_box_part("BoxB")
    sub = _make_box_part("Sub")
    top = _make_box_part("Top")
    exports = {name: _export_part(p["id"]) for name, p in {"a": box_a, "b": box_b, "sub": sub, "top": top}.items()}
    parts = {name: e["document"]["parts"][0] for name, e in exports.items()}
    parts["sub"]["features"] = []
    parts["sub"]["occurrences"] = [_occurrence("c1", box_a["id"], (0.0, 0.0, 0.0)), _occurrence("c2", box_b["id"], (300.0, 0.0, 0.0))]
    parts["top"]["features"] = []
    parts["top"]["occurrences"] = [_occurrence("asm-1", sub["id"], (0.0, 0.0, 0.0))]
    parts["top"]["mates"] = []
    payload = {
        "schema_version": exports["top"]["schema_version"],
        "document": {"id": "focused-doc", "root_part_id": top["id"], "parts": list(parts.values())},
        "sketches": [s for e in exports.values() for s in e["sketches"]],
    }
    assert client.post("/document/import/native", json=payload).status_code == 200
    return {"top": top, "sub": sub, "a": box_a, "b": box_b}


def _focused_mate(scene: dict, first: str, second: str) -> dict:
    face_a = _find_planar_face(scene["a"]["id"], scene["a"]["body_id"], (0.0, 0.0, 1.0))
    face_b = _find_planar_face(scene["b"]["id"], scene["b"]["body_id"], (0.0, 0.0, -1.0))
    return {
        "type": "coincident",
        "references": [
            {"occurrence_id": first, "subshape_ref": {"body_id": scene["a"]["body_id"], "shape_type": "face", "index": face_a}},
            {"occurrence_id": second, "subshape_ref": {"body_id": scene["b"]["body_id"], "shape_type": "face", "index": face_b}},
        ],
    }


def test_a_mate_posted_to_the_focused_sub_assembly_refuses_root_based_paths_and_accepts_relative_ones():
    scene = _build_focused_scene()
    sub_id = scene["sub"]["id"]

    # What the client sent before X1: the picks' root-based paths, posted to the focused Part.
    root_based = client.post(f"/document/parts/{sub_id}/mates", json=_focused_mate(scene, "asm-1/c1", "asm-1/c2"))
    assert root_based.status_code == 422, root_based.text
    assert root_based.json()["detail"] == {"type": "occurrence_not_found", "occurrence_id": "asm-1/c1"}

    # The same mate with the focused level's paths.
    relative = client.post(f"/document/parts/{sub_id}/mates", json=_focused_mate(scene, "c1", "c2"))
    assert relative.status_code == 201, relative.text

    # The same on the solving call: the driven occurrence is the focused level's `c2`, not `asm-1`.
    solve = client.post(f"/document/parts/{sub_id}/occurrences/c2/solve", json={})
    assert solve.status_code == 200, solve.text


def _scaled_scene(clip_first: bool = False) -> dict:
    """top -> base (fixed) and frame (a sub-assembly of three 100 mm boxes, 4 m from end to end, no Bodies of its own); the frame is to
    be held to the base by three square planar mates on its far leaf. `clip_first`: a 6 mm clip on the frame's far end is listed first."""
    leaf, base, sub, top = _make_box_part("Leaf", size=100.0, depth=100.0), _make_box_part("Base", size=100.0, depth=100.0), _make_box_part("Frame"), _make_box_part("Top")
    exports = {name: _export_part(p["id"]) for name, p in {"leaf": leaf, "base": base, "sub": sub, "top": top}.items()}
    parts = {name: e["document"]["parts"][0] for name, e in exports.items()}
    parts["sub"]["features"], parts["top"]["features"], parts["top"]["mates"] = [], [], []
    parts["sub"]["occurrences"] = [_occurrence(f"leaf_{i}", leaf["id"], (x, 0.0, 0.0)) for i, x in enumerate((0.0, 2000.0, 3900.0))]
    parts["top"]["occurrences"] = [_occurrence("base", base["id"], (0.0, 0.0, 0.0), fixed=True), _occurrence("frame", sub["id"], (300.0, 0.0, 100.0))]
    if clip_first:
        clip = _make_box_part("Clip", size=6.0, depth=6.0)
        exports["clip"] = _export_part(clip["id"])
        parts["clip"] = exports["clip"]["document"]["parts"][0]
        parts["top"]["occurrences"].insert(0, _occurrence("clip", clip["id"], (4250.0, 50.0, 200.0)))
    payload = {
        "schema_version": exports["top"]["schema_version"],
        "document": {"id": "scaled-doc", "root_part_id": top["id"], "parts": list(parts.values())},
        "sketches": [s for e in exports.values() for s in e["sketches"]],
    }
    assert client.post("/document/import/native", json=payload).status_code == 200
    return {"top": top, "leaf": leaf, "base": base, "sub": sub, **({"clip": clip} if clip_first else {})}


def _hold(scene: dict, first: tuple[str, str], second: tuple[str, str], normal, value: float) -> None:
    """A Distance mate between the faces of `normal` on two `(occurrence path, scene part)`, driving the second."""
    references = [
        {"occurrence_id": path, "subshape_ref": {"body_id": scene[part]["body_id"], "shape_type": "face", "index": _find_planar_face(scene[part]["id"], scene[part]["body_id"], normal)}}
        for path, part in (first, second)
    ]
    payload = {"type": "distance", "value": value, "references": references, "alignment": None, "secondary_flip": None}
    driven = second[0].split("/")[0]
    created = client.post(f"/document/parts/{scene['top']['id']}/mates", params={"solve": "auto", "occurrence_id": driven}, json=payload)
    assert created.status_code == 201, created.text


def _status(scene: dict, occurrence_id: str) -> tuple[str, int]:
    status = client.get(f"/document/parts/{scene['top']['id']}/constraint-status").json()[occurrence_id]
    return status["status"], status["dof"]


_FRAME_MATES = (((0.0, 0.0, 1.0), 100.0), ((0.0, 1.0, 0.0), 0.0), ((1.0, 0.0, 0.0), 4200.0))  # (normal, value), base to frame/leaf_2


def test_a_sub_assemblys_bounding_radius_covers_everything_it_places():
    scene = _scaled_scene()
    document = get_document()
    radius = bounding_radius(document, document.parts[scene["top"]["id"]], "frame")
    assert radius == pytest.approx(0.5 * math.sqrt(4000.0**2 + 100.0**2 + 100.0**2), rel=1e-6)  # was 1.0: it has no Bodies of its own


def test_a_large_sub_assembly_held_by_three_square_planar_mates_reads_as_fully_constrained():
    """The working platform of the 2026-12-21 stress test read as dof 4: with a lever arm of 1.0 the constraints on its turning fell under
    the rank tolerance. One planar mate fixes 3 freedoms (1 slide, 2 turns), a second square to it 2 more, the third the last one."""
    scene = _scaled_scene()
    dofs = []
    for normal, value in _FRAME_MATES:
        _hold(scene, ("base", "base"), ("frame/leaf_2", "leaf"), normal, value)
        dofs.append(_status(scene, "frame"))
    assert dofs == [("under_constrained", 3), ("under_constrained", 1), ("fully_constrained", 0)]


def test_a_small_component_listed_first_does_not_change_what_holds_the_large_one():
    scene = _scaled_scene(clip_first=True)
    for normal, value in _FRAME_MATES:
        _hold(scene, ("base", "base"), ("frame/leaf_2", "leaf"), normal, value)
    _hold(scene, ("frame/leaf_2", "leaf"), ("clip", "clip"), (0.0, 0.0, 1.0), 6.0)
    assert _status(scene, "frame") == ("fully_constrained", 0)
    assert _status(scene, "clip") == ("under_constrained", 3)


def test_the_bounding_radius_of_a_cyclic_document_terminates():
    scene = _scaled_scene()
    document = get_document()
    sub = document.parts[scene["sub"]["id"]]
    sub.occurrences.append(replace(sub.occurrences[0], id="itself", part_id=sub.id))
    radius = bounding_radius(document, document.parts[scene["top"]["id"]], "frame")
    assert radius == pytest.approx(0.5 * math.sqrt(4000.0**2 + 100.0**2 + 100.0**2), rel=1e-6)


def test_a_suppressed_component_does_not_widen_its_sub_assemblys_radius():
    scene = _scaled_scene()
    document = get_document()
    document.parts[scene["sub"]["id"]].occurrences[2].suppressed = True  # the one at x = 3900
    radius = bounding_radius(document, document.parts[scene["top"]["id"]], "frame")
    assert radius == pytest.approx(0.5 * math.sqrt(2100.0**2 + 100.0**2 + 100.0**2), rel=1e-6)


def test_a_mate_to_a_sub_assembly_a_hair_off_still_reads_as_near():
    """The lever arm grew to the sub-assembly's real size; the near tolerance did not, or a saved assembly's mates would turn `broken`."""
    scene = _scaled_scene()
    _hold(scene, ("base", "base"), ("frame/leaf_0", "leaf"), (1.0, 0.0, 0.0), 300.0)
    document = get_document()
    top = document.parts[scene["top"]["id"]]
    frame = next(o for o in top.occurrences if o.id == "frame")
    assert tolerance_radius(document, top, "frame") == 1.0
    frame.transform = replace(frame.transform, rotation_axis=(0.0, 0.0, 1.0), rotation_angle_degrees=0.002)  # 0.07 mm at the far end
    (mate,) = client.get(f"/document/parts/{top.id}/mates").json()
    assert mate["status"] == "near", mate
    assert mate["status_residual_mm"] == pytest.approx(math.radians(0.002) * 2001.25, rel=1e-3)  # what a person is shown is the real miss


def test_a_component_whose_bodies_cannot_be_computed_does_not_cost_the_others_their_status():
    scene = _scaled_scene()
    for normal, value in _FRAME_MATES:
        _hold(scene, ("base", "base"), ("frame/leaf_2", "leaf"), normal, value)
    document = get_document()
    top, sub, leaf = (document.parts[scene[name]["id"]] for name in ("top", "sub", "leaf"))
    document.parts["broken"] = replace(leaf, id="broken", features=[replace(f, sketch_id="nowhere") if hasattr(f, "sketch_id") else f for f in leaf.features])
    assert client.get("/document/parts/broken/mesh").status_code == 404
    bad = replace(sub.occurrences[0], id="bad", part_id="broken")
    sub.occurrences.append(bad)  # inside the sub-assembly
    assert _status(scene, "frame") == ("fully_constrained", 0)
    top.occurrences.append(replace(bad))  # and beside it, as a member of the same group
    assert component_radius(document, top, ["bad", "frame"]) == bounding_radius(document, top, "frame")
    with pytest.raises(HTTPException):
        component_radius(document, top, ["bad"])
