"""Where an Extrude stops: through all, and up to a face, flat or curved (docs/extrude-scope.md, brief B), through the API on a real kernel.
The harder faces (STEP, lofts, folds, fillets) are in `docs/extrude-trials/up_to_face_gate.py`."""

import base64
import json
import math
import tempfile
from pathlib import Path

import pytest
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeFace, BRepBuilderAPI_MakePolygon, BRepBuilderAPI_Transform
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakeCone, BRepPrimAPI_MakeCylinder, BRepPrimAPI_MakeSphere, BRepPrimAPI_MakeTorus
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut
from OCC.Core.GeomAbs import GeomAbs_Cone, GeomAbs_Cylinder, GeomAbs_Plane, GeomAbs_Sphere, GeomAbs_Torus
from OCC.Core.gp import gp_Ax1, gp_Ax2, gp_Dir, gp_Pnt, gp_Trsf
from OCC.Core.STEPControl import STEPControl_AsIs, STEPControl_Writer
from OCC.Core.TopAbs import TopAbs_FACE
from OCC.Core.TopExp import topexp
from OCC.Core.TopoDS import topods
from OCC.Core.TopTools import TopTools_IndexedMapOfShape

from app.document.extrude_end import UpToFaceMisses, trim_to_face
from tests.wall_helpers import (
    assert_good,
    bodies,
    chain,
    chain_sketch,
    client,
    export_native,
    import_native,
    inside,
    line,
    mesh,
    new_part,
    new_sketch,
    ok,
    only_body,
    patch_extrude,
    point,
    post_extrude,
    volume,
)

R = 15.0
# A 10 x 10 square under (or, for the hole, at the middle of) a cylinder of radius 15 whose axis is 40 up: what is left below its near
# side, and what is between the axis and its far side.
_LENS = 10 * (5 * math.sqrt(R * R - 25) + R * R * math.asin(5 / R))
TO_NEAR_SIDE, AXIS_TO_FAR_SIDE = 4000 - _LENS, _LENS


def rect(x0, x1, y0, y1) -> list:
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


SQUARE = rect(-5, 5, -5, 5)


def block(part_id: str, x0=-20, x1=20, y0=-20, y1=20, z0=0.0, z1=20.0, **extra) -> dict:
    return ok(post_extrude(part_id, chain_sketch(part_id, rect(x0, x1, y0, y1), closed=True), start_distance=z0, end_distance=z1, **extra))


def cut(part_id: str, targets: list[dict], points=SQUARE, sketch=None, **extra):
    sketch = sketch or chain_sketch(part_id, points, closed=True)
    body = {"extrude_type": "cut", "end_type": "through_all", "target_body_ids": [t["id"] for t in targets], **extra}
    return post_extrude(part_id, sketch, **body)


def faces(shape) -> list:
    found = TopTools_IndexedMapOfShape()
    topexp.MapShapes(shape, TopAbs_FACE, found)
    return [topods.Face(found.FindKey(i)) for i in range(1, found.Size() + 1)]


def flat_face_at(part_id: str, body_id: str, z: float) -> dict:
    for index, face in enumerate(faces(bodies(part_id)[body_id])):
        surface = BRepAdaptor_Surface(face)
        if surface.GetType() == GeomAbs_Plane and abs(abs(surface.Plane().Axis().Direction().Z()) - 1) < 1e-9:
            if abs(surface.Plane().Location().Z() - z) < 1e-6:
                return {"face_ref": {"body_id": body_id, "shape_type": "face", "index": index}}
    raise AssertionError(f"no flat face at {z}")


def face_of_kind(part_id: str, body_id: str, kind) -> dict:
    index = next(i for i, face in enumerate(faces(bodies(part_id)[body_id])) if BRepAdaptor_Surface(face).GetType() == kind)
    return {"face_ref": {"body_id": body_id, "shape_type": "face", "index": index}}


def imported(part_id: str, shape) -> str:
    """`shape` as an imported STEP part; its Body's id."""
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "part.step"
        writer = STEPControl_Writer()
        writer.Transfer(shape, STEPControl_AsIs)
        writer.Write(str(path))
        data = base64.b64encode(path.read_bytes()).decode()
    return ok(client.post(f"/document/parts/{part_id}/import-features", json={"source_format": "step", "data_base64": data}))["id"]


def along_x(z: float) -> gp_Ax2:
    return gp_Ax2(gp_Pnt(-30, 0, z), gp_Dir(1, 0, 0))


def rod(part_id: str) -> str:
    return imported(part_id, BRepPrimAPI_MakeCylinder(along_x(40), R, 60).Shape())


def up_to(end_ref: dict, **extra) -> dict:
    return {"end_type": "up_to_face", "end_ref": end_ref, **extra}


def slanted_line(part_id: str, dx: float, dz: float) -> dict:
    sketch = new_sketch(part_id, "XZ")
    x_axis, y_axis = sketch["resolved_x_axis"], sketch["resolved_y_axis"]
    end = point(sketch, dx * x_axis[0] + dz * x_axis[2], dx * y_axis[0] + dz * y_axis[2])
    return {"sketch_line_ref": line(sketch, point(sketch, 0, 0), end)}


def square_with_a_movable_side(part_id: str):
    """SQUARE as a sketch, and a function that puts its far side at another y: at 25 it is no longer under the rod."""
    sketch = new_sketch(part_id)
    corners = [point(sketch, *p) for p in SQUARE]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        line(sketch, a, b)

    def move(y: float) -> None:
        for corner, x in ((corners[2], 5), (corners[3], -5)):
            ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{corner}", json={"x": x, "y": y}), 200)

    return sketch, move


def feature(part_id: str, feature_id: str) -> dict:
    return next(f for f in ok(client.get(f"/document/parts/{part_id}/features"), 200) if f["id"] == feature_id)


def refused(answer) -> dict:
    assert answer.status_code == 422, answer.text
    return answer.json()["detail"]


# --- through all


def test_through_all_goes_through_and_still_does_when_the_part_gets_thicker():
    part_id = new_part()
    base = block(part_id)
    made = ok(cut(part_id, [base]))
    assert (made["end_type"], made["end_side"], made["end_ref"], made["warnings"]) == ("through_all", "positive", None, [])
    assert volume(only_body(part_id)) == pytest.approx((1600 - 100) * 20)
    ok(patch_extrude(part_id, base, end_distance=500.0), 200)
    assert volume(only_body(part_id)) == pytest.approx((1600 - 100) * 500)
    assert_good(only_body(part_id))


@pytest.mark.parametrize(
    "side, start, removed", [("positive", 0, 20), ("negative", 0, 10), ("both", 0, 30), ("positive", 5, 15), ("negative", 5, 15), ("both", 5, 30), ("positive", 99, 0), ("negative", -99, 0)]
)
def test_through_all_each_way_starts_at_the_start_distance_and_both_ways_ignores_it(side, start, removed):
    part_id = new_part()
    base = block(part_id, z0=-10.0)
    ok(cut(part_id, [base], end_side=side, start_distance=start, end_distance=start))
    assert volume(only_body(part_id)) == pytest.approx(1600 * 30 - 100 * removed)


def test_through_all_cuts_every_target_whatever_its_height_and_leaves_the_others():
    part_id = new_part()
    low, high, other = block(part_id, -20, 0), block(part_id, 1, 20, z1=300.0), block(part_id, -20, 20, 0, 4, z0=310.0, z1=320.0)
    ok(cut(part_id, [low, high]))
    left = bodies(part_id)
    assert volume(left[low["id"]]) == pytest.approx((800 - 50) * 20)
    assert volume(left[high["id"]]) == pytest.approx((760 - 40) * 300)
    assert volume(left[other["id"]]) == pytest.approx(160 * 10)


def test_through_all_along_a_slanted_direction():
    part_id = new_part()
    base = block(part_id, -20, 40)
    ok(cut(part_id, [base], direction_ref=slanted_line(part_id, 30, 40)))
    shape = only_body(part_id)
    assert volume(shape) == pytest.approx((2400 - 100) * 20)
    assert not inside(shape, 15 + 4, 0, 19.9) and inside(shape, 0, 0, 19.9)


def test_through_all_that_severs_a_body_makes_two():
    part_id = new_part()
    base = block(part_id)
    ok(cut(part_id, [base], rect(-2, 2, -30, 30)))
    assert sorted(volume(s) for s in bodies(part_id).values()) == pytest.approx([18 * 40 * 20] * 2)


def test_a_wall_along_an_open_line_and_a_closed_wall_cut_through_all():
    part_id = new_part()
    base = block(part_id)
    ok(cut(part_id, [base], sketch=chain_sketch(part_id, [(-10, 0), (10, 0)]), thickness=2.0))
    assert volume(only_body(part_id)) == pytest.approx((1600 - 40) * 20)
    ok(cut(part_id, [base], rect(5, 15, 5, 15), thickness=1.0, thickness_direction="inward"))
    # The ring falls free: what it surrounded is a Body of its own.
    assert sorted(volume(s) for s in bodies(part_id).values()) == pytest.approx([64 * 20, (1600 - 40 - 100) * 20])


def test_a_pattern_and_a_mirror_repeat_a_through_all_cut():
    part_id = new_part()
    base = block(part_id, -40, 40)
    made = ok(cut(part_id, [base], rect(-35, -30, -5, 5)))
    body = {
        "source_body_ids": [], "pattern_type": "rectangular", "direction_1": {"fixed_axis": "x"}, "count_1": 3, "spacing_1": 10.0,
        "merge": "fuse_into_one", "tool_feature_id": made["id"],
    }
    ok(client.post(f"/document/parts/{part_id}/pattern-features", json=body))
    assert volume(only_body(part_id)) == pytest.approx((3200 - 150) * 20)
    body = {"source_body_ids": [], "mirror_plane": {"fixed_plane": "YZ"}, "merge": "fuse_into_one", "tool_feature_id": made["id"]}
    ok(client.post(f"/document/parts/{part_id}/mirror-features", json=body))
    assert volume(only_body(part_id)) == pytest.approx((3200 - 200) * 20)
    ok(patch_extrude(part_id, base, end_distance=70.0), 200)
    assert volume(only_body(part_id)) == pytest.approx((3200 - 200) * 70)


def test_the_copies_of_a_cut_see_a_target_made_after_it():
    part_id = new_part()
    base = block(part_id, -40, 40)
    made = ok(cut(part_id, [base], rect(-35, -25, -5, 5)))
    body = {
        "source_body_ids": [], "pattern_type": "rectangular", "direction_1": {"fixed_axis": "x"}, "count_1": 3, "spacing_1": 20.0,
        "merge": "fuse_into_one", "tool_feature_id": made["id"],
    }
    ok(client.post(f"/document/parts/{part_id}/pattern-features", json=body))
    later = block(part_id, -40, 40, z0=30.0, z1=90.0)
    ok(patch_extrude(part_id, made, target_body_ids=[later["id"]]), 200)
    assert volume(bodies(part_id)[later["id"]]) == pytest.approx((3200 - 300) * 60)


# --- up to a face


def _shape(kind: str):
    middle = gp_Ax2(gp_Pnt(0, 0, 40), gp_Dir(0, 0, 1))
    if kind == "hole":
        return BRepAlgoAPI_Cut(BRepPrimAPI_MakeBox(gp_Pnt(-30, -30, 20), gp_Pnt(30, 30, 80)).Shape(), BRepPrimAPI_MakeCylinder(along_x(40), R, 60).Shape()).Shape()
    if kind == "short rod":
        return BRepPrimAPI_MakeCylinder(gp_Ax2(gp_Pnt(0, 0, 40), gp_Dir(1, 0, 0)), R, 3).Shape()
    if kind == "ball":
        return BRepPrimAPI_MakeSphere(gp_Pnt(0, 0, 40), R).Shape()
    if kind == "cone":
        return BRepPrimAPI_MakeCone(gp_Ax2(gp_Pnt(-50, 0, 40), gp_Dir(1, 0, 0)), 10, 20, 100).Shape()
    if kind == "ring":
        return BRepPrimAPI_MakeTorus(middle, 20, 6).Shape()
    return BRepPrimAPI_MakeCylinder(along_x(40), R, 60).Shape()


@pytest.mark.parametrize(
    "kind, surface, points, start, expected",
    [
        ("rod", GeomAbs_Cylinder, SQUARE, 0, TO_NEAR_SIDE),
        ("short rod", GeomAbs_Cylinder, SQUARE, 0, TO_NEAR_SIDE),
        ("hole", GeomAbs_Cylinder, SQUARE, 40, AXIS_TO_FAR_SIDE),
        ("ball", GeomAbs_Sphere, SQUARE, 0, 2557.09),
        ("cone", GeomAbs_Cone, SQUARE, 0, 2528.27),
        ("ring", GeomAbs_Torus, rect(18, 22, -2, 2), 0, 545.81),
        ("rod", GeomAbs_Cylinder, rect(-20, 20, -20, 20), 0, None),
        ("ring", GeomAbs_Torus, rect(-2, 2, -2, 2), 0, None),
        ("rod", GeomAbs_Cylinder, SQUARE, 60, None),
        ("rod", GeomAbs_Cylinder, rect(-20, 20, -20, 20), 40, None),
    ],
)
def test_up_to_a_curved_face(kind, surface, points, start, expected):
    part_id = new_part()
    body_id = imported(part_id, _shape(kind))
    answer = post_extrude(part_id, chain_sketch(part_id, points, closed=True), start_distance=start, **up_to(face_of_kind(part_id, body_id, surface)))
    if expected is None:
        assert refused(answer)["type"] == "up_to_face_misses"
        assert len(mesh(part_id)) == 1
        return
    shape = bodies(part_id)[ok(answer)["id"]]
    assert volume(shape) == pytest.approx(expected, abs=0.02)
    assert_good(shape)


def test_a_boss_up_to_a_rod_becomes_one_solid_with_it():
    part_id = new_part()
    body_id = rod(part_id)
    before = volume(bodies(part_id)[body_id])
    ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), target_body_ids=[body_id], **up_to(face_of_kind(part_id, body_id, GeomAbs_Cylinder))))
    assert volume(only_body(part_id)) == pytest.approx(before + TO_NEAR_SIDE)
    assert_good(only_body(part_id))


def test_a_cut_up_to_a_hole_in_the_same_body_opens_into_it():
    part_id = new_part()
    body_id = imported(part_id, _shape("hole"))
    before = volume(only_body(part_id))
    ok(cut(part_id, [{"id": body_id}], **up_to(face_of_kind(part_id, body_id, GeomAbs_Cylinder))))
    assert volume(only_body(part_id)) == pytest.approx(before - (TO_NEAR_SIDE - 100 * 20))


def test_up_to_a_flat_face_downwards_and_along_a_direction():
    part_id = new_part()
    base = block(part_id, z0=-50.0, z1=-30.0)
    end = flat_face_at(part_id, base["id"], -30)
    slanted = slanted_line(part_id, 30, 40)
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), start_distance=-3.0, **up_to(end, end_side="negative")))
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(100 * 27)
    ok(patch_extrude(part_id, made, direction_ref=slanted, start_distance=0.0), 200)
    leaning = bodies(part_id)[made["id"]]
    assert volume(leaning) == pytest.approx(100 * 30)
    assert inside(leaning, -20, 0, -29)
    assert refused(patch_extrude(part_id, made, end_side="positive"))["type"] == "up_to_face_misses"


def test_up_to_an_origin_plane_and_a_create_plane():
    part_id = new_part()
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [{"fixed_plane": "XY"}], "offset": 35.0}))
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), **up_to({"plane_feature_id": plane["id"]})))
    assert volume(only_body(part_id)) == pytest.approx(3500)
    ok(client.patch(f"/document/parts/{part_id}/create-plane-features/{plane['id']}", json={"offset": 42.0}), 200)
    assert volume(only_body(part_id)) == pytest.approx(4200)
    ok(patch_extrude(part_id, made, end_ref={"fixed_plane": "XY"}, start_distance=-8.0), 200)
    assert volume(only_body(part_id)) == pytest.approx(800)


@pytest.mark.parametrize("line_only", [True, False])
def test_a_wall_up_to_a_rod(line_only):
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    sketch = chain_sketch(part_id, [(-10, 0), (10, 0)]) if line_only else chain_sketch(part_id, SQUARE, closed=True)
    made = ok(post_extrude(part_id, sketch, thickness=2.0, thickness_direction="symmetric" if line_only else "inward", **up_to(end)))
    shape = bodies(part_id)[made["id"]]

    def strip(half: float, length: float) -> float:  # under the rod, from -half to half across it
        return length * (80 * half - (half * math.sqrt(R * R - half * half) + R * R * math.asin(half / R)))

    assert volume(shape) == pytest.approx(strip(1, 20) if line_only else strip(5, 10) - strip(3, 6))
    assert_good(shape)


def test_two_profiles_are_trimmed_one_by_one_and_one_that_misses_refuses_both():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    sketch = new_sketch(part_id)
    chain(sketch, SQUARE, closed=True)
    first = chain(sketch, rect(10, 20, -5, 5), closed=True)[0]
    ok(post_extrude(part_id, sketch, **up_to(end)))
    assert sorted(volume(s) for s in bodies(part_id).values())[:2] == pytest.approx([TO_NEAR_SIDE] * 2)
    chain(sketch, rect(-5, 5, 30, 40), closed=True)
    assert refused(post_extrude(part_id, sketch, **up_to(end)))["type"] == "up_to_face_misses"
    ok(post_extrude(part_id, sketch, profile_refs=[first], **up_to(end)))
    assert len(mesh(part_id)) == 2  # the rod, and the picked profile alone: the first Extrude, which takes every profile, is left out


def flat(*corners) -> object:
    outline = BRepBuilderAPI_MakePolygon()
    for corner in corners:
        outline.Add(gp_Pnt(*corner))
    outline.Close()
    return BRepBuilderAPI_MakeFace(outline.Wire()).Face()


@pytest.mark.parametrize("size, start", [(60, 0), (12, 48)])
def test_a_corner_face_tilted_every_way_is_carried_on_in_its_own_plane(size, start):
    """The plane x + y + z = 60: over a square round the origin its mean height is 60, whichever triangle of it was picked."""
    across = 60 - size  # a small triangle of it, away from the square
    corner = flat((size, 0, across), (0, size, across), (0, 0, 60)) if size == 60 else flat((across, 0, 12), (across, 12, 0), (60, 0, 0))
    square = flat(*[(x, y, 0) for x, y in SQUARE])
    solid = trim_to_face(square, gp_Dir(0, 0, 1), corner)
    assert volume(solid) == pytest.approx(6000)
    assert_good(solid)


def test_a_lopsided_profile_on_a_sketch_tilted_every_way():
    ell = flat((0, 0, 0), (30, 0, 0), (30, 5, 0), (5, 5, 0), (5, 20, 0), (0, 20, 0))
    end = flat((-90, -90, 50), (90, -90, 50), (90, 90, 50), (-90, 90, 50))
    turn = gp_Trsf()
    turn.SetRotation(gp_Ax1(gp_Pnt(3, 4, 5), gp_Dir(1, 2, 0.5)), math.radians(37))
    ell, end = (topods.Face(BRepBuilderAPI_Transform(face, turn, True).Shape()) for face in (ell, end))
    solid = trim_to_face(ell, gp_Dir(0, 0, 1).Transformed(turn), end)
    assert volume(solid) == pytest.approx((150 + 75) * 50)
    assert_good(solid)


@pytest.mark.parametrize("degrees", [0, 78, 80, 85, 88.9])
def test_a_plane_is_reached_along_a_shallow_direction_and_when_it_is_steep(degrees):
    square = flat(*[(x, y, 0) for x, y in SQUARE])
    a = math.radians(degrees)
    solid = trim_to_face(square, gp_Dir(math.sin(a), 0, math.cos(a)), flat((-1, -1, 100), (1, -1, 100), (0, 1, 100)))
    assert volume(solid) == pytest.approx(100 * 100)
    steep = flat((-100, -1, 0), (-100, 1, 0), (-100 + math.cos(a), 0, math.sin(a)))
    assert volume(trim_to_face(square, gp_Dir(0, 0, 1), steep)) == pytest.approx(100 * 100 * math.tan(a)) if degrees else True


def test_a_plane_along_the_travel_or_behind_is_never_met():
    square = flat(*[(x, y, 0) for x, y in SQUARE])
    for end in (flat((20, -1, 0), (20, 1, 0), (20, 0, 5)), flat((-1, -1, -3), (1, -1, -3), (0, 1, -3))):
        with pytest.raises(UpToFaceMisses):
            trim_to_face(square, gp_Dir(0, 0, 1), end)


# --- what goes together


@pytest.mark.parametrize(
    "extra, expected",
    [
        ({"end_type": "through_all"}, {"type": "through_all_needs_cut"}),
        ({"end_type": "up_to_face"}, {"type": "invalid_end", "reason": "missing"}),
        ({"end_ref": {"fixed_plane": "XY"}}, {"type": "invalid_end", "reason": "not_wanted"}),
        (up_to({"fixed_plane": "XY"}, end_side="both"), {"type": "invalid_end", "reason": "both_sides"}),
        (up_to({"fixed_plane": "XY"}, draft_angle=5.0), {"type": "draft_not_supported", "with": "up_to_face"}),
        (up_to({"fixed_plane": "XY"}), {"type": "up_to_face_misses"}),
        (up_to({"fixed_plane": "XZ"}), {"type": "up_to_face_misses"}),
    ],
)
def test_ends_that_make_no_sense_are_refused_and_nothing_is_saved(extra, expected):
    part_id = new_part()
    detail = refused(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), **extra))
    assert expected.items() <= detail.items()
    assert len(ok(client.get(f"/document/parts/{part_id}/features"), 200)) == 1


def test_draft_does_not_go_with_through_all_and_a_through_all_cut_cannot_become_a_boss():
    part_id = new_part()
    base = block(part_id)
    assert refused(cut(part_id, [base], draft_angle=5.0)) == {"type": "draft_not_supported", "with": "through_all"}
    made = ok(cut(part_id, [base]))
    assert refused(patch_extrude(part_id, made, extrude_type="boss"))["type"] == "through_all_needs_cut"
    assert refused(patch_extrude(part_id, made, draft_angle=5.0))["type"] == "draft_not_supported"
    assert volume(only_body(part_id)) == pytest.approx((1600 - 100) * 20)


def test_going_back_to_a_distance_gives_the_old_solid():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), end_distance=7.0))
    ok(patch_extrude(part_id, made, **up_to(end)), 200)
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(TO_NEAR_SIDE)
    assert refused(patch_extrude(part_id, made, end_type="distance", end_ref=end)) == {"type": "invalid_end", "reason": "not_wanted"}
    back = ok(patch_extrude(part_id, made, end_type="distance"), 200)
    assert (back["end_type"], back["end_ref"], back["end_distance"]) == ("distance", None, 7.0)
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(700)


def test_an_end_on_something_built_from_this_extrude_is_refused():
    part_id = new_part()
    made = block(part_id)
    on_it = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [flat_face_at(part_id, made["id"], 20)], "offset": 5.0}))
    assert refused(patch_extrude(part_id, made, **up_to({"plane_feature_id": on_it["id"]}))) == {"type": "invalid_end", "reason": "depends_on_this_feature"}


# --- later edits


def test_the_extrude_follows_its_end_face_and_goes_with_the_feature_that_made_it():
    part_id = new_part()
    base = block(part_id, z0=30.0, z1=40.0)
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), **up_to(flat_face_at(part_id, base["id"], 30))))
    ok(patch_extrude(part_id, base, start_distance=12.0), 200)
    assert volume(bodies(part_id)[made["id"]]) == pytest.approx(1200)
    preview = ok(client.get(f"/document/parts/{part_id}/features/{base['id']}/cascade-preview"), 200)
    assert made["id"] in json.dumps(preview)


def test_an_end_face_that_is_cut_away_is_flagged_and_the_mesh_still_answers():
    part_id = new_part()
    base = block(part_id, z0=30.0, z1=40.0)
    round_cut = new_sketch(part_id, "YZ")
    ok(client.post(f"/sketch/sketches/{round_cut['sketch_id']}/circles", json={"center_point_id": point(round_cut, 0, 0), "radius": 38.0, "angle": 0.0}))
    made = ok(post_extrude(part_id, chain_sketch(part_id, SQUARE, closed=True), **up_to(flat_face_at(part_id, base["id"], 30))))
    body = {"sketch_feature_id": round_cut["id"], "extrude_type": "cut", "start_distance": -50.0, "end_distance": 50.0, "target_body_ids": [base["id"]]}
    ok(client.post(f"/document/parts/{part_id}/extrude-features", json=body, params={"insert_before": made["id"]}))
    assert len(mesh(part_id)) == 1
    now = feature(part_id, made["id"])
    assert now["has_lost_reference"] and now["lost_references"] == ["end_ref.face_ref"]
    assert now["warnings"] and now["warnings"][0].startswith("missing_reference: ")


def test_a_profile_moved_off_its_end_face_is_left_out_with_a_warning_until_it_is_back():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    sketch, move = square_with_a_movable_side(part_id)
    made = ok(post_extrude(part_id, sketch, **up_to(end)))
    assert len(mesh(part_id)) == 2

    move(25)
    assert len(mesh(part_id)) == 1
    assert feature(part_id, made["id"])["warnings"] == [
        "up_to_face_misses: The face it stops at no longer covers the whole profile, so this Extrude is left out."
    ]
    move(5)
    assert feature(part_id, made["id"])["warnings"] == [] and len(mesh(part_id)) == 2


def _on_a_side_of(part_id: str, extrude: dict) -> dict:
    """An Extrude from a sketch on a Create Plane on one of the side faces of `extrude`: it cannot be made when that one is left out."""
    side = next(
        index
        for index, face in enumerate(faces(bodies(part_id)[extrude["id"]]))
        if BRepAdaptor_Surface(face).GetType() == GeomAbs_Plane and abs(BRepAdaptor_Surface(face).Plane().Axis().Direction().X()) > 0.99
    )
    ref = {"face_ref": {"body_id": extrude["id"], "shape_type": "face", "index": side}}
    plane = ok(client.post(f"/document/parts/{part_id}/create-plane-features", json={"plane_type": "offset_face", "face_refs": [ref], "offset": 0.0}))
    on_it = new_sketch(part_id, None, plane_feature_id=plane["id"])
    chain(on_it, rect(0, 2, 0, 2), closed=True)
    return ok(post_extrude(part_id, on_it))


def test_the_warning_goes_when_the_extrude_is_repaired_and_stays_when_it_breaks_what_follows():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    sketch, move = square_with_a_movable_side(part_id)
    made = ok(post_extrude(part_id, sketch, **up_to(end)))

    move(25)
    assert feature(part_id, made["id"])["warnings"]
    assert ok(patch_extrude(part_id, made, end_type="distance"), 200)["warnings"] == []
    assert feature(part_id, made["id"])["warnings"] == []

    move(5)
    ok(patch_extrude(part_id, made, **up_to(end)), 200)
    _on_a_side_of(part_id, made)
    move(25)
    assert client.get(f"/document/parts/{part_id}/mesh").status_code == 422  # the plane has lost its face
    assert feature(part_id, made["id"])["warnings"][0].startswith("up_to_face_misses: ")
    move(5)
    assert len(mesh(part_id)) == 3
    assert feature(part_id, made["id"])["warnings"] == []


def test_an_old_warning_is_not_repeated_when_the_rebuild_stops_before_the_extrude():
    part_id = new_part()
    end = face_of_kind(part_id, rod(part_id), GeomAbs_Cylinder)
    first_sketch, move_first = square_with_a_movable_side(part_id)
    _on_a_side_of(part_id, ok(post_extrude(part_id, first_sketch, **up_to(end))))
    sketch, move = square_with_a_movable_side(part_id)
    second = ok(post_extrude(part_id, sketch, **up_to(end)))
    move(25)
    assert feature(part_id, second["id"])["warnings"]
    move_first(25)  # what stands on the first one now stops the rebuild before it gets to the second
    assert client.get(f"/document/parts/{part_id}/mesh").status_code == 422
    assert ok(patch_extrude(part_id, second, end_type="distance"), 200)["warnings"] == []


def test_inserted_earlier_in_the_tree_it_sees_only_what_is_before_it():
    part_id = new_part()
    base = block(part_id)
    sketch = chain_sketch(part_id, SQUARE, closed=True)
    taller = ok(post_extrude(part_id, chain_sketch(part_id, rect(-20, 20, -20, 20), closed=True), start_distance=20.0, end_distance=60.0, target_body_ids=[base["id"]]))
    body = {"sketch_feature_id": sketch["id"], "extrude_type": "cut", "start_distance": 0.0, "end_distance": 1.0, "target_body_ids": [base["id"]], "end_type": "through_all"}
    ok(client.post(f"/document/parts/{part_id}/extrude-features", json=body, params={"insert_before": taller["id"]}))
    assert volume(only_body(part_id)) == pytest.approx(1500 * 20 + 1600 * 40)


# --- files


def test_the_file_keeps_the_end_and_a_file_without_one_is_what_it_was():
    part_id = new_part()
    base = block(part_id)
    plain = json.dumps(export_native(part_id))
    assert "end_type" not in plain and "end_side" not in plain and "end_ref" not in plain
    ok(cut(part_id, [base], end_side="both"))
    ok(post_extrude(part_id, chain_sketch(part_id, rect(-20, -10, -5, 5), closed=True), start_distance=60.0, **up_to(flat_face_at(part_id, base["id"], 20), end_side="negative")))
    before = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    exported = export_native(part_id)
    import_native(exported)
    after = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    assert after == pytest.approx(before) and sorted(after.values()) == pytest.approx([4000, 30000])
    assert export_native(part_id) == exported


def test_the_server_says_it_can():
    assert "extrude.end_conditions" in ok(client.get("/health"), 200)["api_features"]


# --- a thin shape with a hole and no direction (step 9)


@pytest.mark.parametrize("holes", [1, 2])
@pytest.mark.parametrize("side", ["outward", "inward", "symmetric"])
def test_a_thin_shape_with_holes_gets_a_wall_along_every_line(side, holes):
    part_id = new_part()
    sketch = new_sketch(part_id)
    chain(sketch, rect(0, 40, 0, 20), closed=True)
    for x in (5, 25)[:holes]:
        chain(sketch, rect(x, x + 10, 5, 15), closed=True)
    made = ok(post_extrude(part_id, sketch, thickness=2.0, thickness_direction=side))
    # Square corners: a wall of 2 outside a 40 x 20, or inside it; around a hole "outward from the material" is into the hole.
    around = {"outward": 44 * 24 - 800, "inward": 800 - 36 * 16, "symmetric": 42 * 22 - 38 * 18}[side]
    hole = {"outward": 100 - 36, "inward": 14 * 14 - 100, "symmetric": 12 * 12 - 8 * 8}[side]
    shapes = bodies(part_id)
    assert sum(volume(s) for s in shapes.values()) == pytest.approx(10 * (around + holes * hole))
    for shape in shapes.values():
        assert_good(shape)
    assert len(mesh(part_id)) == len(shapes) == 1 + holes
    assert made["warnings"] == []


def test_a_thin_shape_whose_walls_would_touch_is_refused_and_a_later_one_is_left_out():
    part_id = new_part()
    block(part_id, 100, 110)
    sketch = new_sketch(part_id)
    chain(sketch, rect(0, 40, 0, 20), closed=True)
    chain(sketch, rect(5, 35, 5, 15), closed=True)
    assert refused(post_extrude(part_id, sketch, thickness=3.0, thickness_direction="inward"))["type"] == "thin_extrude_failed"
    ok(post_extrude(part_id, sketch, thickness=2.0, thickness_direction="inward"))
    assert len(mesh(part_id)) == 3
