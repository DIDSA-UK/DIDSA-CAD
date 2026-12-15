"""Real-OCCT tests for `LoftFeature`'s full router/HTTP surface -
`docs/gear-design/04-helical-herringbone-loft.md` (4b). Structurally
mirrors `test_stage_h_sweep.py`'s own shape (a Feature lofting/sweeping
existing Sketch Profile(s), not gear-specific) - see that file for the same
helper-function conventions this reuses.
"""

import math

from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_sketch_part_origin import user_lines

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


# --- Helpers -----------------------------------------------------------------


def _create_part(name: str = "Part 1") -> dict:
    response = client.post("/document/parts", json={"name": name})
    assert response.status_code == 201
    return response.json()


def _mesh(part_id: str) -> list[dict]:
    response = client.get(f"/document/parts/{part_id}/mesh")
    assert response.status_code == 200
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


def _add_polygon(sketch_id: str, points: list[tuple[float, float]]) -> list[dict]:
    corners = [_add_point(sketch_id, x, y) for x, y in points]
    lines = []
    for a, b in zip(corners, corners[1:] + corners[:1]):
        lines.append(_add_line(sketch_id, a["id"], b["id"]))
    return corners


def _square_sketch(part_id: str, *, plane: str = "XY", size: float = 10.0, center: tuple[float, float] = (0, 0)) -> dict:
    feature = _create_sketch_feature(part_id, plane)
    cx, cy = center
    h = size / 2
    _add_polygon(feature["sketch_id"], [(cx - h, cy - h), (cx + h, cy - h), (cx + h, cy + h), (cx - h, cy + h)])
    return feature


def _profile_ref(sketch_id: str, entity_id: str, entity_type: str = "line") -> dict:
    return {"sketch_id": sketch_id, "entity_type": entity_type, "entity_id": entity_id}


def _section(
    sketch_feature: dict,
    *,
    reference_point_id: str | None = None,
    alignment_point_id: str | None = None,
) -> dict:
    section = {"sketch_feature_id": sketch_feature["id"]}
    if reference_point_id is not None:
        section["reference_point"] = _profile_ref(sketch_feature["sketch_id"], reference_point_id, "point")
    if alignment_point_id is not None:
        section["alignment_point"] = _profile_ref(sketch_feature["sketch_id"], alignment_point_id, "point")
    return section


def _create_loft(part_id: str, sections: list[dict], **overrides) -> dict:
    payload = {"sections": sections, "mode": "boss"}
    payload.update(overrides)
    return client.post(f"/document/parts/{part_id}/loft-features", json=payload)


def _move_sketch_feature_up(part_id: str, sketch_feature: dict, height: float) -> dict:
    """A second square/hexagon Sketch, offset `height` along Z, via a
    `CreatePlaneFeature` (`OFFSET_FACE` from the fixed XY plane) - the
    standard way any Feature in this codebase puts a Sketch at a real 3D
    height above another one."""
    response = client.post(
        f"/document/parts/{part_id}/create-plane-features",
        json={
            "plane_type": "offset_face",
            "face_refs": [{"face_ref": None, "fixed_plane": "XY", "plane_feature_id": None}],
            "offset": height,
        },
    )
    assert response.status_code == 201, response.json()
    return response.json()


# --- Basic construction --------------------------------------------------


def test_loft_between_two_squares_produces_one_solid_body():
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    # top sketch anchored to the offset plane requires plane_feature_id -
    # app.document.router's SketchFeatureCreate needs plane_feature_id, not
    # a fixed plane, for a custom-plane Sketch.
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    assert top_response.status_code == 201, top_response.json()
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])

    response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert response.status_code == 201, response.json()
    body = response.json()
    assert body["type"] == "loft"
    assert body["warnings"] == []

    mesh = _mesh(part["id"])
    assert len(mesh) == 1
    vertices = mesh[0]["mesh"]["vertices"]
    z_values = sorted({round(z, 3) for _, _, z in vertices})
    assert z_values[0] == 0.0
    assert z_values[-1] == 8.0
    # A straight prism between two identical 10x10 squares 8mm apart -
    # volume should be exactly 10*10*8 = 800 (known volume check, not just
    # "it runs").
    from OCC.Core.BRepGProp import brepgprop
    from OCC.Core.GProp import GProp_GProps

    from app.document.store import get_part_or_404
    from app.document.extrude import compute_part_bodies

    real_part = get_part_or_404(part["id"])
    bodies = compute_part_bodies(real_part)
    (solid,) = bodies.values()
    props = GProp_GProps()
    brepgprop.VolumeProperties(solid, props)
    assert abs(props.Mass() - 800.0) < 1.0


def test_loft_between_square_and_hexagon_produces_valid_geometry():
    """A genuinely dissimilar-profile Loft (4b's own "not simply rotated
    copies of the same profile" case) - a real, non-degenerate solid whose
    bounding box spans both profiles' own extents."""
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    plane = _move_sketch_feature_up(part["id"], bottom, 6.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    assert top_response.status_code == 201, top_response.json()
    top = top_response.json()
    hex_points = [(6 * math.cos(2 * math.pi * i / 6), 6 * math.sin(2 * math.pi * i / 6)) for i in range(6)]
    _add_polygon(top["sketch_id"], hex_points)

    response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert response.status_code == 201, response.json()

    mesh = _mesh(part["id"])
    vertices = mesh[0]["mesh"]["vertices"]
    assert len(vertices) > 0
    z_values = sorted({round(z, 3) for _, _, z in vertices})
    assert z_values[0] == 0.0
    assert z_values[-1] == 6.0
    max_radius = max(math.hypot(x, y) for x, y, z in vertices)
    # Square's own corner radius (10/sqrt(2) ~= 7.07) is the widest point of
    # either profile - the loft shouldn't wildly overshoot it.
    assert max_radius < 8.0


# --- reference_point alignment -------------------------------------------


def _rectangle_sketch(part_id: str, *, plane: str | None = None, plane_feature_id: str | None = None) -> tuple[dict, list[dict]]:
    """A 10x4 rectangle (asymmetric aspect ratio - only 180deg rotational
    symmetry, unlike a square's 90deg symmetry) - the "genuinely dissimilar
    reference angle" alignment test below needs a shape where rotating by
    an arbitrary angle actually changes the resulting point set."""
    if plane_feature_id is not None:
        response = client.post(
            f"/document/parts/{part_id}/features/sketch", json={"plane_feature_id": plane_feature_id}
        )
    else:
        response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": plane or "XY"})
    assert response.status_code == 201, response.json()
    feature = response.json()
    corners = _add_polygon(feature["sketch_id"], [(-5, -2), (5, -2), (5, 2), (-5, 2)])
    return feature, corners


def test_reference_point_alignment_changes_the_lofted_geometry():
    """Two lofts between the exact same pair of rectangles (identical
    coordinates in both runs, only translated up in Z for the top section)
    - the only difference between the two runs is whether `reference_point`
    is set at all. With no `reference_point`, `ThruSections`' own default
    correspondence applies to two coordinate-identical wires unmodified
    (effectively a straight prism). With a `reference_point` naming one
    corner on the bottom and a *different* corner on the top, the top
    section is rotated about its own local origin so its own reference
    point's local angle matches the bottom's - a real, non-trivial rotation
    for a rectangle (no 90deg symmetry the way a square has), so the two
    lofts must differ - confirming the alignment transform is actually
    applied, not a silent no-op."""

    def _build(part_name: str, *, use_reference_points: bool) -> list[tuple[float, float, float]]:
        part = _create_part(part_name)
        bottom, bottom_corners = _rectangle_sketch(part["id"], plane="XY")
        plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
        top, top_corners = _rectangle_sketch(part["id"], plane_feature_id=plane["id"])
        if use_reference_points:
            # bottom_corners[0] = (-5, -2) (local angle ~201.8deg);
            # top_corners[1] = (5, -2) (local angle ~-21.8deg) - genuinely
            # different local angles.
            sections = [
                _section(bottom, reference_point_id=bottom_corners[0]["id"]),
                _section(top, reference_point_id=top_corners[1]["id"]),
            ]
        else:
            sections = [_section(bottom), _section(top)]
        response = _create_loft(part["id"], sections)
        assert response.status_code == 201, response.json()
        return _mesh(part["id"])[0]["mesh"]["vertices"]

    unaligned_vertices = _build("Unaligned", use_reference_points=False)
    aligned_vertices = _build("Aligned", use_reference_points=True)
    assert aligned_vertices != unaligned_vertices


# --- Validation ------------------------------------------------------------


def test_loft_requires_at_least_two_sections():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    response = _create_loft(part["id"], [_section(bottom)])
    assert response.status_code == 422


def test_loft_rejects_a_profile_with_holes():
    part = _create_part()
    bottom = _create_sketch_feature(part["id"], "XY")
    center = _add_point(bottom["sketch_id"], 0.0, 0.0)
    outer_edge = _add_point(bottom["sketch_id"], 5.0, 0.0)
    inner_edge = _add_point(bottom["sketch_id"], 2.0, 0.0)
    client.post(
        f"/sketch/sketches/{bottom['sketch_id']}/circles",
        json={"center_point_id": center["id"], "radius_point_id": outer_edge["id"]},
    )
    client.post(
        f"/sketch/sketches/{bottom['sketch_id']}/circles",
        json={"center_point_id": center["id"], "radius_point_id": inner_edge["id"]},
    )
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])

    response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "invalid_loft_section"


def test_loft_rejects_a_sketch_feature_id_that_does_not_exist():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    response = _create_loft(
        part["id"], [_section(bottom), {"sketch_feature_id": "does-not-exist"}]
    )
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "invalid_loft_section"


# --- Composability: Boss/Cut, and being a valid target/source for other Features --


def test_cut_loft_requires_a_target_body():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    response = _create_loft(part["id"], [_section(bottom), _section(top)], mode="cut")
    assert response.status_code == 422


def test_update_loft_feature_changing_ruled_updates_the_response():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    create_response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert create_response.status_code == 201, create_response.json()
    feature_id = create_response.json()["id"]

    patch_response = client.patch(
        f"/document/parts/{part['id']}/loft-features/{feature_id}", json={"ruled": True}
    )
    assert patch_response.status_code == 200, patch_response.json()
    assert patch_response.json()["ruled"] is True


def test_update_loft_feature_rejects_an_invalid_change():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    create_response = _create_loft(part["id"], [_section(bottom), _section(top)])
    feature_id = create_response.json()["id"]

    patch_response = client.patch(
        f"/document/parts/{part['id']}/loft-features/{feature_id}", json={"sections": []}
    )
    assert patch_response.status_code == 422
    assert _mesh(part["id"])[0]["mesh"]["vertices"]


def test_step_export_succeeds_for_a_loft_body():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert response.status_code == 201, response.json()

    export_response = client.get(f"/document/parts/{part['id']}/export/step")
    assert export_response.status_code == 200
    assert len(export_response.content) > 1000
    assert b"ISO-10303-21" in export_response.content


def test_native_export_import_round_trips_a_loft_feature():
    from app.document.store import get_document, replace_document
    from app.sketch.store import all_sketches, replace_all_sketches

    saved_document = get_document()
    saved_sketches = dict(all_sketches())
    try:
        part = _create_part("Native Loft Test")
        bottom = _square_sketch(part["id"])
        plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
        top_response = client.post(
            f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
        )
        top = top_response.json()
        _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
        loft_response = _create_loft(part["id"], [_section(bottom), _section(top)])
        assert loft_response.status_code == 201, loft_response.json()
        feature_id = loft_response.json()["id"]
        vertices_before = _mesh(part["id"])[0]["mesh"]["vertices"]

        export_response = client.get("/document/export/native")
        assert export_response.status_code == 200
        exported = export_response.json()
        loft_dicts = [f for p in exported["document"]["parts"] for f in p["features"] if f["type"] == "loft"]
        assert any(f["id"] == feature_id for f in loft_dicts)

        import_response = client.post("/document/import/native", json=exported)
        assert import_response.status_code == 200, import_response.json()

        refetch_response = client.get(f"/document/parts/{part['id']}")
        assert refetch_response.status_code == 200
        vertices_after = _mesh(part["id"])[0]["mesh"]["vertices"]
        assert vertices_after == vertices_before
    finally:
        replace_document(saved_document)
        replace_all_sketches(saved_sketches)


def test_loft_body_can_be_cut_afterward_via_a_new_sketch():
    """`00-conventions.md`'s "downstream Features already work on any gear
    Body" claim, generalized: exercised here for a plain Loft Body."""
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    loft_response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert loft_response.status_code == 201, loft_response.json()
    loft_body_id = _mesh(part["id"])[0]["body_id"]

    sketch_response = client.post(f"/document/parts/{part['id']}/features/sketch", json={"plane": "XY"})
    assert sketch_response.status_code == 201
    sketch_id = sketch_response.json()["sketch_id"]
    center = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": 0.0, "y": 0.0})
    radius_point = client.post(f"/sketch/sketches/{sketch_id}/points", json={"x": 1.0, "y": 0.0})
    client.post(
        f"/sketch/sketches/{sketch_id}/circles",
        json={"center_point_id": center.json()["id"], "radius_point_id": radius_point.json()["id"]},
    )

    cut_response = client.post(
        f"/document/parts/{part['id']}/extrude-features",
        json={
            "sketch_feature_id": sketch_response.json()["id"],
            "extrude_type": "cut",
            "start_distance": -1.0,
            "end_distance": 10.0,
            "target_body_ids": [loft_body_id],
        },
    )
    assert cut_response.status_code == 201, cut_response.json()
    mesh = _mesh(part["id"])
    assert len(mesh) == 1


# --- Thin/open-chain loft (`thickness`) -------------------------------------
#
# A second, later addition alongside the closed-profile solid loft tested
# above - lofts between open chains instead of closed profiles, thickening
# the resulting lofted shell into a solid (see app.document.loft's own
# module docstring). Same real-OCCT-required status as every test above.


def _open_line_sketch(
    part_id: str, points: list[tuple[float, float]], *, plane: str | None = None, plane_feature_id: str | None = None
) -> dict:
    """A deliberately *unclosed* polyline (no wrap-around line back to the
    first point) - the open-chain counterpart to `_square_sketch`/
    `_add_polygon` above."""
    if plane_feature_id is not None:
        response = client.post(
            f"/document/parts/{part_id}/features/sketch", json={"plane_feature_id": plane_feature_id}
        )
    else:
        response = client.post(f"/document/parts/{part_id}/features/sketch", json={"plane": plane or "XY"})
    assert response.status_code == 201, response.json()
    feature = response.json()
    corners = [_add_point(feature["sketch_id"], x, y) for x, y in points]
    for a, b in zip(corners, corners[1:]):
        _add_line(feature["sketch_id"], a["id"], b["id"])
    return feature


def test_loft_between_two_open_lines_with_thickness_produces_a_solid():
    """Two identical single-segment open chains, directly stacked 8mm apart
    in Z, loft into a single flat 10x8 rectangular face (no cross-section
    area of its own - an open chain, unlike a closed Profile, has none)
    which `thickness=1.0` then thickens into a real box - known volume
    10 * 8 * 1 = 80, the open-chain counterpart to `test_loft_between_two_
    squares_produces_one_solid_body`'s own known-volume check above."""
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])

    response = _create_loft(part["id"], [_section(bottom), _section(top)], thickness=1.0)
    assert response.status_code == 201, response.json()
    body = response.json()
    assert body["type"] == "loft"
    assert body["thickness"] == 1.0

    from OCC.Core.BRepGProp import brepgprop
    from OCC.Core.GProp import GProp_GProps

    from app.document.extrude import compute_part_bodies
    from app.document.store import get_part_or_404

    real_part = get_part_or_404(part["id"])
    bodies = compute_part_bodies(real_part)
    (solid,) = bodies.values()
    props = GProp_GProps()
    brepgprop.VolumeProperties(solid, props)
    assert abs(props.Mass() - 80.0) < 1.0


def test_loft_negative_thickness_flips_direction_and_still_succeeds():
    """`thickness`'s sign only picks which side of the lofted shell the
    material is added to (see `app.document.loft.resolve_loft_from_bodies`'s
    own docstring) - a negative value is not itself an error the way 0 is
    (`test_loft_thickness_zero_is_rejected` below)."""
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])

    response = _create_loft(part["id"], [_section(bottom), _section(top)], thickness=-1.0)
    assert response.status_code == 201, response.json()
    assert response.json()["thickness"] == -1.0


def test_loft_thickness_zero_is_rejected():
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])

    response = _create_loft(part["id"], [_section(bottom), _section(top)], thickness=0.0)
    assert response.status_code == 400


def test_loft_open_chain_sections_without_thickness_are_rejected():
    """Without `thickness` set, `_resolve_closed_section` (the original
    closed-profile path) still runs, and an open chain has no closed
    Profile for it to find - confirms omitting `thickness` doesn't silently
    fall back to treating open sections as loftable solid cross-sections."""
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])

    response = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "invalid_loft_section"


def test_loft_rejects_a_sketch_with_multiple_disjoint_open_chains():
    """Two unconnected line segments in the same Sketch - `detect_open_
    chain` reports `MULTIPLE_CHAINS` rather than picking one arbitrarily,
    since a Loft section needs exactly one chain to loft."""
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    extra_a = _add_point(bottom["sketch_id"], -5.0, 5.0)
    extra_b = _add_point(bottom["sketch_id"], 5.0, 5.0)
    _add_line(bottom["sketch_id"], extra_a["id"], extra_b["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])

    response = _create_loft(part["id"], [_section(bottom), _section(top)], thickness=1.0)
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "invalid_loft_section"


def test_update_loft_feature_can_change_thickness():
    part = _create_part()
    bottom = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane="XY")
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = _open_line_sketch(part["id"], [(-5.0, 0.0), (5.0, 0.0)], plane_feature_id=plane["id"])
    create_response = _create_loft(part["id"], [_section(bottom), _section(top)], thickness=1.0)
    assert create_response.status_code == 201, create_response.json()
    feature_id = create_response.json()["id"]

    patch_response = client.patch(
        f"/document/parts/{part['id']}/loft-features/{feature_id}", json={"thickness": 2.0}
    )
    assert patch_response.status_code == 200, patch_response.json()
    assert patch_response.json()["thickness"] == 2.0


# --- Vertex-to-vertex alignment + guide curves (`alignment_point`/`guide_curves`) ---
#
# `alignment_point` is the unguided "line the sections up" translation (see
# app.document.loft._apply_alignment_point_translation); guide curves shape the
# surface instead (app.document.loft_gordon) and never move a section.


def _guide_curve_xz(part_id: str, start: tuple[float, float], end: tuple[float, float]) -> dict:
    """A single Line on the fixed XZ plane - `Plane.XZ`'s own basis has
    `x_axis=(-1,0,0)`, `y_axis=(0,0,1)` (`app.document.plane_geometry.
    _PLANE_BASIS`), so a local `(lx, ly)` point embeds to world
    `(-lx, 0, ly)` - `start`/`end` are given here directly in *world*
    `(x, z)` for this helper's own callers' readability, negated before
    being sent as this Sketch's own local `(x, y)`."""
    feature = _create_sketch_feature(part_id, "XZ")
    sx, sz = start
    ex, ez = end
    a = _add_point(feature["sketch_id"], -sx, sz)
    b = _add_point(feature["sketch_id"], -ex, ez)
    line = _add_line(feature["sketch_id"], a["id"], b["id"])
    return {"sketch_id": feature["sketch_id"], "entity_id": line["id"]}


def _guide_curve_ref(guide: dict) -> dict:
    return {"sketch_id": guide["sketch_id"], "entity_type": "line", "entity_id": guide["entity_id"]}


def test_alignment_point_straightens_an_offset_loft():
    """Two same-size, same-shape squares - the top one shifted +10 in its
    own local X compared to the bottom (so an unaligned loft between them
    is a slanted parallelepiped) - each with an `alignment_point` at its
    own "same" corner (the bottom's own `(-5,-5)`, the top's own shifted
    `(5,-5)` - the same relative corner of an otherwise-identical square).
    With no guide curve, `_apply_alignment_point_translation` slides the
    top section so its `alignment_point` matches the bottom's own world
    position (projected into the top's own plane) - this cancels the
    deliberate +10 local-X offset exactly, producing a dead-straight
    10x10x8 prism instead of a slanted one.

    Checked via each mesh vertex's own X coordinate rather than volume - a
    slanted prism between two congruent, only-translated squares has the
    *same* volume as a straight one (Cavalieri's principle), so volume
    alone can't tell the aligned and unaligned cases apart the way
    `test_loft_between_two_squares_produces_one_solid_body`'s own check
    can for a simpler case."""

    def _build(part_name: str, *, use_alignment_points: bool) -> list[tuple[float, float, float]]:
        part = _create_part(part_name)
        bottom = _create_sketch_feature(part["id"], "XY")
        bottom_corners = _add_polygon(bottom["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
        plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
        top_response = client.post(
            f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
        )
        assert top_response.status_code == 201, top_response.json()
        top = top_response.json()
        top_corners = _add_polygon(top["sketch_id"], [(5, -5), (15, -5), (15, 5), (5, 5)])

        if use_alignment_points:
            sections = [
                _section(bottom, alignment_point_id=bottom_corners[0]["id"]),
                _section(top, alignment_point_id=top_corners[0]["id"]),
            ]
        else:
            sections = [_section(bottom), _section(top)]
        response = _create_loft(part["id"], sections)
        assert response.status_code == 201, response.json()
        return _mesh(part["id"])[0]["mesh"]["vertices"]

    aligned_vertices = _build("Aligned", use_alignment_points=True)
    unaligned_vertices = _build("Unaligned", use_alignment_points=False)

    aligned_max_x = max(x for x, _y, _z in aligned_vertices)
    aligned_min_x = min(x for x, _y, _z in aligned_vertices)
    assert aligned_max_x <= 5.0 + 1e-6
    assert aligned_min_x >= -5.0 - 1e-6

    unaligned_max_x = max(x for x, _y, _z in unaligned_vertices)
    assert unaligned_max_x > 5.0 + 1e-6


def _guide_chain_xz(part_id: str, world_points: list[tuple[float, float]]) -> list[dict]:
    """A chain of connected Lines in one XZ Sketch through the given world `(x, z)` points (see
    `_guide_curve_xz` for the plane's local-vs-world mapping): one guide, as a list of refs."""
    feature = _create_sketch_feature(part_id, "XZ")
    points = [_add_point(feature["sketch_id"], -x, z) for x, z in world_points]
    refs = []
    for a, b in zip(points, points[1:]):
        line = _add_line(feature["sketch_id"], a["id"], b["id"])
        refs.append(_guide_curve_ref({"sketch_id": feature["sketch_id"], "entity_id": line["id"]}))
    return refs


def _two_squares(part_id: str) -> tuple[dict, dict]:
    bottom = _square_sketch(part_id, size=10.0)
    plane = _move_sketch_feature_up(part_id, bottom, 8.0)
    top_response = client.post(
        f"/document/parts/{part_id}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    assert top_response.status_code == 201, top_response.json()
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    return bottom, top


def test_guide_curve_reshapes_the_loft_instead_of_moving_sections():
    """Replaces the old "slides each section along the rail" test. A guide bulging out through the
    middle of the right-hand edge of both squares (a two-line chain in the XZ plane, reaching x=8
    at mid-height) pushes the side wall out: the sections stay exactly where they were (the z=0 and
    z=8 layers still span x -5..5) and the loft bulges past x=5 in between. No `alignment_point`
    is needed any more."""
    part = _create_part()
    bottom, top = _two_squares(part["id"])
    guide = _guide_chain_xz(part["id"], [(5.0, 0.0), (8.0, 4.0), (5.0, 8.0)])

    response = _create_loft(part["id"], [_section(bottom), _section(top)], guide_curves=[guide])
    assert response.status_code == 201, response.json()
    assert response.json()["warnings"] == []
    assert [[ref["entity_id"] for ref in chain] for chain in response.json()["guide_curves"]] == [
        [ref["entity_id"] for ref in guide]
    ]

    vertices = _mesh(part["id"])[0]["mesh"]["vertices"]
    bottom_layer_x = [x for x, _y, z in vertices if abs(z) < 1e-6]
    top_layer_x = [x for x, _y, z in vertices if abs(z - 8.0) < 1e-6]
    assert abs(max(bottom_layer_x) - 5.0) < 1e-3 and abs(min(bottom_layer_x) + 5.0) < 1e-3
    assert abs(max(top_layer_x) - 5.0) < 1e-3 and abs(min(top_layer_x) + 5.0) < 1e-3
    assert max(x for x, _y, _z in vertices) > 7.0
    assert _volume(part["id"]) > 800.0


def test_guide_curve_needs_no_alignment_point_on_any_section():
    part = _create_part()
    bottom, top = _two_squares(part["id"])
    guide = _guide_chain_xz(part["id"], [(5.0, 0.0), (7.0, 4.0), (5.0, 8.0)])
    response = _create_loft(part["id"], [_section(bottom), _section(top)], guide_curves=[guide])
    assert response.status_code == 201, response.json()


def test_vertex_to_vertex_alignment_requires_first_section_alignment_point():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    top_corners = _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])

    response = _create_loft(
        part["id"],
        [_section(bottom), _section(top, alignment_point_id=top_corners[0]["id"])],
    )
    assert response.status_code == 422
    assert response.json()["detail"]["type"] == "invalid_loft_section"


def test_guide_curve_refs_rejects_a_point_entity_type():
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    guide_sketch = _create_sketch_feature(part["id"], "XZ")
    point = _add_point(guide_sketch["sketch_id"], 0.0, 0.0)

    response = _create_loft(
        part["id"],
        [_section(bottom), _section(top)],
        guide_curves=[
            [{"sketch_id": guide_sketch["sketch_id"], "entity_type": "point", "entity_id": point["id"]}]
        ],
    )
    assert response.status_code == 422


def test_update_loft_feature_can_clear_guide_curves():
    part = _create_part()
    bottom, top = _two_squares(part["id"])
    guide = _guide_chain_xz(part["id"], [(5.0, 0.0), (7.0, 4.0), (5.0, 8.0)])

    create_response = _create_loft(part["id"], [_section(bottom), _section(top)], guide_curves=[guide])
    assert create_response.status_code == 201, create_response.json()
    feature_id = create_response.json()["id"]
    assert len(create_response.json()["guide_curves"]) == 1

    patch_response = client.patch(
        f"/document/parts/{part['id']}/loft-features/{feature_id}", json={"guide_curves": []}
    )
    assert patch_response.status_code == 200, patch_response.json()
    assert patch_response.json()["guide_curves"] == []


# --- seam / direction / auto-align ---------------------------------------


def _volume(part_id: str) -> float:
    from OCC.Core.BRepGProp import brepgprop
    from OCC.Core.GProp import GProp_GProps

    from app.document.extrude import compute_part_bodies
    from app.document.store import get_part_or_404

    (solid,) = compute_part_bodies(get_part_or_404(part_id)).values()
    props = GProp_GProps()
    # Adaptive integration: the default Gauss order is only ~1% accurate on a few-knot B-spline face.
    brepgprop.VolumeProperties(solid, props, 1e-6)
    return props.Mass()


def _square_to_circle_loft(*, seam_param: float | None = None, reverse: bool = False, auto_align: bool = True, monkeypatch=None):
    """A 10x10 square (first corner at (-5, -5)) lofted 8mm up to a radius-4 circle - the dissimilar
    case where a start vertex that is off by a corner twists the loft."""
    import app.document.loft as loft_module

    if not auto_align:
        monkeypatch.setattr(loft_module, "_wants_auto_align", lambda entry: False)
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    assert top_response.status_code == 201, top_response.json()
    top = top_response.json()
    center = _add_point(top["sketch_id"], 0, 0)
    rim = _add_point(top["sketch_id"], 4, 0)
    circle = client.post(
        f"/sketch/sketches/{top['sketch_id']}/circles",
        json={"center_point_id": center["id"], "radius_point_id": rim["id"]},
    )
    assert circle.status_code == 201, circle.json()
    top_section = _section(top)
    if seam_param is not None:
        top_section["seam_param"] = seam_param
    if reverse:
        top_section["reverse"] = True
    response = _create_loft(part["id"], [_section(bottom), top_section])
    return part, response


def test_square_to_circle_loft_auto_aligns_the_circle_start_to_a_square_corner(monkeypatch):
    """OCCT's own default start-vertex search leaves the circle's seam half a corner off (a 45 degree
    twist), which loses a measurable amount of volume against the untwisted loft."""
    part, response = _square_to_circle_loft(monkeypatch=monkeypatch)
    assert response.status_code == 201, response.json()
    aligned = _volume(part["id"])

    plain_part, plain = _square_to_circle_loft(auto_align=False, monkeypatch=monkeypatch)
    assert plain.status_code == 201, plain.json()
    twisted = _volume(plain_part["id"])

    assert aligned > twisted + 20.0
    # The automatic choice is the best of the explicit seams: the corner at (-5, -5) is 5/8 of the way
    # round the circle from its own start.
    best_part, best = _square_to_circle_loft(seam_param=0.625, auto_align=False, monkeypatch=monkeypatch)
    assert best.status_code == 201, best.json()
    assert abs(aligned - _volume(best_part["id"])) < 0.5


def test_explicit_seam_param_moves_where_the_circle_section_starts(monkeypatch):
    start_part, start = _square_to_circle_loft(seam_param=0.0, auto_align=False, monkeypatch=monkeypatch)
    corner_part, corner = _square_to_circle_loft(seam_param=0.625, auto_align=False, monkeypatch=monkeypatch)
    assert start.status_code == 201 and corner.status_code == 201
    assert _volume(corner_part["id"]) > _volume(start_part["id"]) + 100.0


def test_reverse_flips_the_section_direction_and_still_lofts(monkeypatch):
    forward_part, forward = _square_to_circle_loft(seam_param=0.625, auto_align=False, monkeypatch=monkeypatch)
    reversed_part, flipped = _square_to_circle_loft(
        seam_param=0.625, reverse=True, auto_align=False, monkeypatch=monkeypatch
    )
    assert forward.status_code == 201 and flipped.status_code == 201
    assert _volume(reversed_part["id"]) < _volume(forward_part["id"]) - 50.0


def test_seam_and_reverse_round_trip_through_the_api_and_native_format():
    from app.document.models import LoftSection
    from app.document.native_format import _loft_section_from_dict, _loft_section_to_dict

    section = LoftSection(sketch_feature_id="s1", seam_param=0.25, reverse=True)
    assert _loft_section_from_dict(_loft_section_to_dict(section)) == section
    # Files saved before these fields existed still load, as automatic and forward.
    legacy = _loft_section_from_dict({"sketch_feature_id": "s1"})
    assert legacy.seam_param is None and legacy.reverse is False


def test_seam_param_outside_zero_to_one_is_rejected():
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    response = _create_loft(part["id"], [_section(bottom), {**_section(bottom), "seam_param": 1.5}])
    assert response.status_code == 422


def test_seam_param_on_an_edge_section_is_rejected():
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    edge_section = {"edge_ref": {"body_id": "x", "kind": "edge", "index": 0}, "seam_param": 0.5}
    response = _create_loft(part["id"], [_section(bottom), edge_section])
    assert response.status_code in (400, 422)


def test_three_section_loft_square_circle_square_auto_aligns_each_pair():
    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    sections = [_section(bottom)]
    for height, kind in ((6.0, "circle"), (12.0, "square")):
        plane = _move_sketch_feature_up(part["id"], bottom, height)
        feature = client.post(
            f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
        ).json()
        if kind == "circle":
            center = _add_point(feature["sketch_id"], 0, 0)
            rim = _add_point(feature["sketch_id"], 4, 0)
            client.post(
                f"/sketch/sketches/{feature['sketch_id']}/circles",
                json={"center_point_id": center["id"], "radius_point_id": rim["id"]},
            )
        else:
            _add_polygon(feature["sketch_id"], [(5, 5), (-5, 5), (-5, -5), (5, -5)])  # other start, other direction
        sections.append(_section(feature))
    response = _create_loft(part["id"], sections)
    assert response.status_code == 201, response.json()
    assert _volume(part["id"]) > 700.0  # untwisted: well over the ~540 a half-corner twist loses


def test_thin_closed_square_to_circle_loft_builds_a_shell(monkeypatch):
    import app.document.loft as loft_module  # noqa: F401 - keep the auto-aligned default

    part = _create_part()
    bottom = _square_sketch(part["id"], size=10.0)
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    ).json()
    center = _add_point(top["sketch_id"], 0, 0)
    rim = _add_point(top["sketch_id"], 4, 0)
    client.post(
        f"/sketch/sketches/{top['sketch_id']}/circles",
        json={"center_point_id": center["id"], "radius_point_id": rim["id"]},
    )
    response = _create_loft(
        part["id"], [_section(bottom), _section(top)], thickness=0.5, thin_from_closed_profile=True
    )
    assert response.status_code == 201, response.json()
    assert _volume(part["id"]) > 0


def _triangle_to_circle(seam_param=None, monkeypatch=None, auto_align=True):
    import app.document.loft as loft_module

    if not auto_align:
        monkeypatch.setattr(loft_module, "_wants_auto_align", lambda entry: False)
    part = _create_part()
    bottom = _create_sketch_feature(part["id"])
    triangle = [(6 * math.cos(math.radians(-90 + 120 * i)), 6 * math.sin(math.radians(-90 + 120 * i))) for i in range(3)]
    _add_polygon(bottom["sketch_id"], triangle)
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    ).json()
    center = _add_point(top["sketch_id"], 0, 0)
    rim = _add_point(top["sketch_id"], 4, 0)
    client.post(
        f"/sketch/sketches/{top['sketch_id']}/circles",
        json={"center_point_id": center["id"], "radius_point_id": rim["id"]},
    )
    section = _section(top)
    if seam_param is not None:
        section["seam_param"] = seam_param
    response = _create_loft(part["id"], [_section(bottom), section])
    assert response.status_code == 201, response.json()
    return _volume(part["id"])


def test_triangle_to_circle_auto_alignment_is_as_good_as_the_best_explicit_seam(monkeypatch):
    """A triangle needs the circle cut into three equal arcs (not 180/90/90 degrees), and its start
    on a corner direction: the automatic result should match the best of a sweep of explicit seams."""
    automatic = _triangle_to_circle()
    best_explicit = max(_triangle_to_circle(k / 12, monkeypatch, auto_align=False) for k in range(12))
    # Within 1%, not 1 mm3: the Gordon surface blends differently between neighbouring start vertices
    # (the best explicit seam was 0.8% above the corner-aligned one), where ThruSections agreed to 0.3%.
    assert automatic >= best_explicit * 0.99
    default_search = _triangle_to_circle(None, monkeypatch, auto_align=False)
    assert automatic >= default_search * 0.995


def test_seam_handles_report_each_sections_profile_and_the_seam_in_force(monkeypatch):
    part, response = _square_to_circle_loft(monkeypatch=monkeypatch)
    assert response.status_code == 201, response.json()
    handles = client.get(f"/document/parts/{part['id']}/loft-features/{response.json()['id']}/seam-handles")
    assert handles.status_code == 200, handles.json()
    square, circle = handles.json()

    assert len(square["points"]) == 64 and len(circle["points"]) == 64
    assert square["points"][0][:2] == [-5.0, -5.0]  # the sketch's own first corner
    assert square["points"][0][2] == 0.0 and circle["points"][0][2] == 8.0
    # The bottom square is the reference; the circle's start was moved to match its corner.
    assert square["seam_param"] == 0.0 and square["auto"] is True
    assert abs(circle["seam_param"] - 0.625) < 1e-9 and circle["auto"] is True
    assert circle["reverse"] is False


def test_seam_handles_report_an_explicit_seam_as_not_automatic(monkeypatch):
    part, response = _square_to_circle_loft(seam_param=0.25, monkeypatch=monkeypatch)
    assert response.status_code == 201, response.json()
    handles = client.get(
        f"/document/parts/{part['id']}/loft-features/{response.json()['id']}/seam-handles"
    ).json()
    assert handles[1]["seam_param"] == 0.25 and handles[1]["auto"] is False


def test_a_sketch_with_two_loops_needs_a_profile_pick_and_lofts_the_picked_one():
    part = _create_part()
    bottom = _create_sketch_feature(part["id"])
    _add_polygon(bottom["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    _add_polygon(bottom["sketch_id"], [(20, 20), (30, 20), (30, 30), (20, 30)])
    plane = _move_sketch_feature_up(part["id"], bottom, 8.0)
    top = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    ).json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])

    ambiguous = _create_loft(part["id"], [_section(bottom), _section(top)])
    assert ambiguous.status_code >= 400
    assert "exactly one profile" in str(ambiguous.json())

    lines = user_lines(bottom["sketch_id"])  # not the axis lines, which start at the origin too
    points = {p["id"]: p for p in client.get(f"/sketch/sketches/{bottom['sketch_id']}/points").json()}
    near_origin = next(
        line
        for line in lines
        if abs(points[line["start_point_id"]]["x"]) <= 5 and abs(points[line["start_point_id"]]["y"]) <= 5
    )
    picked = {**_section(bottom), "profile_refs": [_profile_ref(bottom["sketch_id"], near_origin["id"])]}
    response = _create_loft(part["id"], [picked, _section(top)])
    assert response.status_code == 201, response.json()
    assert abs(_volume(part["id"]) - 800.0) < 1.0  # the 10x10 square, straight up 8mm


def test_update_loft_feature_explicit_null_thickness_turns_the_wall_off_and_omitting_keeps_it():
    """Between two closed squares a thin loft (`thin_from_closed_profile`) is a hollow tube. PATCHing `thickness: null` makes it solid again;
    a PATCH that does not mention `thickness` leaves the wall alone."""
    part = _create_part()
    bottom = _square_sketch(part["id"])
    plane = _move_sketch_feature_up(part["id"], bottom, 5.0)
    top_response = client.post(
        f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}
    )
    top = top_response.json()
    _add_polygon(top["sketch_id"], [(-5, -5), (5, -5), (5, 5), (-5, 5)])
    create_response = _create_loft(
        part["id"], [_section(bottom), _section(top)], thickness=1.0, thin_from_closed_profile=True
    )
    assert create_response.status_code == 201, create_response.json()
    assert create_response.json()["thickness"] == 1.0
    feature_id = create_response.json()["id"]
    url = f"/document/parts/{part['id']}/loft-features/{feature_id}"

    kept = client.patch(url, json={"ruled": True})
    assert kept.status_code == 200, kept.json()
    assert kept.json()["thickness"] == 1.0

    cleared = client.patch(url, json={"thickness": None})
    assert cleared.status_code == 200, cleared.json()
    assert cleared.json()["thickness"] is None


def test_loft_between_rectangles_of_different_proportions_does_not_twist():
    """A 160x50 rectangle lofted 25mm up to a 150x20 one (a dovetail foot, from the AI-eval dovetail sketch).
    Auto-alignment sampled each outline at equal arc-length fractions; the two outlines' corners sit at
    different fractions, so it moved the top section's start off a corner, the loft paired corners with
    mid-edge points, and the foot came out twisted and 19% too small. Two straight-edged outlines with as
    many corners are now paired corner to corner: every cross-section is the interpolated rectangle."""
    part = _create_part()
    bottom = _create_sketch_feature(part["id"])
    _add_polygon(bottom["sketch_id"], [(0, 0), (160, 0), (160, 50), (0, 50)])
    plane = _move_sketch_feature_up(part["id"], bottom, 25.0)
    top = client.post(f"/document/parts/{part['id']}/features/sketch", json={"plane_feature_id": plane["id"]}).json()
    _add_polygon(top["sketch_id"], [(5, 15), (155, 15), (155, 35), (5, 35)])

    response = _create_loft(part["id"], [_section(bottom), _section(top)])

    assert response.status_code == 201, response.json()
    # integral over 25mm of the interpolated rectangle's area
    expected = 25 * (160 * 50 + 150 * 20 + 4 * 155 * 35) / 6
    assert abs(_volume(part["id"]) - expected) < 1.0
