"""Reference identity, item 4 (docs/reference-identity-design.md): the centre of a converted circular edge is a live reference (`kind="circle_centre"`), so the Circle /
Arc built on it follows its hole or boss when an upstream edit moves or resizes it, and is flagged - never silently rebound - when the edge is reshaped or gone.
Needs a real pythonocc-core environment."""

import dataclasses
import json
import math
from pathlib import Path

import pytest

from app.document.extrude import compute_part_bodies
from app.document.native_format import export_native, import_native
from app.document.reference_signature import BodyEdgeMeasurer, BodyVertexMeasurer
from app.document.router import excluded_feature_ids_after, get_part_or_404
from app.document.store import get_document
from app.sketch.reference_signature import EdgeSignature
from app.sketch.store import all_sketches
from tests.test_reference_identity import _feature, _fillet, _json, client


def _cylinder(radius: float = 5.0, depth: float = 10.0):
    """A cylinder from a circle sketch (centre at the origin) extruded `depth`. Returns (part, base sketch, extrude, centre point id, radius point id)."""
    part_id = _json(client.post("/document/parts", json={"name": "P"}))["id"]
    base = _json(client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XY"}))
    centre = _json(client.post(f"/sketch/sketches/{base['sketch_id']}/points", json={"x": 0.0, "y": 0.0}))
    circle = _json(client.post(f"/sketch/sketches/{base['sketch_id']}/circles", json={"center_point_id": centre["id"], "radius": radius, "angle": 0.0}))
    extrude = _json(
        client.post(
            f"/document/parts/{part_id}/extrude-features",
            json={"sketch_feature_id": base["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": depth, "target_body_ids": []},
        )
    )
    return part_id, base, extrude, centre["id"], circle["radius_point_id"]


def _circle_edge_index(part_id: str, body_id: str, z: float) -> int:
    """The circular edge at height `z` that borders the cylinder wall (as the Part stands now)."""
    body = compute_part_bodies(get_part_or_404(part_id))[body_id]
    for i, sig in enumerate(BodyEdgeMeasurer(body).all()):
        if sig.curve_kind == "circle" and abs(sig.centre[2] - z) < 1e-6 and "cylinder" in sig.face_kinds:
            return i
    raise AssertionError("no circular edge at that height")


def _new_sketch(part_id: str):
    return _json(client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XY"}))


def _convert_edge(part_id: str, sketch: dict, body_id: str, edge_index: int, **extra):
    return _json(
        client.post(
            f"/document/parts/{part_id}/features/sketch/{sketch['id']}/convert-entities/edge",
            json={"body_id": body_id, "edge_index": edge_index, **extra},
        )
    )


def _points(sketch: dict) -> dict:
    return {p["id"]: p for p in _json(client.get(f"/sketch/sketches/{sketch['sketch_id']}/points"))}


def _radius_of(points: dict, circle: dict) -> float:
    c, r = points[circle["center_point_id"]], points[circle["radius_point_id"]]
    return math.hypot(r["x"] - c["x"], r["y"] - c["y"])


def _move_base_circle(base: dict, centre_id: str, radius_id: str, cx: float, cy: float, radius: float):
    _json(client.patch(f"/sketch/sketches/{base['sketch_id']}/points/{centre_id}", json={"x": cx, "y": cy}))
    _json(client.patch(f"/sketch/sketches/{base['sketch_id']}/points/{radius_id}", json={"x": cx + radius, "y": cy}))


# --- the reference ------------------------------------------------------------------------------------------------------


def test_converting_a_circular_edge_makes_its_centre_a_live_reference_with_the_edges_signature():
    part_id, base, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    result = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))
    circle = result["circle"]
    refs = all_sketches()[sketch["sketch_id"]].external_references
    ref = refs[circle["center_point_id"]]
    assert ref.kind == "circle_centre" and isinstance(ref.signature, EdgeSignature)
    assert ref.signature.curve_kind == "circle" and ref.signature.radius == pytest.approx(5.0)
    assert ref.lineage is not None and ref.lineage.kind == "edge" and ref.lineage.feature_id == extrude["id"]  # OCCT history, per edge
    assert result["center_point"]["is_locked"] is True
    assert _radius_of(_points(sketch), circle) == pytest.approx(5.0)
    assert not _feature(part_id, sketch["id"])["has_lost_reference"]


def test_converting_the_same_edge_twice_shares_one_live_centre():
    part_id, base, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    edge = _circle_edge_index(part_id, extrude["id"], 0.0)
    first = _convert_edge(part_id, sketch, extrude["id"], edge)["circle"]
    second = _convert_edge(part_id, sketch, extrude["id"], edge)["circle"]
    assert first["center_point_id"] == second["center_point_id"]
    refs = all_sketches()[sketch["sketch_id"]].external_references
    assert sum(1 for r in refs.values() if r.kind == "circle_centre") == 1


# --- following ----------------------------------------------------------------------------------------------------------


def test_the_converted_circle_follows_its_hole_when_an_upstream_edit_moves_and_resizes_it():
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)

    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["moved_reference_point_ids"] == []
    points = _points(sketch)
    assert (points[circle["center_point_id"]]["x"], points[circle["center_point_id"]]["y"]) == pytest.approx((4.0, 3.0))
    assert _radius_of(points, circle) == pytest.approx(7.0)
    north, east, south, west = (points[i] for i in circle["cardinal_point_ids"])
    assert (north["x"], north["y"]) == pytest.approx((4.0, 10.0)) and (east["x"], east["y"]) == pytest.approx((11.0, 3.0))
    assert (south["x"], south["y"]) == pytest.approx((4.0, -4.0)) and (west["x"], west["y"]) == pytest.approx((-3.0, 3.0))
    # everything on the circle stays pinned, and a solve keeps it where it was put
    assert all(points[i]["is_locked"] for i in [circle["center_point_id"], circle["radius_point_id"], *circle["cardinal_point_ids"]])
    _json(client.post(f"/sketch/sketches/{sketch['sketch_id']}/solve"))
    assert _radius_of(_points(sketch), circle) == pytest.approx(7.0)


def test_a_converted_arc_follows_its_centre_and_both_ends_when_the_part_moves():
    part_id = _json(client.post("/document/parts", json={"name": "P"}))["id"]
    base = _json(client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": "XY"}))
    sid = base["sketch_id"]
    centre = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 0.0, "y": 0.0}))
    start = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 5.0, "y": 0.0}))
    arc = _json(client.post(f"/sketch/sketches/{sid}/arcs", json={"center_point_id": centre["id"], "start_point_id": start["id"], "end_angle": math.pi}))
    _json(client.post(f"/sketch/sketches/{sid}/lines", json={"start_point_id": arc["end_point_id"], "end_point_id": start["id"]}))
    extrude = _json(
        client.post(
            f"/document/parts/{part_id}/extrude-features",
            json={"sketch_feature_id": base["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": 10.0, "target_body_ids": []},
        )
    )
    body = compute_part_bodies(get_part_or_404(part_id))[extrude["id"]]
    edge = next(i for i, s in enumerate(BodyEdgeMeasurer(body).all()) if s.curve_kind == "circle" and abs(s.centre[2]) < 1e-6)
    sketch = _new_sketch(part_id)
    converted = _convert_edge(part_id, sketch, extrude["id"], edge)["arc"]
    refs = all_sketches()[sketch["sketch_id"]].external_references
    assert {refs[converted[k]].kind for k in ("center_point_id", "start_point_id", "end_point_id")} == {"circle_centre", "vertex"}

    for pid, (x, y) in [(centre["id"], (2.0, 1.0)), (start["id"], (7.0, 1.0)), (arc["end_point_id"], (-3.0, 1.0))]:
        _json(client.patch(f"/sketch/sketches/{sid}/points/{pid}", json={"x": x, "y": y}))
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"], feature
    points = _points(sketch)
    assert (points[converted["center_point_id"]]["x"], points[converted["center_point_id"]]["y"]) == pytest.approx((2.0, 1.0))
    assert (points[converted["start_point_id"]]["x"], points[converted["start_point_id"]]["y"]) == pytest.approx((7.0, 1.0))


def test_a_users_circle_drawn_on_a_converted_centre_keeps_its_own_dimensioned_radius():
    """Bug report "Sketch circle lost diameter": a Ø30 circle drawn on the centre of a converted (construction) slot end took the edge's radius back on every
    rebuild - the features listing refreshes references, and the refresh rescaled every Circle on the centre, not only the converted copy."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    sid = sketch["sketch_id"]
    converted = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0), construction=True)["circle"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    _json(client.patch(f"/sketch/sketches/{sid}/constraints/{mine['radius_constraint_id']}", json={"value": 1.5}))
    _json(client.post(f"/sketch/sketches/{sid}/solve"))
    assert _radius_of(_points(sketch), mine) == pytest.approx(1.5)

    _feature(part_id, sketch["id"])  # what exiting the sketch does: the features listing refreshes the references
    assert _radius_of(_points(sketch), mine) == pytest.approx(1.5)
    assert _radius_of(_points(sketch), converted) == pytest.approx(5.0)

    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)  # the hole moves and grows upstream
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _radius_of(points, converted) == pytest.approx(7.0)  # the copy still follows the edge
    assert _radius_of(points, mine) == pytest.approx(1.5)  # the user's circle moves with the centre, keeps its size
    assert (points[mine["center_point_id"]]["x"], points[mine["center_point_id"]]["y"]) == pytest.approx((4.0, 3.0))


def test_a_users_fixed_circle_on_a_converted_centre_keeps_its_size_too():
    """Fixing a Circle locks its rim like a converted copy's, but it is not the edge's copy: its radius is not the one the edge was captured with."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    sid = sketch["sketch_id"]
    converted = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0), construction=True)["circle"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "fixed", "entity_id": mine["id"]}))

    _move_base_circle(base, centre_id, radius_id, 0.0, 0.0, 7.0)  # the hole grows upstream
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _radius_of(points, converted) == pytest.approx(7.0)
    assert _radius_of(points, mine) == pytest.approx(2.0)


def test_the_circle_follows_a_rim_that_moves_with_an_extrude_start_change():
    part_id, base, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    _json(client.patch(f"/document/parts/{part_id}/extrude-features/{extrude['id']}", json={"start_distance": 3.0}))  # the rim leaves the sketch plane's height
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["moved_reference_point_ids"] == []
    assert _radius_of(_points(sketch), circle) == pytest.approx(5.0)


# --- flagged, never silently rebound ------------------------------------------------------------------------------------


def _rim_filleted_upstream():
    """Cylinder; a fillet on its TOP rim; a Sketch referencing the BOTTOM rim. Returns the pieces and a function that moves the fillet onto the bottom rim."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    top = _circle_edge_index(part_id, extrude["id"], 10.0)
    bottom = _circle_edge_index(part_id, extrude["id"], 0.0)
    fillet = _fillet(part_id, extrude["id"], top, radius=1.0)
    sketch = _new_sketch(part_id)
    # the bottom rim, in the Part as the Sketch sees it (after the top fillet)
    index = _circle_edge_index(part_id, extrude["id"], 0.0)
    circle = _convert_edge(part_id, sketch, extrude["id"], index)["circle"]

    def reshape_the_bottom_rim():
        _json(
            client.patch(
                f"/document/parts/{part_id}/fillet-features/{fillet['id']}",
                json={"edge_refs": [{"body_id": extrude["id"], "shape_type": "edge", "index": bottom}]},
            )
        )

    return part_id, extrude, sketch, circle, reshape_the_bottom_rim


def test_a_rim_that_is_filleted_upstream_is_lost_as_consumed_not_silently_followed():
    part_id, extrude, sketch, circle, reshape = _rim_filleted_upstream()
    assert not _feature(part_id, sketch["id"])["has_lost_reference"]
    reshape()
    feature = _feature(part_id, sketch["id"])
    centre_id = circle["center_point_id"]
    # OCCT history knows the rim EDGE was consumed by the fillet (the new circular edges are different edges, even though one has the same centre).
    assert feature["lost_reference_point_ids"] == [centre_id] and feature["has_lost_reference"]
    assert feature["reference_reasons"][centre_id].startswith("consumed_by_")


def test_without_history_a_reshaped_rim_is_flagged_potentially_moved():
    part_id, extrude, sketch, circle, reshape = _rim_filleted_upstream()
    obj = all_sketches()[sketch["sketch_id"]]
    centre_id = circle["center_point_id"]
    obj.external_references[centre_id] = dataclasses.replace(obj.external_references[centre_id], lineage=None)  # an old file, or a Part too large to trace
    reshape()
    feature = _feature(part_id, sketch["id"])
    assert feature["moved_reference_point_ids"] == [centre_id] and not feature["has_lost_reference"]
    assert feature["reference_reasons"][centre_id] == "fingerprint_changed_in_place"


def test_reattaching_a_lost_circle_centre_picks_another_edge_and_confirm_keeps_a_potentially_moved_one():
    part_id, extrude, sketch, circle, reshape = _rim_filleted_upstream()
    reshape()
    base = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/external-references"
    centre_id = circle["center_point_id"]
    statuses = _json(client.get(base))
    assert [(s["point_id"], s["kind"], s["status"]) for s in statuses] == [(centre_id, "circle_centre", "lost")]
    assert client.post(f"{base}/{centre_id}/confirm").status_code == 409  # lost: nothing to keep, re-attach instead

    # re-attach to a circular edge of the reshaped rim: any circular edge in an XY-parallel plane is valid
    body = compute_part_bodies(get_part_or_404(part_id))[extrude["id"]]
    target = next(i for i, s in enumerate(BodyEdgeMeasurer(body).all()) if s.curve_kind == "circle" and abs(s.centre[2]) > 0.5 and abs(s.centre[2] - 10.0) > 0.5)
    point = _json(client.post(f"{base}/{centre_id}/reattach", json={"body_id": extrude["id"], "edge_index": target}))
    assert point["is_locked"]
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["moved_reference_point_ids"] == []
    assert all_sketches()[sketch["sketch_id"]].external_references[centre_id].vertex_index == target

    # a potentially-moved one (stale signature, no lineage): Keep clears it
    ref = all_sketches()[sketch["sketch_id"]].external_references[centre_id]
    stale = dataclasses.replace(ref.signature, face_kinds=("cone", "cone"), face_normals=((1.0, 0.0, 0.0), (0.0, 1.0, 0.0)))
    all_sketches()[sketch["sketch_id"]].external_references[centre_id] = dataclasses.replace(ref, signature=stale, lineage=None)
    assert _feature(part_id, sketch["id"])["moved_reference_point_ids"] == [centre_id]
    _json(client.post(f"{base}/{centre_id}/confirm"))
    assert _feature(part_id, sketch["id"])["moved_reference_point_ids"] == []


def test_reattaching_to_a_rim_of_another_size_resizes_the_converted_circle_and_not_the_users():
    """Code review of the 2026-12-03 fix: a radius-match rule left the copy at its old size after a re-attach to a different-size edge. The reference
    names its copy (`copy_circle_id`), so the copy follows the new edge and a user's circle on the same centre does not."""
    part_id, extrude, sketch, circle, reshape = _rim_filleted_upstream()
    sid = sketch["sketch_id"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": circle["center_point_id"], "radius": 2.0, "angle": 0.0}))
    reshape()
    base = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/external-references"
    body = compute_part_bodies(get_part_or_404(part_id))[extrude["id"]]
    # the bottom face's rim after the fillet: radius 5 - 1 = 4, at z = 0
    target = next(i for i, s in enumerate(BodyEdgeMeasurer(body).all()) if s.curve_kind == "circle" and abs(s.centre[2]) < 1e-6 and abs(s.radius - 4.0) < 1e-6)
    _json(client.post(f"{base}/{circle['center_point_id']}/reattach", json={"body_id": extrude["id"], "edge_index": target}))
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _radius_of(points, circle) == pytest.approx(4.0)
    assert _radius_of(points, mine) == pytest.approx(2.0)


def test_a_potentially_moved_converted_circle_keeps_following_its_rim():
    """Code review of the 2026-12-03 fix: while a reference is potentially moved its stored signature keeps the old radius, so a radius-match rule
    stopped the copy following after one refresh."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    refs = all_sketches()[sketch["sketch_id"]].external_references
    ref = refs[circle["center_point_id"]]
    stale = dataclasses.replace(ref.signature, face_kinds=("cone", "cone"), face_normals=((1.0, 0.0, 0.0), (0.0, 1.0, 0.0)))
    refs[circle["center_point_id"]] = dataclasses.replace(ref, signature=stale, lineage=None)
    for radius in (7.0, 9.0):
        _move_base_circle(base, centre_id, radius_id, 0.0, 0.0, radius)
        assert _feature(part_id, sketch["id"])["moved_reference_point_ids"] == [circle["center_point_id"]]
        assert _radius_of(_points(sketch), circle) == pytest.approx(radius)


def test_a_converted_circle_the_user_has_unfixed_keeps_its_size():
    """Code review of 222dd78: removing the copy's Fix hands its size to the user, so an upstream resize no longer rescales it."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    sid = sketch["sketch_id"]
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    fixed_id = next(cid for cid, c in all_sketches()[sid].constraints.items() if circle["radius_point_id"] in getattr(c, "fixed_point_ids", ()))
    assert client.delete(f"/sketch/sketches/{sid}/constraints/{fixed_id}").status_code in (200, 204)
    _move_base_circle(base, centre_id, radius_id, 0.0, 0.0, 7.0)
    _feature(part_id, sketch["id"])
    assert _radius_of(_points(sketch), circle) == pytest.approx(5.0)


def test_converting_a_rim_whose_centre_already_has_a_users_circle_makes_its_own_copy():
    """The convert's "already converted" answer looks for the copy the reference names, not for any Circle on the centre."""
    part_id, base, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    edge = _circle_edge_index(part_id, extrude["id"], 0.0)
    first = _convert_edge(part_id, sketch, extrude["id"], edge)["circle"]
    mine = _json(
        client.post(f"/sketch/sketches/{sketch['sketch_id']}/circles", json={"center_point_id": first["center_point_id"], "radius": 2.0, "angle": 0.0})
    )
    again = _convert_edge(part_id, sketch, extrude["id"], edge)["circle"]
    assert again["id"] == first["id"] != mine["id"]


def test_the_reported_part_keeps_its_30mm_circles_after_a_resolve_and_a_features_listing():
    """The attached part of the bug report: two Ø30 circles drawn on the centres of a converted slot's ends (the copies there are construction
    arcs). Saved with the bug's r 32.9 in its points; one solve puts them at r 15 and the features listing (what leaving the sketch does) must
    leave them there."""
    with open(Path(__file__).parent / "data" / "bug_report_2026_12_03" / "Sketch_circle_lost_diameter.didsa") as f:
        payload = json.load(f)
    assert client.post("/document/import/native", json=payload).status_code == 200
    part_id = payload["document"]["root_part_id"]
    sketch_feature = next(f for f in payload["document"]["parts"][0]["features"] if f["type"] == "sketch" and f.get("plane_feature_id"))
    sid = sketch_feature["sketch_id"]
    _json(client.post(f"/sketch/sketches/{sid}/solve"))

    def radii():
        sketch = all_sketches()[sid]
        out = []
        for c in sketch.circles():
            centre, rim = sketch.points[c.center_point_id], sketch.points[c.radius_point_id]
            out.append(math.hypot(rim.x - centre.x, rim.y - centre.y))
        return out

    assert radii() == pytest.approx([15.0, 15.0])
    feature = _feature(part_id, sketch_feature["id"])
    assert not feature["has_lost_reference"]
    assert radii() == pytest.approx([15.0, 15.0])


def test_reattaching_a_circle_centre_needs_a_circular_edge_and_a_vertex_reference_needs_a_vertex():
    part_id, base_sketch, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    base = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/external-references/{circle['center_point_id']}/reattach"
    assert client.post(base, json={"body_id": extrude["id"], "vertex_index": 0}).status_code == 422  # edge_required
    body = compute_part_bodies(get_part_or_404(part_id))[extrude["id"]]
    seam = next(i for i, s in enumerate(BodyEdgeMeasurer(body).all()) if s.curve_kind == "line")
    refused = client.post(base, json={"body_id": extrude["id"], "edge_index": seam})
    assert refused.status_code == 422 and refused.json()["detail"]["type"] == "not_a_circular_edge"
    assert client.post(base, json={"body_id": extrude["id"], "edge_index": 999}).status_code == 422

    # a vertex reference refuses an edge-only payload
    vertex_sketch = _new_sketch(part_id)
    point = _json(
        client.post(
            f"/document/parts/{part_id}/features/sketch/{vertex_sketch['id']}/external-references",
            json={"body_id": extrude["id"], "vertex_index": 0},
        )
    )
    vertex_url = f"/document/parts/{part_id}/features/sketch/{vertex_sketch['id']}/external-references/{point['id']}/reattach"
    assert client.post(vertex_url, json={"body_id": extrude["id"], "edge_index": 0}).status_code == 422


def test_an_old_arc_style_centre_without_a_reference_still_loads_and_behaves_as_before():
    part_id, base_sketch, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    obj = all_sketches()[sketch["sketch_id"]]
    del obj.external_references[circle["center_point_id"]]  # as a file saved before this overhaul has it: a plain, FixedConstraint-pinned centre
    obj.add_fixed_constraint(circle["center_point_id"])
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["lost_reference_point_ids"] == []


# --- persistence ---------------------------------------------------------------------------------------------------------


def test_a_circle_centre_reference_survives_a_native_save_and_load():
    part_id, base_sketch, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    circle = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0))["circle"]
    original = all_sketches()[sketch["sketch_id"]].external_references[circle["center_point_id"]]
    data = json.loads(json.dumps(export_native(get_document(), all_sketches(), part_id)))
    _, sketches = import_native(data)
    loaded = sketches[sketch["sketch_id"]].external_references[circle["center_point_id"]]
    assert loaded.kind == "circle_centre" and loaded.signature == original.signature and isinstance(loaded.signature, EdgeSignature)
    assert loaded.lineage == original.lineage and loaded.lineage is not None and loaded.lineage.kind == "edge"
    assert loaded.copy_circle_id == circle["id"]  # the converted copy is still the one that follows the edge


# --- part 5: a refresh that moved anything re-solves (docs/bug-report-2026-12-03-sketch-dof-plan.md) ------------------------------------------------


def _converted_construction_rim():
    """Cylinder r 5 at the origin and a Sketch with its bottom rim converted as construction. Returns (part, base, centre id, radius id, sketch, copy)."""
    part_id, base, extrude, centre_id, radius_id = _cylinder()
    sketch = _new_sketch(part_id)
    converted = _convert_edge(part_id, sketch, extrude["id"], _circle_edge_index(part_id, extrude["id"], 0.0), construction=True)["circle"]
    return part_id, base, centre_id, radius_id, sketch, converted


def _xy(points: dict, point_id: str) -> tuple[float, float]:
    return points[point_id]["x"], points[point_id]["y"]


def test_a_users_arc_on_a_converted_centre_is_carried_whole_when_the_centre_moves():
    """Code review of the item 4 fix: the refresh moved only Circles' Points, so a user Arc drawn on a converted centre kept its ends where they were
    when the centre moved, and stretched. The re-solve carries them."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    start = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 2.0, "y": 0.0}))
    arc = _json(
        client.post(f"/sketch/sketches/{sid}/arcs", json={"center_point_id": converted["center_point_id"], "start_point_id": start["id"], "end_angle": math.pi / 2})
    )
    _json(client.post(f"/sketch/sketches/{sid}/solve"))
    assert _xy(_points(sketch), arc["end_point_id"]) == pytest.approx((0.0, 2.0), abs=1e-9)

    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    assert not _feature(part_id, sketch["id"])["has_lost_reference"]
    points = _points(sketch)
    assert _xy(points, converted["center_point_id"]) == pytest.approx((4.0, 3.0))
    assert _radius_of(points, converted) == pytest.approx(7.0)
    assert _xy(points, start["id"]) == pytest.approx((6.0, 3.0), abs=1e-6)  # left at (2, 0) before part 5
    assert _xy(points, arc["end_point_id"]) == pytest.approx((4.0, 5.0), abs=1e-6)


def test_a_line_ending_on_a_users_circle_rim_keeps_its_constraints_when_the_centre_moves():
    """Code review of the item 4 fix: the refresh moved a user Circle's rim Point with the centre without solving, so a line sharing that Point was
    pulled out of its own constraints (here: no longer horizontal). The re-solve carries the line with it."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    far = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 20.0, "y": 0.0}))
    line = _json(client.post(f"/sketch/sketches/{sid}/lines", json={"start_point_id": far["id"], "end_point_id": mine["radius_point_id"]}))
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "horizontal", "line_id": line["id"]}))
    _json(client.post(f"/sketch/sketches/{sid}/solve"))

    _move_base_circle(base, centre_id, radius_id, 0.0, 3.0, 5.0)  # the hole moves up 3
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _xy(points, mine["radius_point_id"]) == pytest.approx((2.0, 3.0), abs=1e-6)
    assert _radius_of(points, mine) == pytest.approx(2.0)
    assert points[far["id"]]["y"] == pytest.approx(3.0, abs=1e-6)  # stayed at y 0 before part 5: the line was no longer horizontal


def test_the_reported_part_needs_no_manual_solve_once_a_refresh_moves_its_references():
    """The attached part (saved with the bug's r 32.9 in its points): when an upstream change moves its references, the features listing alone now puts
    the Ø30 circles right - nothing else re-solved them before part 5."""
    with open(Path(__file__).parent / "data" / "bug_report_2026_12_03" / "Sketch_circle_lost_diameter.didsa") as f:
        payload = json.load(f)
    assert client.post("/document/import/native", json=payload).status_code == 200
    part_id = payload["document"]["root_part_id"]
    sketch_feature = next(f for f in payload["document"]["parts"][0]["features"] if f["type"] == "sketch" and f.get("plane_feature_id"))
    sketch = all_sketches()[sketch_feature["sketch_id"]]
    for point_id in sketch.external_references:
        sketch.points[point_id].x += 1.0  # as if the slot had moved since the last refresh
    _feature(part_id, sketch_feature["id"])
    radii = [math.dist((sketch.points[c.center_point_id].x, sketch.points[c.center_point_id].y), (sketch.points[c.radius_point_id].x, sketch.points[c.radius_point_id].y)) for c in sketch.circles()]
    assert radii == pytest.approx([15.0, 15.0])


def test_a_refresh_writes_the_re_solve_back_only_if_it_converged(monkeypatch):
    import app.sketch.solver as solver

    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    real = solver.solve_sketch

    def failing(scratch, *args, **kwargs):
        result = real(scratch, *args, **kwargs)
        for point in scratch.points.values():
            point.x += 100.0
        return dataclasses.replace(result, converged=False)

    monkeypatch.setattr(solver, "solve_sketch", failing)
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _xy(points, converted["center_point_id"]) == pytest.approx((4.0, 3.0))  # the refresh's own moves stay
    assert _radius_of(points, converted) == pytest.approx(7.0)
    # nothing of the failed solve is written back; the user's circle is moved rigidly with the centre (the solve's starting guess), not stretched
    assert _xy(points, mine["radius_point_id"]) == pytest.approx((6.0, 3.0))
    assert _radius_of(points, mine) == pytest.approx(2.0)


def test_a_refresh_that_moves_nothing_does_not_solve(monkeypatch):
    import app.sketch.solver as solver

    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    calls = []
    real = solver.solve_sketch
    monkeypatch.setattr(solver, "solve_sketch", lambda s, *a, **k: calls.append(1) or real(s, *a, **k))
    _feature(part_id, sketch["id"])
    _feature(part_id, sketch["id"])
    assert calls == []
    _move_base_circle(base, centre_id, radius_id, 1.0, 0.0, 5.0)
    _feature(part_id, sketch["id"])
    assert len(calls) == 1


def test_a_refresh_re_solve_does_not_run_the_freedom_analysis(monkeypatch):
    """The refresh runs inside the features listing (a GET): its re-solve needs positions only, not part 1's probes, which would add several solves
    per sketch to every listing that moved a reference."""
    import app.sketch.freedom as freedom

    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    calls = []
    real = freedom.analyse_freedom
    monkeypatch.setattr(freedom, "analyse_freedom", lambda s, *a, **k: calls.append(1) or real(s, *a, **k))
    _move_base_circle(base, centre_id, radius_id, 1.0, 0.0, 5.0)
    _feature(part_id, sketch["id"])
    assert _xy(_points(sketch), converted["center_point_id"]) == pytest.approx((1.0, 0.0))  # the refresh did run
    assert calls == []


def test_a_refresh_with_a_copy_circle_id_naming_no_circle_is_harmless():
    """Owner decision 2026-12-04: a copy the user trimmed (into an Arc) is theirs and stops following. The reference then names a Circle that is gone;
    a refresh must still move the centre and the user's geometry on it, and flag nothing."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    refs = all_sketches()[sid].external_references
    refs[converted["center_point_id"]] = dataclasses.replace(refs[converted["center_point_id"]], copy_circle_id="no-such-circle")
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["moved_reference_point_ids"] == []
    points = _points(sketch)
    assert _xy(points, converted["center_point_id"]) == pytest.approx((4.0, 3.0))
    assert _radius_of(points, mine) == pytest.approx(2.0)
    assert _radius_of(points, converted) == pytest.approx(5.0)  # no longer the copy: keeps its size


def test_reattaching_a_centre_to_an_edge_another_centre_tracks_is_refused():
    """Part 5: two centre Points on one edge would stack two copies; the re-attach is refused and the Point keeps its edge."""
    part_id, base, extrude, *_ = _cylinder()
    sketch = _new_sketch(part_id)
    bottom_edge, top_edge = (_circle_edge_index(part_id, extrude["id"], z) for z in (0.0, 10.0))
    bottom = _convert_edge(part_id, sketch, extrude["id"], bottom_edge)["circle"]
    top = _convert_edge(part_id, sketch, extrude["id"], top_edge)["circle"]
    assert bottom["center_point_id"] != top["center_point_id"]
    url = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/external-references"
    refused = client.post(f"{url}/{top['center_point_id']}/reattach", json={"body_id": extrude["id"], "edge_index": bottom_edge})
    assert refused.status_code == 422
    detail = refused.json()["detail"]
    sketch_obj = all_sketches()[sketch["sketch_id"]]
    assert detail["type"] == "already_referenced" and detail["point_id"] == bottom["center_point_id"]
    assert detail["point_number"] == sketch_obj.number_of(bottom["center_point_id"])
    assert sketch_obj.external_references[top["center_point_id"]].vertex_index == top_edge
    # re-attaching a Point to the edge it already tracks is not a clash
    assert client.post(f"{url}/{top['center_point_id']}/reattach", json={"body_id": extrude["id"], "edge_index": top_edge}).status_code == 200


def test_a_users_fixed_circle_moves_with_a_moving_centre():
    """A Fix pins Points where they are, so the solve cannot carry a Fixed circle: the refresh moves its pinned Points with the centre itself."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    mine = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": converted["center_point_id"], "radius": 2.0, "angle": 0.0}))
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "fixed", "entity_id": mine["id"]}))
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _xy(points, mine["radius_point_id"]) == pytest.approx((6.0, 3.0))
    assert _radius_of(points, mine) == pytest.approx(2.0)
    assert _radius_of(points, converted) == pytest.approx(7.0)


def test_a_users_fixed_arc_moves_with_a_moving_centre():
    """Code review of part 5: a Fixed user Arc's ends were left behind when its centre moved (the solve cannot carry pinned Points), which stretched
    the arc and made every re-solve of the sketch fail."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    start = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 2.0, "y": 0.0}))
    arc = _json(
        client.post(f"/sketch/sketches/{sid}/arcs", json={"center_point_id": converted["center_point_id"], "start_point_id": start["id"], "end_angle": math.pi / 2})
    )
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "fixed", "entity_id": arc["id"]}))
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _xy(points, start["id"]) == pytest.approx((6.0, 3.0))
    assert _xy(points, arc["end_point_id"]) == pytest.approx((4.0, 5.0))


def test_a_pinned_point_shared_by_the_copy_and_a_fixed_arc_is_moved_once():
    """Code review of the part 5 fixes: a pinned Point shared by two entities on the centre (here the copy's radius point, where a Fixed user arc
    starts) was moved once per entity."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    east = converted["radius_point_id"]
    arc = _json(client.post(f"/sketch/sketches/{sid}/arcs", json={"center_point_id": converted["center_point_id"], "start_point_id": east, "end_angle": math.pi}))
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "fixed", "entity_id": arc["id"]}))
    before = _points(sketch)
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 5.0)
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    for point_id in (east, arc["end_point_id"]):
        x, y = _xy(before, point_id)
        assert _xy(points, point_id) == pytest.approx((x + 4.0, y + 3.0), abs=1e-9)


def test_an_arc_pinned_only_by_another_entitys_fix_is_not_dragged_by_the_centre():
    """Code review of the part 5 fixes: an Arc end locked only because a Line ending on it is Fixed must not be moved with the centre, which would bend
    the Fixed line."""
    part_id, base, centre_id, radius_id, sketch, converted = _converted_construction_rim()
    sid = sketch["sketch_id"]
    start = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 2.0, "y": 0.0}))
    arc = _json(
        client.post(f"/sketch/sketches/{sid}/arcs", json={"center_point_id": converted["center_point_id"], "start_point_id": start["id"], "end_angle": math.pi / 2})
    )
    far = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": 20.0, "y": 0.0}))
    line = _json(client.post(f"/sketch/sketches/{sid}/lines", json={"start_point_id": far["id"], "end_point_id": start["id"]}))
    _json(client.post(f"/sketch/sketches/{sid}/constraints", json={"type": "fixed", "entity_id": line["id"]}))
    _move_base_circle(base, centre_id, radius_id, 4.0, 3.0, 7.0)
    _feature(part_id, sketch["id"])
    points = _points(sketch)
    assert _xy(points, start["id"]) == pytest.approx((2.0, 0.0))  # the Fixed line keeps both ends
    assert _xy(points, far["id"]) == pytest.approx((20.0, 0.0))


# --- 5b: an index changed upstream (plan docs/bug-report-2026-12-03-sketch-dof-plan.md, part 5b) ----------------------------------------------


def _disc_with_two_holes():
    """A disc (r 20) with two r 3 holes, A at x = -8 and B at x = 8, and a Sketch after it. Deleting A renumbers B's edges and vertices."""
    part_id, base, extrude, *_ = _cylinder(radius=20.0)
    sid = base["sketch_id"]
    holes = {}
    for name, x in (("A", -8.0), ("B", 8.0)):
        centre = _json(client.post(f"/sketch/sketches/{sid}/points", json={"x": x, "y": 0.0}))
        holes[name] = _json(client.post(f"/sketch/sketches/{sid}/circles", json={"center_point_id": centre["id"], "radius": 3.0, "angle": 0.0}))
    return part_id, base, extrude, holes, _new_sketch(part_id)


def _bottom_rim_at(part_id: str, body_id: str, sketch: dict, x: float, radius: float = 3.0) -> int:
    """The index of the circular edge centred on (x, 0, 0) with `radius`, as the Part stands before `sketch`."""
    part = get_part_or_404(part_id)
    body = compute_part_bodies(part, excluded_feature_ids_after(part, sketch["id"]))[body_id]
    for i, sig in enumerate(BodyEdgeMeasurer(body).all()):
        if sig.curve_kind == "circle" and sig.centre == pytest.approx((x, 0.0, 0.0)) and sig.radius == pytest.approx(radius):
            return i
    raise AssertionError("no such rim")


def test_converting_a_rim_whose_index_changed_upstream_reuses_its_centre_and_never_another_rims():
    """5b: convert matched an existing centre on its stored (body, edge index) without refreshing, so a rim renumbered upstream since the last refresh got
    a second centre and copy stacked on it, and a rim that took over the stale index was answered with the other rim's centre. Each stored reference
    is now decided against the current bodies first (no features listing in between here, which is what used to refresh the index)."""
    part_id, base, extrude, holes, sketch = _disc_with_two_holes()
    body_id = extrude["id"]
    old_index = _bottom_rim_at(part_id, body_id, sketch, 8.0)
    first = _convert_edge(part_id, sketch, body_id, old_index)["circle"]
    assert client.delete(f"/sketch/sketches/{base['sketch_id']}/circles/{holes['A']['id']}").status_code == 200
    new_index = _bottom_rim_at(part_id, body_id, sketch, 8.0)
    assert new_index != old_index

    again = _convert_edge(part_id, sketch, body_id, new_index)["circle"]
    sketch_obj = all_sketches()[sketch["sketch_id"]]
    assert again["center_point_id"] == first["center_point_id"] and again["id"] == first["id"]
    assert sum(1 for r in sketch_obj.external_references.values() if r.kind == "circle_centre") == 1
    assert len(list(sketch_obj.circles())) == 1
    assert sketch_obj.external_references[first["center_point_id"]].vertex_index == new_index

    # A new hole whose bottom rim takes B's old index is its own rim: its own centre and copy, not B's.
    centre = _json(client.post(f"/sketch/sketches/{base['sketch_id']}/points", json={"x": -8.0, "y": 0.0}))
    _json(client.post(f"/sketch/sketches/{base['sketch_id']}/circles", json={"center_point_id": centre["id"], "radius": 2.0, "angle": 0.0}))
    other_index = _bottom_rim_at(part_id, body_id, sketch, -8.0, radius=2.0)
    assert other_index == old_index
    assert _bottom_rim_at(part_id, body_id, sketch, 8.0) == new_index
    other = _convert_edge(part_id, sketch, body_id, other_index)["circle"]
    assert other["center_point_id"] != first["center_point_id"]
    feature = _feature(part_id, sketch["id"])
    assert not feature["has_lost_reference"] and feature["moved_reference_point_ids"] == []
    points = _points(sketch)
    assert _xy(points, first["center_point_id"]) == pytest.approx((8.0, 0.0)) and _radius_of(points, first) == pytest.approx(3.0)
    assert _xy(points, other["center_point_id"]) == pytest.approx((-8.0, 0.0)) and _radius_of(points, other) == pytest.approx(2.0)


def test_converting_a_vertex_whose_index_changed_upstream_reuses_its_point():
    """5b, the same for a vertex reference: hole B's bottom seam vertex, converted again after deleting hole A renumbered it, is the Point already there."""
    part_id, base, extrude, holes, sketch = _disc_with_two_holes()
    body_id = extrude["id"]

    def seam_vertex() -> int:
        part = get_part_or_404(part_id)
        body = compute_part_bodies(part, excluded_feature_ids_after(part, sketch["id"]))[body_id]
        return next(i for i, sig in enumerate(BodyVertexMeasurer(body).all()) if sig.position == pytest.approx((11.0, 0.0, 0.0)))

    url = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/convert-entities/vertex"
    old_index = seam_vertex()
    first = _json(client.post(url, json={"body_id": body_id, "vertex_index": old_index}))
    assert client.delete(f"/sketch/sketches/{base['sketch_id']}/circles/{holes['A']['id']}").status_code == 200
    new_index = seam_vertex()
    assert new_index != old_index
    again = _json(client.post(url, json={"body_id": body_id, "vertex_index": new_index}))
    assert again["id"] == first["id"]
    assert len(all_sketches()[sketch["sketch_id"]].external_references) == 1


def test_converting_a_rim_renumbered_and_moved_upstream_answers_with_its_centre_where_the_rim_is_now():
    """5b, found by its review: the reused centre and its Circle are brought to where the rim is now before the convert answers (a refresh runs first),
    not left where the last listing put them. Hole B is moved to x = 10 and resized to r 4 as well as renumbered, with no listing in between."""
    part_id, base, extrude, holes, sketch = _disc_with_two_holes()
    body_id = extrude["id"]
    first = _convert_edge(part_id, sketch, body_id, _bottom_rim_at(part_id, body_id, sketch, 8.0))["circle"]
    assert client.delete(f"/sketch/sketches/{base['sketch_id']}/circles/{holes['A']['id']}").status_code == 200
    _move_base_circle(base, holes["B"]["center_point_id"], holes["B"]["radius_point_id"], 10.0, 0.0, 4.0)
    new_index = _bottom_rim_at(part_id, body_id, sketch, 10.0, radius=4.0)

    again = _convert_edge(part_id, sketch, body_id, new_index)
    assert again["circle"]["id"] == first["id"] and again["center_point"]["id"] == first["center_point_id"]
    assert (again["center_point"]["x"], again["center_point"]["y"]) == pytest.approx((10.0, 0.0))
    assert again["circle"]["radius"] == pytest.approx(4.0)
    points = _points(sketch)
    assert _xy(points, first["center_point_id"]) == pytest.approx((10.0, 0.0)) and _radius_of(points, first) == pytest.approx(4.0)
    assert len(all_sketches()[sketch["sketch_id"]].external_references) == 1


def _count_refreshes(monkeypatch) -> list:
    import app.document.router as router_module

    calls = []
    real = router_module.refresh_external_references

    def counting(*args, **kwargs):
        calls.append(1)
        return real(*args, **kwargs)

    monkeypatch.setattr(router_module, "refresh_external_references", counting)
    return calls


def test_a_potentially_moved_reference_does_not_make_every_convert_refresh(monkeypatch):
    """5b's refresh-first runs only when a stored index or position is out of date: a potentially-moved binding keeps its old signature until it is
    confirmed, so it never takes the decision's fast path, and counting that as out of date refreshed on every pick (found by the review)."""
    part_id, extrude, sketch, circle, reshape = _rim_filleted_upstream()
    obj = all_sketches()[sketch["sketch_id"]]
    centre_id = circle["center_point_id"]
    obj.external_references[centre_id] = dataclasses.replace(obj.external_references[centre_id], lineage=None)
    reshape()
    assert _feature(part_id, sketch["id"])["moved_reference_point_ids"] == [centre_id]
    calls = _count_refreshes(monkeypatch)
    index = obj.external_references[centre_id].vertex_index
    for _ in range(2):
        again = _convert_edge(part_id, sketch, extrude["id"], index)
        assert again["circle"]["id"] == circle["id"]
    assert calls == []


def test_a_malformed_pick_refuses_before_refreshing_anything(monkeypatch):
    """A pick the route refuses on its own payload (no such edge or vertex, a degenerate edge) leaves the Sketch as it was, even with a stored reference
    out of date; the refresh-first runs only once the pick is known good."""
    part_id, base, extrude, holes, sketch = _disc_with_two_holes()
    body_id = extrude["id"]
    old_index = _bottom_rim_at(part_id, body_id, sketch, 8.0)
    first = _convert_edge(part_id, sketch, body_id, old_index)["circle"]
    assert client.delete(f"/sketch/sketches/{base['sketch_id']}/circles/{holes['A']['id']}").status_code == 200
    calls = _count_refreshes(monkeypatch)
    convert = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/convert-entities"
    assert client.post(f"{convert}/edge", json={"body_id": body_id, "edge_index": 9999}).status_code == 422
    assert client.post(f"{convert}/vertex", json={"body_id": body_id, "vertex_index": 9999}).status_code == 422
    reference = f"/document/parts/{part_id}/features/sketch/{sketch['id']}/external-references"
    assert client.post(reference, json={"body_id": body_id, "vertex_index": 9999}).status_code == 422
    assert calls == []
    assert all_sketches()[sketch["sketch_id"]].external_references[first["center_point_id"]].vertex_index == old_index
