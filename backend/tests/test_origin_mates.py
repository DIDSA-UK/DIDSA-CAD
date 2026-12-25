"""O4 (`docs/origin-scope.md` section 8): the Origin in assembly mates.

A placed occurrence's Origin (`point_ref {fixed_point}`, `axis_ref {fixed_axis}`, `plane_ref {fixed_plane}`) and the assembly's own (the root
part's, `occurrence_id ""`) as mate sides; mate_suggest's AXIS kind; a Width whose side is an Origin plane; Mate to origin
(`POST .../occurrences/{id}/mate-to-origin`: three coincident Origin-plane mates, atomic, refused on a grounded component); and the Point
merge that used to absorb a Sketch Point a Mate names (O2's review, section 14)."""

from __future__ import annotations

import pytest

from app.document.mate_suggest import AXIS, CIRCLE, FLAT, OTHER, ROUND, SUGGEST_CONCENTRIC, suggest_type
from app.document.native_format import SCHEMA_VERSION
from tests.sketch3d_support import line as line_3d
from tests.sketch3d_support import point as point_3d
from tests.test_origin_refs import _TOL, _box, _cylinder, _face, _part, _point, _sketch, client
from tests.test_sketch_3d_feature import edited, new_sketch_3d, ref_3d


def _assembly(placements: dict[str, tuple[str, tuple, tuple, float]], root_builder=None, fixed: frozenset[str] = frozenset()) -> str:
    """A root Part placing `{occurrence id: (part id, translation, rotation axis, angle)}`; `fixed` names the grounded ones.
    `root_builder(root_id)` adds the root's own content first."""
    root_id = _part()
    if root_builder is not None:
        root_builder(root_id)
    root = client.get("/document/export/native", params={"part_id": root_id}).json()
    parts, sketches, seen = [root["document"]["parts"][0]], list(root["sketches"]), set()
    occurrences = []
    for occurrence_id, (part_id, translation, axis, angle) in placements.items():
        occurrences.append(
            {
                "id": occurrence_id,
                "external_ref": f"parts/{part_id}.didsa",
                "resolved_part_id": part_id,
                "name_override": None,
                "transform": {"translation": list(translation), "rotation_axis": list(axis), "rotation_angle_degrees": angle},
                "suppressed": False,
                "hidden": False,
                "fixed": occurrence_id in fixed,
            }
        )
        if part_id not in seen:
            seen.add(part_id)
            exported = client.get("/document/export/native", params={"part_id": part_id}).json()
            parts.append(exported["document"]["parts"][0])
            sketches.extend(exported["sketches"])
    parts[0]["occurrences"] = occurrences
    payload = {"schema_version": SCHEMA_VERSION, "document": {"id": "origin-mates-o4", "root_part_id": root_id, "parts": parts}, "sketches": sketches}
    response = client.post("/document/import/native", json=payload)
    assert response.status_code == 200, response.text
    return root_id


def _mate(root_id: str, mate_type: str, first: dict, second: dict, solve: str | None = "group", **extra):
    return client.post(
        f"/document/parts/{root_id}/mates", params={"solve": solve} if solve else {}, json={"type": mate_type, "references": [first, second], **extra}
    )


def _transform(root_id: str, occurrence_id: str) -> dict:
    return next(o for o in client.get(f"/document/parts/{root_id}/occurrences").json() if o["id"] == occurrence_id)["transform"]


def _status(root_id: str) -> dict:
    return client.get(f"/document/parts/{root_id}/constraint-status").json()


def _is_identity(transform: dict) -> bool:
    return transform["translation"] == pytest.approx([0.0, 0.0, 0.0], abs=_TOL) and abs(transform["rotation_angle_degrees"]) < 1e-3


def _origin(occurrence_id: str, **kind) -> dict:
    return {"occurrence_id": occurrence_id, **kind}


# --- An occurrence's Origin and the assembly's as mate sides ---------------------------------------------------------------------------


def test_a_coincident_origin_to_origin_mate_places_the_part_at_the_assembly_origin():
    driven = _part()
    _box(driven, 5.0, 2.0)
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (1.0, 2.0, 3.0), 50.0)})
    response = _mate(root_id, "coincident", _origin("occ-a", point_ref={"fixed_point": "origin"}), _origin("", point_ref={"fixed_point": "origin"}))
    assert response.status_code == 201, response.text
    assert [r["point_ref"]["fixed_point"] for r in response.json()["references"]] == ["origin", "origin"]
    transform = _transform(root_id, "occ-a")
    assert transform["translation"] == pytest.approx([0.0, 0.0, 0.0], abs=_TOL)
    assert abs(transform["rotation_angle_degrees"] - 50.0) < 1e-3  # a point to a point leaves the turn free: only the origin moved
    assert _status(root_id)["occ-a"]["dof"] == 3


def test_an_origin_point_of_one_occurrence_to_an_origin_plane_of_another():
    driven, other = _part(), _part()
    _box(driven)
    _box(other)
    root_id = _assembly(
        {"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 0.0), "occ-b": (other, (0.0, 0.0, 12.0), (0.0, 0.0, 1.0), 0.0)}, fixed=frozenset({"occ-b"})
    )
    response = _mate(root_id, "coincident", _origin("occ-a", point_ref={"fixed_point": "origin"}), _origin("occ-b", plane_ref={"fixed_plane": "XY"}))
    assert response.status_code == 201, response.text
    assert _transform(root_id, "occ-a")["translation"][2] == pytest.approx(12.0, abs=_TOL)  # onto occ-b's XY plane, 12 up


def test_an_origin_axis_concentric_with_a_line_of_a_3d_sketch():
    driven = _part()
    _cylinder(driven, radius=2.5, height=20.0)
    sketches = []

    def upright(root_id: str) -> None:
        sketches.append(new_sketch_3d(root_id, point_3d("a", 7, 4, 0), point_3d("b", 7, 4, 30), line_3d("ab", "a", "b")))

    root_id = _assembly({"occ-a": (driven, (-30.0, 12.0, 9.0), (1.0, 0.0, 0.0), 35.0)}, root_builder=upright)
    along = ref_3d(sketches[0], "line", "ab")
    response = _mate(root_id, "concentric", _origin("occ-a", axis_ref={"fixed_axis": "z"}), _origin("", axis_ref=along))
    assert response.status_code == 201, response.text
    assert _transform(root_id, "occ-a")["translation"][:2] == pytest.approx([7.0, 4.0], abs=_TOL)
    edited(root_id, sketches[0], {"op": "delete", "ids": ["ab"]})
    for call in ("mates", "assembly-mesh", "features"):
        assert client.get(f"/document/parts/{root_id}/{call}").status_code == 200


def test_an_origin_axis_concentric_with_a_holes_face():
    """The driven part's Z axis concentric with a hole cut through a plate in the root's own content (a hole at (7, 4))."""

    def plate_with_hole(root_id: str) -> None:
        plate = _box(root_id, -20.0, -20.0, size=40.0, height=6.0)
        sketch = _sketch(root_id)
        centre = _point(sketch["sketch_id"], 7.0, 4.0)
        assert client.post(f"/sketch/sketches/{sketch['sketch_id']}/circles", json={"center_point_id": centre["id"], "radius": 2.5, "angle": 0.0}).status_code == 201
        cut = client.post(
            f"/document/parts/{root_id}/extrude-features",
            json={"sketch_feature_id": sketch["id"], "extrude_type": "cut", "start_distance": 0.0, "end_distance": 6.0, "target_body_ids": [plate]},
        )
        assert cut.status_code == 201, cut.text

    driven = _part()
    _cylinder(driven, radius=2.5, height=20.0)
    root_id = _assembly({"occ-a": (driven, (-30.0, 12.0, 9.0), (1.0, 0.0, 0.0), 35.0)}, root_builder=plate_with_hole)
    plate = client.get(f"/document/parts/{root_id}/mesh").json()[0]["body_id"]
    hole = _face(root_id, plate, cylindrical=True)
    axis = {"fixed_axis": "z", "edge_ref": None, "face_ref": None, "sketch_line_ref": None, "sketch_3d_ref": None}
    response = _mate(root_id, "concentric", _origin("occ-a", axis_ref={"fixed_axis": "z"}), _origin("", subshape_ref=hole))
    assert response.status_code == 201, response.text
    assert response.json()["references"][0]["axis_ref"] == axis
    transform = _transform(root_id, "occ-a")
    # The occurrence's Z axis now lies on the hole's axis: its origin is on the line x = 7, y = 4 and its Z is the world Z.
    assert transform["translation"][:2] == pytest.approx([7.0, 4.0], abs=_TOL)
    measured = client.post(
        f"/document/parts/{root_id}/measure", json={"refs": [{"occurrence_id": "occ-a", "origin_item": "z"}, {"occurrence_id": "", "origin_item": "z"}]}
    )
    assert measured.status_code == 200, measured.text
    assert min(measured.json()["angle_degrees"], 180.0 - measured.json()["angle_degrees"]) < 1e-3  # its Z is the world Z
    assert measured.json()["axis_distance"] == pytest.approx(8.0623, abs=1e-3)  # the hole at (7, 4) is |(7, 4)| from the world Z axis


def test_an_origin_plane_of_the_assembly_is_a_side_of_a_width():
    """Width's sides may be Origin planes (section 8): the driven box centred between the assembly's YZ plane and a wall at x = 30."""

    def wall(root_id: str) -> None:
        _box(root_id, 30.0, -5.0, size=10.0, height=10.0)

    driven = _part()
    box = _box(driven, 0.0, 0.0, size=10.0, height=10.0)
    root_id = _assembly({"occ-a": (driven, (3.0, 0.0, 0.0), (0.0, 0.0, 1.0), 0.0)}, root_builder=wall)
    wall_body = client.get(f"/document/parts/{root_id}/mesh").json()[0]["body_id"]
    wall_face = _face(root_id, wall_body, cylindrical=False, normal=(-1.0, 0.0, 0.0))
    left, right = _face(driven, box, cylindrical=False, normal=(-1.0, 0.0, 0.0)), _face(driven, box, cylindrical=False, normal=(1.0, 0.0, 0.0))
    driven_width = {"a": {"face_ref": left}, "b": {"face_ref": right}}
    root_width = {"a": {"fixed_plane": "YZ"}, "b": {"face_ref": wall_face}}
    response = _mate(root_id, "coincident", _origin("occ-a", midplane=driven_width), _origin("", midplane=root_width))
    assert response.status_code == 201, response.text
    assert response.json()["references"][1]["midplane"]["a"]["fixed_plane"] == "YZ"
    # midway between x = 0 and x = 30 is x = 15: the 10 wide box's middle (its local x = 5) lands there
    assert _transform(root_id, "occ-a")["translation"][0] == pytest.approx(10.0, abs=_TOL)


# --- mate_suggest: the AXIS kind -------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("first", "second", "expected"),
    [
        (AXIS, AXIS, SUGGEST_CONCENTRIC),
        (AXIS, ROUND, SUGGEST_CONCENTRIC),
        (CIRCLE, AXIS, SUGGEST_CONCENTRIC),
        (AXIS, FLAT, None),
        (AXIS, OTHER, None),
    ],
)
def test_an_axis_is_suggested_as_a_round_face_is(first, second, expected):
    assert suggest_type(first, second) == expected


def test_the_auto_preview_suggests_concentric_for_an_origin_axis_and_a_cylinder_and_nothing_for_an_origin_point():
    driven = _part()
    _cylinder(driven)
    other = _part()
    cylinder = _cylinder(other, radius=4.0)
    root_id = _assembly({"occ-a": (driven, (20.0, 0.0, 0.0), (0.0, 0.0, 1.0), 0.0), "occ-b": (other, (0.0, 0.0, 0.0), (0.0, 0.0, 1.0), 0.0)})
    face = _face(other, cylinder, cylindrical=True)

    def preview(first: dict, second: dict) -> dict:
        response = client.post(
            f"/document/parts/{root_id}/occurrences/occ-a/preview-mate-solve", json={"type": "auto", "references": [first, second]}
        )
        assert response.status_code == 200, response.text
        return response.json()

    assert preview(_origin("occ-a", axis_ref={"fixed_axis": "z"}), _origin("occ-b", subshape_ref=face))["suggested_type"] == "concentric"
    assert preview(_origin("occ-a", axis_ref={"fixed_axis": "z"}), _origin("", axis_ref={"fixed_axis": "z"}))["suggested_type"] == "concentric"
    assert preview(_origin("occ-a", point_ref={"fixed_point": "origin"}), _origin("occ-b", subshape_ref=face)).get("suggested_type") is None


# --- Mate to origin ----------------------------------------------------------------------------------------------------------------------


def _mate_to_origin(root_id: str, occurrence_id: str = "occ-a"):
    return client.post(f"/document/parts/{root_id}/occurrences/{occurrence_id}/mate-to-origin")


@pytest.mark.parametrize(
    ("translation", "axis", "angle"),
    [((40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 30.0), ((-12.0, 7.0, 40.0), (1.0, 2.0, 3.0), 170.0), ((0.0, 0.0, 0.0), (1.0, 0.0, 0.0), 180.0)],
)
def test_mate_to_origin_fully_defines_the_component_at_the_origin(translation, axis, angle):
    driven = _part()
    _box(driven, 5.0, 2.0, size=10.0, height=7.0)
    root_id = _assembly({"occ-a": (driven, translation, axis, angle)})
    response = _mate_to_origin(root_id)
    assert response.status_code == 201, response.text
    mates = response.json()
    assert [m["type"] for m in mates] == ["coincident"] * 3
    assert [(m["references"][0]["plane_ref"]["fixed_plane"], m["references"][1]["plane_ref"]["fixed_plane"]) for m in mates] == [
        ("XY", "XY"),
        ("XZ", "XZ"),
        ("YZ", "YZ"),
    ]
    assert [m["references"][0]["occurrence_id"] for m in mates] == ["occ-a"] * 3
    assert [m["references"][1]["occurrence_id"] for m in mates] == [""] * 3
    assert {m["alignment"] for m in mates} == {"aligned"}
    assert "x-mate-tolerance" not in response.headers  # an exact solve, not a near-redundant one
    assert _is_identity(_transform(root_id, "occ-a"))
    status = _status(root_id)["occ-a"]
    assert (status["status"], status["dof"]) == ("fully_constrained", 0)
    assert [m["status"] for m in client.get(f"/document/parts/{root_id}/mates").json()] == ["ok"] * 3


def test_mate_to_origin_survives_a_reopen():
    driven = _part()
    _box(driven, 5.0, 2.0)
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 1.0, 0.0), 90.0)})
    assert _mate_to_origin(root_id).status_code == 201
    exported = client.get("/document/export/native").json()  # the whole document: the root and the placed part
    root = next(p for p in exported["document"]["parts"] if p["id"] == root_id)
    assert len(root["mates"]) == 3
    assert client.post("/document/import/native", json=exported).status_code == 200
    assert _is_identity(_transform(root_id, "occ-a"))
    status = _status(root_id)["occ-a"]
    assert (status["status"], status["dof"]) == ("fully_constrained", 0)
    assert [m["status"] for m in client.get(f"/document/parts/{root_id}/mates").json()] == ["ok"] * 3
    # and a solve after the reopen keeps it where it is
    assert client.post(f"/document/parts/{root_id}/occurrences/occ-a/solve").status_code == 200
    assert _is_identity(_transform(root_id, "occ-a"))


def test_mate_to_origin_twice_is_refused_and_a_partial_one_is_completed():
    """Code review: a second run made three more mates. Now it is refused while all three exist, and makes only the missing ones."""
    driven = _part()
    _box(driven)
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 30.0)})
    assert _mate_to_origin(root_id).status_code == 201
    again = _mate_to_origin(root_id)
    assert again.status_code == 422, again.text
    assert again.json()["detail"] == {"type": "already_mated_to_origin", "occurrence_id": "occ-a"}
    mates = client.get(f"/document/parts/{root_id}/mates").json()
    assert len(mates) == 3
    xz = next(m for m in mates if m["references"][0]["plane_ref"]["fixed_plane"] == "XZ")
    assert client.delete(f"/document/parts/{root_id}/mates/{xz['id']}").status_code in (200, 204)
    completed = _mate_to_origin(root_id)
    assert completed.status_code == 201, completed.text
    assert [m["references"][0]["plane_ref"]["fixed_plane"] for m in completed.json()] == ["XZ"]
    assert len(client.get(f"/document/parts/{root_id}/mates").json()) == 3
    status = _status(root_id)["occ-a"]
    assert (status["status"], status["dof"]) == ("fully_constrained", 0)


def test_a_suppressed_or_unaligned_origin_mate_does_not_count_as_made():
    """Medium review: a suppressed origin mate holds nothing, and a hand-made one that is not aligned is not Mate to origin's."""
    driven = _part()
    _box(driven)
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 0.0)})
    assert _mate_to_origin(root_id).status_code == 201
    for mate in client.get(f"/document/parts/{root_id}/mates").json():
        assert client.patch(f"/document/parts/{root_id}/mates/{mate['id']}", json={"suppressed": True}).status_code == 200
    again = _mate_to_origin(root_id)
    assert again.status_code == 201, again.text
    assert len(again.json()) == 3

    # A hand-made anti-aligned XY does not count (it is not Mate to origin's): Mate to origin adds its own aligned XY, which cannot be met beside it, and stores nothing.
    other = _part()
    _box(other)
    root_c = _assembly({"occ-a": (other, (0.0, 0.0, 0.0), (0.0, 0.0, 1.0), 0.0)})
    anti = _mate(
        root_c,
        "coincident",
        _origin("occ-a", plane_ref={"fixed_plane": "XY"}),
        _origin("", plane_ref={"fixed_plane": "XY"}),
        alignment="anti_aligned",
    )
    assert anti.status_code == 201, anti.text
    refused = _mate_to_origin(root_c)
    assert refused.status_code == 422, refused.text
    assert refused.json()["detail"]["type"] == "mate_solve_did_not_converge"
    assert len(client.get(f"/document/parts/{root_c}/mates").json()) == 1


def test_a_grounded_component_refuses_mate_to_origin_and_nothing_is_stored():
    driven = _part()
    _box(driven)
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 0.0)}, fixed=frozenset({"occ-a"}))
    response = _mate_to_origin(root_id)
    assert response.status_code == 422, response.text
    assert response.json()["detail"]["type"] == "occurrence_is_fixed"
    assert client.get(f"/document/parts/{root_id}/mates").json() == []
    assert _transform(root_id, "occ-a")["translation"] == pytest.approx([40.0, 30.0, 5.0], abs=_TOL)


def test_mate_to_origin_that_its_other_mates_forbid_is_refused_and_nothing_moves():
    """Already mated 12 mm above a grounded part's top: the origin cannot be met as well, so nothing is stored or moved."""
    driven, base = _part(), _part()
    _box(driven)
    base_body = _box(base)
    root_id = _assembly(
        {"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 0.0), "occ-base": (base, (0.0, 0.0, 2.0), (0.0, 0.0, 1.0), 0.0)},
        fixed=frozenset({"occ-base"}),
    )
    top = _face(base, base_body, cylindrical=False, normal=(0.0, 0.0, 1.0))
    placed = _mate(root_id, "coincident", _origin("occ-a", plane_ref={"fixed_plane": "XY"}), _origin("occ-base", subshape_ref=top))
    assert placed.status_code == 201, placed.text
    before = _transform(root_id, "occ-a")
    response = _mate_to_origin(root_id)
    assert response.status_code == 422, response.text
    assert response.json()["detail"]["type"] == "mate_solve_did_not_converge"
    assert len(client.get(f"/document/parts/{root_id}/mates").json()) == 1
    assert _transform(root_id, "occ-a") == before


def test_mate_to_origin_of_an_unknown_occurrence_is_404():
    driven = _part()
    _box(driven)
    root_id = _assembly({"occ-a": (driven, (1.0, 2.0, 3.0), (0.0, 0.0, 1.0), 0.0)})
    assert _mate_to_origin(root_id, "nope").status_code == 404


def test_health_advertises_origin_mates():
    assert "origin.mates" in client.get("/health").json()["api_features"]


# --- Point merge and a Mate's Sketch Point (O2's review, section 14) -------------------------------------------------------------------


def _merge(sketch_id: str, point_ids: list[str]):
    return client.post(f"/sketch/sketches/{sketch_id}/points/merge", json={"point_ids": point_ids})


def test_a_sketch_point_a_mate_names_is_never_absorbed_by_a_merge():
    """The mate's Point is listed second and has fewer constraints: only the mate's reference keeps it. Two such Points are refused."""
    driven = _part()
    _box(driven)
    sketch = _sketch(driven)
    sketch_id = sketch["sketch_id"]
    named = _point(sketch_id, 3.0, 4.0)["id"]
    second_named = _point(sketch_id, 8.0, 4.0)["id"]
    stray_a, stray_b = _point(sketch_id, 3.0, 4.0)["id"], _point(sketch_id, -6.0, -6.0)["id"]
    assert client.post(f"/sketch/sketches/{sketch_id}/lines", json={"start_point_id": stray_a, "end_point_id": stray_b}).status_code == 201
    root_id = _assembly({"occ-a": (driven, (40.0, 30.0, 5.0), (0.0, 0.0, 1.0), 0.0)})

    def sketch_point(point_id: str) -> dict:
        return {"sketch_point_ref": {"sketch_id": sketch_id, "entity_type": "point", "entity_id": point_id}}

    for point_id in (named, second_named):
        response = _mate(root_id, "coincident", _origin("occ-a", point_ref=sketch_point(point_id)), _origin("", point_ref={"fixed_point": "origin"}), solve=None)
        assert response.status_code == 201, response.text

    merged = _merge(sketch_id, [stray_a, named])
    assert merged.status_code == 200, merged.text
    assert merged.json()["kept_id"] == named and merged.json()["absorbed_ids"] == [stray_a]

    refused = _merge(sketch_id, [named, second_named])
    assert refused.status_code == 400, refused.text
    assert refused.json()["detail"]["reason"] == "two_anchored"
    # neither named Point was absorbed, so both mates still name Points that exist
    for point_id in (named, second_named):
        assert client.get(f"/sketch/sketches/{sketch_id}/points/{point_id}").status_code == 200
