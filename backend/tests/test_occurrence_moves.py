"""Assembly tree overhaul D2 (`docs/assembly-tree/spec.md` section 16, tree overhaul scope 14.2, #16): moving an occurrence.

`POST /parts/{root}/occurrence-moves` (reorder and restructure, carrying mates, `dry_run`, the refusals) and `.../undo`, each on a
small hand-made assembly. Featureless documents (mates name fixed planes): no OCCT work."""

import dataclasses
import math

import pytest
from fastapi.testclient import TestClient

from app.document import occurrence_moves
from app.document.assembly import compose, compose_chain
from app.document.models import RigidTransform
from app.document.store import get_document, get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_assembly_tree import _import, _occ, _part

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})


def _ref(path, plane="XY"):
    return {"occurrence_id": path, "subshape_ref": None, "plane_ref": {"face_ref": None, "fixed_plane": plane, "plane_feature_id": None}, "point_ref": None}


def _mate(id_, a, b, type_="coincident"):
    return {"id": id_, "type": type_, "references": [_ref(a), _ref(b, "XZ")], "value": None, "flipped": False, "suppressed": False}


def _with(part, mates=(), **fields):
    return {**part, "mates": list(mates), **fields}


def _tf(t=(0.0, 0.0, 0.0), axis=(0.0, 0.0, 1.0), angle=0.0):
    return {"translation": list(t), "rotation_axis": list(axis), "rotation_angle_degrees": angle}


def _move(root, from_, to_parent, before=None, expect=200, dry_run=False, **extra):
    body = {"from": from_, "to_parent": to_parent, "before": before, **extra}
    response = client.post(f"/document/parts/{root}/occurrence-moves", params={"dry_run": str(dry_run).lower()}, json=body)
    assert response.status_code == expect, response.text
    return response.json()


def _undo(root, undo, expect=200):
    response = client.post(f"/document/parts/{root}/occurrence-moves/undo", json=undo)
    assert response.status_code == expect, response.text
    return response.json()


def _ids(part_id):
    return [o.id for o in get_part_or_404(part_id).occurrences]


def _mates(part_id):
    return {m.id: [r.occurrence_id for r in m.references] for m in get_part_or_404(part_id).mates}


def _export():
    response = client.get("/document/export/native")
    assert response.status_code == 200, response.text
    return response.json()


def _world(path):
    """The world transform of the node at `path` from the document root (as `assembly-mesh` composes it)."""
    document = get_document()
    part = document.parts[document.root_part_id]
    chain = []
    for segment in path:
        occurrence = next(o for o in part.occurrences if o.id == segment)
        chain.append(occurrence.transform)
        part = document.parts[occurrence.part_id]
    return compose_chain(chain)


def _point(transform: RigidTransform, p):
    from app.document.assembly import apply_transform_to_point

    return apply_transform_to_point(transform, p)


# The robot: root "robot" places base (a part), arm and arm2 (sub-assemblies of Part "arm"), and a tool sub-assembly. Part "arm" places
# link and pin; "tool" places grip. Mates: root m1 base~arm/link, root m2 base~arm2/link; arm's own m3 link~pin.
def _make_real_part(part_id):
    """Give a featureless test Part one (sketch) feature, so it is a part rather than an empty assembly (spec 16)."""
    from app.document.models import Plane, SketchFeature
    from app.sketch.store import create_sketch

    get_part_or_404(part_id).features.append(SketchFeature(id=f"{part_id}-sketch", sketch_id=create_sketch(Plane.XY).id))


def _robot(root_mates=None, arm_mates=None, arm2=True):
    root_occ = [_occ("base", "plate", fixed=True), _occ("arm", "arm", transform=_tf((100.0, 0.0, 0.0), (0.0, 0.0, 1.0), 90.0))]
    if arm2:
        root_occ.append(_occ("arm2", "arm", transform=_tf((0.0, 200.0, 0.0))))
    root_occ.append(_occ("tool", "tool", transform=_tf((0.0, 0.0, 50.0), (1.0, 0.0, 0.0), 30.0)))
    return _import(
        "robot",
        [
            _with(_part("robot", "Robot", root_occ), root_mates if root_mates is not None else [_mate("m1", "base", "arm/link")]),
            _with(
                _part("arm", "Arm", [_occ("link", "plate", transform=_tf((10.0, 5.0, 0.0))), _occ("pin", "plate", transform=_tf((0.0, 0.0, 7.0)))]),
                arm_mates if arm_mates is not None else [_mate("m3", "link", "pin")],
            ),
            _part("tool", "Tool", [_occ("grip", "plate")]),
            _part("plate", "Plate"),
        ],
    )


def test_reorder_changes_the_order_only():
    _robot()
    before = _export()
    answer = _move("robot", ["tool"], [], before="arm")
    assert answer["kind"] == "reorder" and answer["changed"] and answer["path"] == ["tool"]
    assert _ids("robot") == ["base", "tool", "arm", "arm2"]
    assert answer["mates_rewritten"] == answer["mates_moved"] == answer["mates_dropped"] == []
    assert answer["changed_part_ids"] == ["robot"]
    after = _export()
    robot_before = next(p for p in before["document"]["parts"] if p["id"] == "robot")
    robot_after = next(p for p in after["document"]["parts"] if p["id"] == "robot")
    assert robot_after["mates"] == robot_before["mates"]  # mates untouched
    assert sorted(robot_after["occurrences"], key=lambda o: o["id"]) == sorted(robot_before["occurrences"], key=lambda o: o["id"])
    _move("robot", ["tool"], [])  # before null: to the end
    assert _ids("robot") == ["base", "arm", "arm2", "tool"]


def test_before_equal_to_the_moved_id_is_a_no_op():
    _robot()
    before = _export()
    answer = _move("robot", ["arm", "pin"], ["arm"], before="pin")
    assert answer["kind"] == "none" and not answer["changed"] and answer["undo"] is None
    assert _export() == before


def test_into_a_sibling_sub_assembly_with_a_mate_to_a_part_that_stays():
    # Root mate m9 base~tool; tool moves into arm. The mate stays on the root, its path rewritten.
    _robot(root_mates=[_mate("m9", "base", "tool")], arm2=False)
    answer = _move("robot", ["tool"], ["arm"])
    assert answer["kind"] == "restructure" and answer["path"] == ["arm", "tool"]
    assert _mates("robot") == {"m9": ["base", "arm/tool"]}
    assert answer["mates_rewritten"] == [{"part_id": "robot", "mate_id": "m9"}]
    assert answer["mates_moved"] == [] and answer["mates_dropped"] == []
    assert _ids("arm") == ["link", "pin", "tool"]
    assert set(answer["changed_part_ids"]) == {"robot", "arm"}


def test_out_of_a_sub_assembly_with_a_mate_to_a_part_that_stays_inside():
    # arm's own mate m3 link~pin; pin moves out to the root: the mate moves up to the root with a new id, both references re-expressed.
    _robot(root_mates=[], arm2=False)
    answer = _move("robot", ["arm", "pin"], [])
    assert answer["path"] == ["pin"]
    assert _mates("arm") == {}
    (moved,) = answer["mates_moved"]
    assert moved["old_part_id"] == "arm" and moved["old_id"] == "m3" and moved["new_part_id"] == "robot" and moved["new_id"] != "m3"
    assert _mates("robot") == {moved["new_id"]: ["arm/link", "pin"]}


def test_out_of_a_sub_assembly_placed_twice_a_root_mate_through_the_second_placement_is_dropped():
    # m1 reaches arm/link, m2 reaches the same occurrence through arm2: moving arm/link out carries m1 and drops m2.
    _robot(root_mates=[_mate("m1", "base", "arm/link"), _mate("m2", "base", "arm2/link")], arm_mates=[])
    dry = _move("robot", ["arm", "link"], [], dry_run=True)
    assert dry["old_parent_placements"] == 2 and dry["target_placements"] == 1
    assert [d["mate"]["id"] for d in dry["mates_dropped"]] == ["m2"]
    assert dry["mates_dropped"][0]["part_id"] == "robot"
    assert dry["mates_dropped"][0]["mate"]["references"][1]["occurrence_id"] == "arm2/link"  # in full
    answer = _move("robot", ["arm", "link"], [])
    assert [d["mate"]["id"] for d in answer["mates_dropped"]] == ["m2"]
    assert _mates("robot") == {"m1": ["base", "link"]}


def test_a_move_under_a_sub_assembly_whose_part_is_mated_at_the_root_rewrites_the_root_mate():
    # The arm sub-assembly (mated at the root through arm/link) moves into tool: m1 follows it.
    _robot(arm2=False)
    answer = _move("robot", ["arm"], ["tool"])
    assert answer["path"] == ["tool", "arm"]
    assert _mates("robot") == {"m1": ["base", "tool/arm/link"]}
    assert _mates("arm") == {"m3": ["link", "pin"]}  # inside the moved Part: untouched


def test_a_root_mate_whose_references_both_end_up_in_the_target_moves_down():
    # m5 tool~arm/link at the root; tool moves into arm, so both references sit under arm: the mate moves to arm, a new id.
    _robot(root_mates=[_mate("m5", "tool", "arm/link")], arm_mates=[], arm2=False)
    answer = _move("robot", ["tool"], ["arm"])
    (moved,) = answer["mates_moved"]
    assert moved["new_part_id"] == "arm" and moved["old_part_id"] == "robot"
    assert _mates("robot") == {}
    assert _mates("arm") == {moved["new_id"]: ["tool", "link"]}


def test_the_world_pose_is_kept_under_a_rotated_and_translated_parent_and_target():
    _robot(root_mates=[], arm_mates=[], arm2=False)
    probe = (3.0, -4.0, 12.5)
    before = _point(_world(["arm", "link"]), probe)
    _move("robot", ["arm", "link"], ["tool"])
    after = _point(_world(["tool", "link"]), probe)
    assert all(abs(a - b) < 1e-9 for a, b in zip(before, after))
    # And back out to the root, through two rotated frames.
    origin = _point(_world(["tool", "link"]), (0.0, 0.0, 0.0))
    _move("robot", ["tool", "link"], [])
    assert all(abs(a - b) < 1e-9 for a, b in zip(origin, _point(_world(["link"]), (0.0, 0.0, 0.0))))


def test_an_id_clash_in_the_target_gives_a_new_id_and_the_mates_follow_it():
    # The root has its own "pin"... no: the target arm already has "link"; the root's base moves into arm under a clashing name.
    _import(
        "robot",
        [
            _with(_part("robot", "Robot", [_occ("link", "plate"), _occ("arm", "arm")]), [_mate("m1", "link", "arm/pin")]),
            _with(_part("arm", "Arm", [_occ("link", "plate"), _occ("pin", "plate")]), []),
            _part("plate", "Plate"),
        ],
    )
    answer = _move("robot", ["link"], ["arm"])
    new_id = answer["occurrence_id"]
    assert new_id != "link" and answer["path"] == ["arm", new_id]
    assert _ids("arm") == ["link", "pin", new_id]
    (moved,) = answer["mates_moved"]  # both ends now under arm
    assert _mates("arm") == {moved["new_id"]: [new_id, "pin"]}


@pytest.mark.parametrize(
    "from_, to_parent, kind",
    [
        (["nope"], [], "occurrence_not_found"),
        (["arm", "nope"], [], "occurrence_not_found"),
        (["base"], ["nope"], "occurrence_not_found"),
        (["base"], ["tool", "grip"], "target_not_assembly"),  # a part
        (["base"], ["gone"], "target_not_assembly"),  # a missing file
        (["arm"], ["arm"], "cycle"),  # into itself
        (["arm"], ["arm2"], "cycle"),  # one placement of a Part onto its other placement
        (["tool"], ["arm", "link"], "target_not_assembly"),
    ],
)
def test_refusals_change_nothing(from_, to_parent, kind):
    _robot()
    _make_real_part("plate")  # a part with features (a featureless Part with no occurrences is an empty assembly: item 9)
    get_part_or_404("robot").occurrences.append(get_part_or_404("robot").occurrences[0].__class__(id="gone", external_ref="parts/gone.didsa"))
    before = _export()
    answer = _move("robot", from_, to_parent, expect=422)
    assert answer["detail"]["type"] == kind
    assert _export() == before


def test_a_part_placing_the_target_three_levels_down_is_a_cycle():
    # outer places mid, mid places inner, inner places leaf-holder "deep" (an assembly). Moving outer into deep is a cycle.
    _import(
        "root",
        [
            _part("root", "Root", [_occ("outer", "outer"), _occ("x", "plate")]),
            _part("outer", "Outer", [_occ("mid", "mid")]),
            _part("mid", "Mid", [_occ("inner", "inner")]),
            _part("inner", "Inner", [_occ("deep", "deep")]),
            _part("deep", "Deep", [_occ("p", "plate")]),
            _part("plate", "Plate"),
        ],
    )
    assert _move("root", ["outer"], ["outer", "mid", "inner", "deep"], expect=422)["detail"]["type"] == "cycle"
    # The same target Part reached another way (a second, separate placement of Deep at the root) is still a cycle.
    root = get_part_or_404("root")
    root.occurrences.append(root.occurrences[1].__class__(id="deep2", part_id="deep", external_ref="parts/deep.didsa"))
    assert _move("root", ["outer"], ["deep2"], expect=422)["detail"]["type"] == "cycle"
    assert _move("root", ["x"], ["deep2"])["path"] == ["deep2", "x"]  # a plain part goes in


def test_before_from_the_old_level_is_refused():
    _robot()
    assert _move("robot", ["arm", "pin"], [], before="link", expect=422)["detail"]["type"] == "before_not_in_target"
    assert _move("robot", ["tool"], ["arm"], before="tool", expect=422)["detail"]["type"] == "before_not_in_target"
    assert _move("robot", ["arm", "pin"], [], before="tool")["path"] == ["pin"]
    assert _ids("robot") == ["base", "arm", "arm2", "pin", "tool"]


def test_pattern_members_are_refused():
    _robot()
    robot = get_part_or_404("robot")
    from app.document.models import ComponentPattern, ComponentPatternType

    robot.component_patterns.append(
        ComponentPattern(id="pat", pattern_type=ComponentPatternType.LINEAR, source_occurrence_ids=["base"], count=3, spacing=10.0, direction=(1.0, 0.0, 0.0))
    )
    assert _move("robot", ["base"], ["tool"], expect=422)["detail"]["type"] == "pattern_member"
    assert _move("robot", ["base#pattern:pat:1"], ["tool"], expect=422)["detail"]["type"] == "pattern_member"


def test_dry_run_changes_nothing_and_answers_what_the_real_call_does():
    _robot(root_mates=[_mate("m1", "base", "arm/link"), _mate("m2", "base", "arm2/link")])
    before = _export()
    dry = _move("robot", ["arm", "link"], [], dry_run=True)
    assert _export() == before
    assert dry["dry_run"] and dry["undo"] is None
    real = _move("robot", ["arm", "link"], [])
    assert not real["dry_run"] and real["undo"] is not None
    strip = lambda a: {k: v for k, v in a.items() if k not in ("dry_run", "undo", "mates_moved")}  # noqa: E731
    assert strip(dry) == strip(real)
    assert [(m["old_part_id"], m["old_id"], m["new_part_id"]) for m in dry["mates_moved"]] == [
        (m["old_part_id"], m["old_id"], m["new_part_id"]) for m in real["mates_moved"]
    ]


def test_undo_gives_back_the_document_exactly_and_refuses_a_stale_snapshot():
    # A moved mate (m3 goes up), a dropped mate (m2), a rewritten one (m1), a clash-renamed occurrence and folder members.
    _robot(root_mates=[_mate("m1", "base", "arm/link"), _mate("m2", "base", "arm2/pin")])
    robot = get_part_or_404("robot")
    robot.occurrences.append(robot.occurrences[0].__class__(id="pin", part_id="plate", external_ref="parts/plate.didsa"))
    folder = client.post("/document/parts/arm/tree-folders", json={"name": "Pins", "occurrence_ids": ["pin"]}).json()
    before = _export()
    answer = _move("robot", ["arm", "pin"], [])
    assert answer["occurrence_id"] != "pin"  # the root already had a "pin"
    assert [d["mate"]["id"] for d in answer["mates_dropped"]] == ["m2"]
    assert answer["mates_moved"] and get_part_or_404("arm").tree_folders[0].occurrence_ids == []  # join item (a)
    assert folder["id"]
    restored = _undo("robot", answer["undo"])
    assert set(restored["restored_part_ids"]) == set(answer["changed_part_ids"])
    assert _export() == before
    # Stale: move again, change the target, then undo.
    again = _move("robot", ["tool"], ["arm"])
    _move("robot", ["base"], [])  # the root's order changes
    assert _undo("robot", again["undo"], expect=409)["detail"]["type"] == "stale_undo"
    # A snapshot that does not read is a 422, and changes nothing.
    snapshot = _move("robot", ["arm", "link"], ["arm", "tool"])["undo"]
    snapshot["parts"][0]["before"]["occurrences"] = [{"no_id": True}]
    current = _export()
    assert _undo("robot", snapshot, expect=422)["detail"]["type"] == "invalid_undo"
    assert _export() == current


def test_a_failure_part_way_leaves_nothing_changed(monkeypatch):
    _robot()
    before = _export()

    def boom(*args, **kwargs):
        raise RuntimeError("part-way")

    monkeypatch.setattr(occurrence_moves._Carry, "carry_scene_overrides", boom)
    with pytest.raises(RuntimeError):
        _move("robot", ["arm", "link"], [])
    assert _export() == before


def test_join_items_a_moved_occurrence_leaves_its_old_folders_and_can_land_in_a_target_folder():
    _robot(arm2=False)
    old = client.post("/document/parts/arm/tree-folders", json={"name": "Old", "occurrence_ids": ["link", "pin"]}).json()
    new = client.post("/document/parts/tool/tree-folders", json={"name": "New", "occurrence_ids": ["grip"]}).json()
    answer = _move("robot", ["arm", "pin"], ["tool"], folder_id=new["id"])
    assert [f.occurrence_ids for f in get_part_or_404("arm").tree_folders] == [["link"]]  # (a)
    assert [f.occurrence_ids for f in get_part_or_404("tool").tree_folders] == [["grip", answer["occurrence_id"]]]  # (b)
    assert old["id"]
    # A folder the target does not have is refused (nothing changes); a reorder into a folder of its own level works.
    before = _export()
    assert _move("robot", ["arm", "link"], ["tool"], folder_id=old["id"], expect=422)["detail"]["type"] == "folder_not_found"
    assert _export() == before
    _move("robot", ["tool", "grip"], ["tool"], folder_id=new["id"])
    assert get_part_or_404("tool").tree_folders[0].occurrence_ids == ["pin", "grip"]


def test_appearance_and_scene_overrides_follow_or_are_dropped():
    _robot(root_mates=[], arm_mates=[])
    robot = get_part_or_404("robot")
    from app.document.appearance import Appearance
    from app.document.models import AppearanceOverride, Scene, SceneOverride

    robot.appearance_overrides = [
        AppearanceOverride(appearance=Appearance(colour="#FF0000"), path="arm/link"),
        AppearanceOverride(appearance=Appearance(colour="#00FF00"), path="arm2/link"),
    ]
    shift = RigidTransform(translation=(1.0, 2.0, 3.0))
    robot.scenes = [Scene(id="s", name="S", overrides=[SceneOverride(path="arm/link", transform=shift), SceneOverride(path="arm2/link", hidden=True)])]
    world_before = compose(_world(["arm"]), shift)
    answer = _move("robot", ["arm", "link"], ["tool"])
    assert [o.path for o in robot.appearance_overrides] == ["tool/link"]
    assert answer["appearance_overrides_dropped"] == 1 and answer["scene_overrides_dropped"] == 1
    (carried,) = robot.scenes[0].overrides
    assert carried.path == "tool/link"
    world_after = compose(_world(["tool"]), carried.transform)  # the scene pose kept in the new parent's frame
    for a, b in zip(_point(world_before, (1.0, 1.0, 1.0)), _point(world_after, (1.0, 1.0, 1.0))):
        assert math.isclose(a, b, abs_tol=1e-9)


def test_a_native_file_written_before_d2_loads_unchanged():
    # The move adds nothing to the file format: a document round-trips through import and export as before.
    _robot()
    first = _export()
    assert client.post("/document/import/native", json=first).status_code == 200
    assert _export() == first


# --- high-review fixes ---------------------------------------------------------------------------------------------------------------


def test_a_before_in_the_target_that_shares_the_moved_id_is_accepted():
    # The target arm has its own "link"; the root's "link" moves in just before it, under a new id (the clash case).
    _import(
        "robot",
        [
            _part("robot", "Robot", [_occ("link", "plate"), _occ("arm", "arm")]),
            _part("arm", "Arm", [_occ("pin", "plate"), _occ("link", "plate")]),
            _part("plate", "Plate"),
        ],
    )
    answer = _move("robot", ["link"], ["arm"], before="link")
    assert _ids("arm") == ["pin", answer["occurrence_id"], "link"]


def test_the_undo_refuses_to_close_a_cycle():
    # pin (Part "pin") leaves arm; then Part "pin" is made to place arm (fine now). Putting pin back into arm would close a cycle.
    _import(
        "robot",
        [
            _part("robot", "Robot", [_occ("arm", "arm")]),
            _part("arm", "Arm", [_occ("pin", "pin"), _occ("link", "plate")]),
            _part("pin", "Pin", [_occ("bolt", "plate")]),
            _part("plate", "Plate"),
        ],
    )
    answer = _move("robot", ["arm", "pin"], [])
    assert "pin" not in answer["changed_part_ids"]
    pin = get_part_or_404("pin")
    pin.occurrences.append(pin.occurrences[0].__class__(id="inner_arm", part_id="arm", external_ref="parts/arm.didsa"))
    before = _export()
    refused = _undo("robot", answer["undo"], expect=409)["detail"]
    assert refused["type"] == "stale_undo" and refused["part_ids"] == ["arm"]
    assert _export() == before


def test_a_no_op_position_with_a_folder_puts_it_in_the_folder():
    _robot(arm2=False)
    folder = client.post("/document/parts/robot/tree-folders", json={"name": "F", "occurrence_ids": []}).json()
    answer = _move("robot", ["tool"], [], before="tool", folder_id=folder["id"])
    assert answer["kind"] == "reorder" and answer["changed"]
    assert get_part_or_404("robot").tree_folders[0].occurrence_ids == ["tool"]
    assert _ids("robot") == ["base", "arm", "tool"]
    again = _move("robot", ["tool"], [], before="tool", folder_id=folder["id"])
    assert again["kind"] == "none" and not again["changed"]


def test_the_call_must_name_the_document_root():
    _robot()
    assert _move("arm", ["pin"], [], expect=422)["detail"]["type"] == "not_root"


def test_a_dry_run_does_not_bump_the_document_revision():
    _robot()
    revision = client.get("/document/parts/robot/occurrences").headers["x-document-revision"]
    _move("robot", ["tool"], ["arm"], dry_run=True)
    assert client.get("/document/parts/robot/occurrences").headers["x-document-revision"] == revision
    _move("robot", ["tool"], ["arm"])
    assert client.get("/document/parts/robot/occurrences").headers["x-document-revision"] != revision


# --- manager review fixes ------------------------------------------------------------------------------------------------------------


def _face_ref(path, body_id, index):
    return {"occurrence_id": path, "subshape_ref": {"body_id": body_id, "shape_type": "face", "index": index}, "plane_ref": None, "point_ref": None}


@pytest.mark.parametrize("repick", [False, True])
def test_listing_the_mates_after_a_move_does_not_make_the_undo_stale(repick):
    """Finding 2: `GET .../mates` re-validates references and persists what it finds (a re-found index). That is not a change by the
    user: the undo still works. A re-pick of the reference (another face of the same body) is one: the undo is stale (medium review
    of the fix)."""
    from tests.test_feature_insert_before import _box

    plate_id, _, body_id = _box()
    exported = _export()
    asm = _with(
        _part("asm", "Asm", [_occ("a", plate_id, fixed=True), _occ("sub", "sub", transform=_tf((50.0, 0.0, 0.0)))]),
        [{"id": "m", "type": "coincident", "references": [_face_ref("a", body_id, 0), _face_ref("sub/c", body_id, 1)], "value": None, "flipped": False, "suppressed": False}],
    )
    sub = _part("sub", "Sub", [_occ("c", plate_id)])
    payload = {**exported, "document": {**exported["document"], "root_part_id": "asm", "parts": [*exported["document"]["parts"], asm, sub]}}
    assert client.post("/document/import/native", json=payload).status_code == 200
    before = _export()  # the export re-validates too (and persists): taken before the drift
    # A drifted reference: face 0's signature stored with index 1 (as after an upstream edit renumbered the faces).

    from app.document.models import SubShapeRef, SubShapeType
    from app.document.router import compute_part_bodies
    from app.document.subshape_identity import measure_signature

    body = compute_part_bodies(get_part_or_404(plate_id))[body_id]
    face0 = SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=0)
    mate = get_part_or_404("asm").mates[0]
    drifted = dataclasses.replace(face0, index=1, signature=measure_signature(body, face0, 0))
    mate.references = [dataclasses.replace(mate.references[0], subshape_ref=drifted), mate.references[1]]
    before_ref = get_part_or_404("asm").mates[0].references[0].subshape_ref
    answer = _move("asm", ["a"], ["sub"])
    (moved,) = answer["mates_moved"]
    assert client.get("/document/parts/sub/mates").status_code == 200
    stored = next(m for m in get_part_or_404("sub").mates if m.id == moved["new_id"])
    assert stored.references[0].subshape_ref.index == 0 != before_ref.index  # the listing did persist a re-found index
    if repick:
        face2 = SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=2)
        face2 = dataclasses.replace(face2, signature=measure_signature(body, face2, 2))
        stored.references = [dataclasses.replace(stored.references[0], subshape_ref=face2), stored.references[1]]
        response = client.post("/document/parts/asm/occurrence-moves/undo", json=answer["undo"])
        assert response.status_code == 409 and response.json()["detail"]["type"] == "stale_undo", response.text
        return
    _undo("asm", answer["undo"])
    restored = _export()

    def unsigned(value):  # the drift's signature is the only difference (the test put it there)
        if isinstance(value, dict):
            return {k: unsigned(v) for k, v in value.items() if k != "signature"}
        return [unsigned(v) for v in value] if isinstance(value, list) else value

    strip = lambda doc: unsigned([p for p in doc["document"]["parts"] if p["id"] in ("asm", "sub")])  # noqa: E731
    assert strip(restored) == strip(before)
    assert get_part_or_404("asm").mates[0].references[0].subshape_ref.signature == drifted.signature


def _floats(value):
    """Every JSON number as a float, as GDScript reads them."""
    if isinstance(value, bool):
        return value
    if isinstance(value, int):
        return float(value)
    if isinstance(value, dict):
        return {k: _floats(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_floats(v) for v in value]
    return value


def test_an_undo_that_went_through_a_float_only_client_still_reads():
    """Item 3: a face index sent back as `3.0` is read as 3; a non-whole one is refused (422 `invalid_undo`)."""
    _robot(root_mates=[{**_mate("mf", "base", "arm/link"), "references": [_face_ref("base", "b1", 3), _face_ref("arm/link", "b2", 4)]}], arm_mates=[])
    before = _export()
    answer = _move("robot", ["arm", "link"], [])
    _undo("robot", _floats(answer["undo"]))
    assert _export() == before
    index = get_part_or_404("robot").mates[0].references[0].subshape_ref.index
    assert index == 3 and type(index) is int
    again = _move("robot", ["arm", "link"], [])
    mate_entry = next(p for p in again["undo"]["parts"] if p["part_id"] == "robot")
    mate_entry["before"]["mates"][0]["references"][0]["subshape_ref"]["index"] = 3.5
    assert _undo("robot", again["undo"], expect=422)["detail"]["type"] == "invalid_undo"


def test_a_lineage_index_that_is_not_whole_is_refused_not_cut():
    """Medium review of the fix: the parsers' `int()` cut `3.5` to 3 before the whole-number check could see it."""
    from app.document.native_format import NativeFormatError, _lineage_from_dict

    lineage = {"feature_id": "f", "body_id": "b", "index": 3.5, "signature": {}, "kind": "face"}
    with pytest.raises(NativeFormatError):
        _lineage_from_dict(lineage)


def test_the_answer_is_built_before_the_commit(monkeypatch):
    """Item 5: a failure while building the answer leaves the move unmade, never made without its undo."""
    _robot()
    before = _export()

    def boom(*args, **kwargs):
        raise RuntimeError("while answering")

    monkeypatch.setattr(occurrence_moves, "_placements", boom)
    with pytest.raises(RuntimeError):
        _move("robot", ["arm", "link"], [])
    assert _export() == before


@pytest.mark.parametrize("query, bumps", [("dry_run=1", False), ("dry_run=yes", False), ("dry_run=true&dry_run=false", True), ("dry_run=false", True)])
def test_the_dry_run_is_read_as_fastapi_reads_it(query, bumps):
    """Item 7: the revision rule reads `dry_run` as the route does (the last value; FastAPI's true spellings)."""
    _robot()
    revision = client.get("/document/parts/robot/occurrences").headers["x-document-revision"]
    response = client.post(f"/document/parts/robot/occurrence-moves?{query}", json={"from": ["tool"], "to_parent": ["arm"]})
    assert response.status_code == 200 and response.json()["dry_run"] is not bumps
    assert (client.get("/document/parts/robot/occurrences").headers["x-document-revision"] != revision) is bumps


def test_a_reorder_between_two_placements_answers_the_path_through_to_parent():
    """Item 8: the new path is read through `to_parent`."""
    _robot()
    answer = _move("robot", ["arm", "pin"], ["arm2"], before="link")
    assert answer["kind"] == "reorder" and answer["path"] == ["arm2", "pin"]
    assert _ids("arm") == ["pin", "link"]


def test_a_sub_assembly_a_move_emptied_can_take_a_component_back():
    """Item 9: a Part with neither occurrences nor features is an empty assembly, not a part."""
    _robot(arm2=False)
    _move("robot", ["tool", "grip"], [])
    assert _ids("tool") == []
    assert _move("robot", ["grip"], ["tool"])["path"] == ["tool", "grip"]
    # A real part (it has features) is still refused.
    get_part_or_404("tool").occurrences.clear()
    _make_real_part("tool")
    assert _move("robot", ["base"], ["tool"], expect=422)["detail"]["type"] == "target_not_assembly"


# --- D2.1 ---------------------------------------------------------------------------------------------------------------------------


def _drift_setup():
    """Root `asm` places the box twice-levelled (`a`, and `sub/c`), with a mate between their top faces; the box's extrude is then edited
    (depth 10 -> 15: same topology, the top face moved). Returns (box id, extrude id, body id, the top face's index)."""
    from tests.test_feature_insert_before import _box, _top_face_index

    plate_id, _, extrude_id = _box()
    body_id = extrude_id  # a boss extrude's body takes the feature's id (see `_box`'s use in the test above)
    top = _top_face_index(plate_id, body_id, 10.0)
    exported = _export()
    mate = {
        "id": "m",
        "type": "coincident",
        "references": [_face_ref("a", body_id, top), _face_ref("sub/c", body_id, top)],
        "value": None,
        "flipped": False,
        "suppressed": False,
    }
    asm = _with(_part("asm", "Asm", [_occ("a", plate_id, fixed=True), _occ("sub", "sub", transform=_tf((50.0, 0.0, 0.0)))]), [mate])
    sub = _part("sub", "Sub", [_occ("c", plate_id)])
    payload = {**exported, "document": {**exported["document"], "root_part_id": "asm", "parts": [*exported["document"]["parts"], asm, sub]}}
    assert client.post("/document/import/native", json=payload).status_code == 200
    assert client.get("/document/parts/asm/mates").status_code == 200  # adopts the signatures
    signed = get_part_or_404("asm").mates[0].references[0].subshape_ref
    assert signed.signature is not None and signed.index == top
    response = client.patch(f"/document/parts/{plate_id}/extrude-features/{extrude_id}", json={"end_distance": 15.0})
    assert response.status_code == 200, response.text
    return plate_id, extrude_id, body_id, top


def test_the_undo_survives_a_signature_a_listing_stored_at_the_same_index():
    """D2.1: a child Part's extrude depth is edited (same topology), the move is made, then `GET .../mates` re-validates and stores the
    face's new signature at the same index. The undo still works (it answered 409 `stale_undo` before)."""
    _, _, body_id, top = _drift_setup()
    answer = _move("asm", ["a"], ["sub"])
    (moved,) = answer["mates_moved"]
    left = get_part_or_404("sub").mates[0].references[0].subshape_ref
    assert client.get("/document/parts/sub/mates").status_code == 200
    stored = next(m for m in get_part_or_404("sub").mates if m.id == moved["new_id"]).references[0].subshape_ref
    assert stored.index == top == left.index and stored.signature != left.signature  # the listing stored a new signature, same index
    _undo("asm", answer["undo"])
    assert _ids("asm") == ["a", "sub"] and _ids("sub") == ["c"]
    assert [m.id for m in get_part_or_404("asm").mates] == ["m"]


def test_a_re_pick_after_a_drifted_listing_still_makes_the_undo_stale():
    """D2.1: the undo accepts what a re-validation stores, not a pick: another face of the same body is a change."""
    from app.document.models import SubShapeRef, SubShapeType
    from app.document.router import compute_part_bodies
    from app.document.subshape_identity import measure_signature

    plate_id, _, body_id, top = _drift_setup()
    answer = _move("asm", ["a"], ["sub"])
    assert client.get("/document/parts/sub/mates").status_code == 200
    stored = get_part_or_404("sub").mates[0]
    body = compute_part_bodies(get_part_or_404(plate_id))[body_id]
    other = SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=(top + 1) % 6)
    other = dataclasses.replace(other, signature=measure_signature(body, other, other.index))  # a pick stores a signature measured at its index
    stored.references = [dataclasses.replace(stored.references[0], subshape_ref=other), stored.references[1]]
    response = client.post("/document/parts/asm/occurrence-moves/undo", json=answer["undo"])
    assert response.status_code == 409 and response.json()["detail"]["type"] == "stale_undo", response.text
    assert _ids("sub") == ["c", "a"]  # nothing was put back


def test_the_undo_names_the_documents_root_as_the_move_does():
    """D2-4: the undo's `part_id` must be the root Part, not any Part that exists."""
    _robot()
    answer = _move("robot", ["tool"], ["arm"])
    refused = _undo("arm", answer["undo"], expect=422)
    assert refused["detail"]["type"] == "not_root" and refused["detail"]["root_part_id"] == "robot"
    assert _ids("arm") == ["link", "pin", "tool"]  # not put back
    _undo("robot", answer["undo"])
    assert _ids("arm") == ["link", "pin"]


def test_a_route_that_fails_at_the_bar_leaves_the_real_parts_appearance_alone(monkeypatch):
    """D2-7: a real route (a STEP import that colours its body, then fails building its answer) at the bar. The stand-in owns its
    containers, so the `body_appearances.setdefault` it made is not on the real Part afterwards; when the route
    succeeds they are kept."""
    import base64
    from types import SimpleNamespace

    from app.document import router as router_module
    from tests.test_feature_insert_before import _box

    plate_id, _, extrude_id = _box()
    try:
        part = get_part_or_404(plate_id)
        monkeypatch.setattr(router_module, "resolve_import", lambda feature: object())
        monkeypatch.setattr(router_module, "extract_step_metadata", lambda data: None)
        monkeypatch.setattr(router_module, "shape_has_solid", lambda shape: True)
        from app.document import import_colours

        monkeypatch.setattr(import_colours, "colour_index", lambda fmt, data: SimpleNamespace(dominant_colour=lambda shape: (1.0, 0.0, 0.0)))
        real_response = router_module._feature_response
        monkeypatch.setattr(router_module, "_feature_response", lambda *a, **k: (_ for _ in ()).throw(RuntimeError("fails at the bar")))
        body = {"source_format": "step", "data_base64": base64.b64encode(b"x").decode()}
        before_features = [f.id for f in part.features]
        with pytest.raises(RuntimeError):
            client.post(f"/document/parts/{plate_id}/import-features", params={"insert_before": extrude_id}, json=body)
        assert part.body_appearances == {} and [f.id for f in part.features] == before_features
        monkeypatch.setattr(router_module, "_feature_response", real_response)
        response = client.post(f"/document/parts/{plate_id}/import-features", params={"insert_before": extrude_id}, json=body)
        assert response.status_code in (200, 201), response.text
        assert len(part.body_appearances) == 1 and [f.id for f in part.features][-1] == extrude_id  # kept, and stored before the bar
    finally:
        # The Part ends up with an import of one byte and a made-up colour: left in the shared store, a later whole-document round trip fails.
        get_document().parts.pop(plate_id, None)


def test_a_valence_that_is_not_whole_is_refused_not_cut():
    """D2-8: `valence: 3.5` in an undo's vertex signature is 422 `invalid_undo`, not valence 3; `3.0` still reads."""
    _robot(root_mates=[], arm_mates=[])
    vertex = {
        "body_id": "b",
        "shape_type": "vertex",
        "index": 0,
        "signature": {"kind": "vertex", "position": [0.0, 0.0, 0.0], "valence": 3, "face_normals": [], "face_kinds": [], "edge_directions": [], "body_diagonal": 1.0},
    }
    root_mate = {**_mate("mv", "base", "arm/link"), "references": [{**_ref("base"), "subshape_ref": vertex, "plane_ref": None}, _face_ref("arm/link", "b2", 4)]}
    get_part_or_404("robot").mates = []
    from app.document.native_format import assembly_state_from_dict

    answer = _move("robot", ["tool"], ["arm"])
    entry = next(p for p in answer["undo"]["parts"] if p["part_id"] == "robot")
    entry["before"]["mates"] = [root_mate]
    for valence, expect in ((3.5, 422), (3.0, None)):
        root_mate["references"][0]["subshape_ref"]["signature"]["valence"] = valence
        if expect:
            assert _undo("robot", answer["undo"], expect=expect)["detail"]["type"] == "invalid_undo"
        else:
            state = assembly_state_from_dict(entry["before"], get_part_or_404("robot"), set(get_document().parts))
            assert state.mates[0].references[0].subshape_ref.signature.valence == 3


@pytest.mark.parametrize("field", ["appearance_overrides", "scenes", "occurrences", "tree_folders"])
def test_a_change_to_another_field_of_a_mated_part_still_makes_the_undo_stale(field):
    """High review of D2.1: the re-validation pass must not hide a change to the Part's overrides, scenes, occurrences or folders (the
    first comparison fails on the mate-free fields, the second used to compare them with themselves)."""
    from app.document.appearance import Appearance
    from app.document.models import AppearanceOverride, Scene, TreeFolder

    _robot()  # root mate m1 base~arm/link: the root Part has mates
    answer = _move("robot", ["tool"], ["arm"])
    robot = get_part_or_404("robot")
    assert robot.mates
    if field == "appearance_overrides":
        robot.appearance_overrides = [AppearanceOverride(appearance=Appearance(colour="#FF0000"), path="base")]
    elif field == "scenes":
        robot.scenes = [Scene(id="s", name="S", overrides=[])]
    elif field == "occurrences":
        robot.occurrences[0].transform = RigidTransform(translation=(9.0, 0.0, 0.0))
    else:
        robot.tree_folders = [TreeFolder(id="f", name="F", occurrence_ids=["base"])]
    response = client.post("/document/parts/robot/occurrence-moves/undo", json=answer["undo"])
    assert response.status_code == 409 and response.json()["detail"]["type"] == "stale_undo", response.text
    assert _ids("arm") == ["link", "pin", "tool"]
