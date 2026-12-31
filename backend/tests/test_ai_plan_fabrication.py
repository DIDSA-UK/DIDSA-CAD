"""An AI plan's `fabrication` step: the names it takes, the dry run, the members as bodies, and the call that builds it for real
(docs/fabrications-worker-briefs.md, brief G). The app's half is `client/test/ai_plan_fabrication_test.dart`."""

import pytest

from app.sketch.store import all_sketches
from tests.wall_helpers import client, new_part, ok

# 1200 x 600 and 750 high outside, in 40 box: the lines are the middles of the tubes.
TABLE = {"local_id": "s", "kind": "sketch_3d", "box_frame": {"width": 1160, "depth": 560, "height": 730, "feet": False}}
PORTAL = {
    "local_id": "s",
    "kind": "sketch_3d",
    "points": {
        "foot_l": [0, 0, 0],
        "eaves_l": [0, 3000, 0],
        "ridge": [4000, 3800, 0],
        "eaves_r": [8000, 3000, 0],
        "foot_r": [8000, 0, 0],
    },
    "lines": [["foot_l", "eaves_l"], ["eaves_l", "ridge"], ["ridge", "eaves_r"], ["eaves_r", "foot_r"]],
}
LEG = "bottom_front_left-top_front_left"
RAIL = "top_front_left-top_front_right"


def member(lines="all", section="SHS 40x40x3", material="S275", **more) -> dict:
    return {"lines": lines, "section": section, "material": material, **more}


def frame(*members: dict, **more) -> dict:
    return {"local_id": "f", "kind": "fabrication", "sketch": "s", "members": list(members) or [member()], **more}


def validate(part_id: str, *steps, **more) -> dict[str, dict]:
    body = {"version": 1, "steps": list(steps), **more}
    response = ok(client.post(f"/document/parts/{part_id}/ai-plan/validate", json=body), 200)
    return {result["local_id"]: result for result in response["results"]}


def run(*steps, **more) -> dict:
    """The result of the last step."""
    return validate(new_part(), *steps, **more)[steps[-1]["local_id"]]


def error(*steps, **more) -> dict:
    result = run(*steps, **more)
    assert not result["ok"], result
    return result["error"]


def build(part_id: str, sketch: dict, step: dict, **params) -> dict:
    made = ok(client.post(f"/document/parts/{part_id}/ai-sketch-3d-features", json=sketch, params=params))
    step = {**step, "sketch": made["id"]}
    return ok(client.post(f"/document/parts/{part_id}/ai-fabrication-features", json=step, params=params))


def sections(made: dict) -> dict[str, str]:
    return {used["key"]: used["section"]["name"] for used in made["state"]["sections"]}


def of_line(made: dict, line: str) -> dict:
    """The member that is made of a line."""
    body = made["member_bodies"][line][0]
    return next(m for m in made["members"] if m["body_id"] == body)


def features(part_id: str) -> list[dict]:
    return ok(client.get(f"/document/parts/{part_id}/features"), 200)


def test_health_lists_it() -> None:
    assert "ai_plan.fabrication" in client.get("/health").json()["api_features"]


# --- The dry run, and the frame it makes ----------------------------------------------------------------------------------------------------


def test_the_dry_run_of_a_table_reports_it_and_saves_nothing() -> None:
    part = new_part()
    sketches_before = set(all_sketches())

    result = validate(part, TABLE, frame())["f"]

    assert result["ok"], result
    assert result["warnings"] == []
    report = "\n".join(result["report"])
    assert result["report"][0].startswith("8 members, 6.28 m of section, 20.7 kg")
    assert "cut list: 4 x SHS 40x40x3, 750.0 mm, ends square and square" in report
    assert "loose ends (no other member there): bottom_back_left, bottom_back_right, bottom_front_left, bottom_front_right" in report
    assert "\"S275\" is taken as S275J2H Steel" in report
    assert "family \"shs_hot\"" in report
    assert features(part) == [] and set(all_sketches()) == sketches_before


def test_a_table_built() -> None:
    part = new_part()
    made = build(part, TABLE, frame())

    assert made["type"] == "fabrication" and made["warnings"] == []
    assert len(made["members"]) == 8 and len(made["member_bodies"]) == 8
    assert {m["material"]["name"] for m in made["state"]["sections"]} == {"S275J2H Steel"}
    assert of_line(made, LEG)["length_mm"] == pytest.approx(750)  # up through to the top of the rails
    assert len(features(part)) == 2
    cut_list = ok(client.post(f"/document/parts/{part}/cut-list", json={}), 200)
    assert cut_list["totals"]["mass_kg"] == pytest.approx(20.7, abs=0.1)


def test_a_portal_frame_with_its_joints_has_no_warnings() -> None:
    step = frame(
        member(section="UB 203x133x25", material="S355"),
        joints=[{"at": point, "type": "mitre"} for point in ("eaves_l", "ridge", "eaves_r")],
    )
    result = validate(new_part(), PORTAL, step)["f"]
    assert result["ok"] and result["warnings"] == [], result
    assert result["report"][0].startswith("4 members, 14.5 m of section, 355 kg")

    made = build(new_part(), PORTAL, step)
    assert made["warnings"] == []
    assert [joint["kind"] for joint in made["joints"] if len(joint["ends"]) == 2] == ["mitre"] * 3
    assert all(joint["chosen"] for joint in made["joints"] if len(joint["ends"]) == 2)


def test_a_later_entry_wins_and_the_rest_stay_with_all() -> None:
    step = frame(member(), member([RAIL], "SHS 40x40x2.5"), member([LEG], "shs 40 X 40 x 3.0", turn=90))
    made = build(new_part(), TABLE, step)

    names = sections(made)
    assert names[of_line(made, RAIL)["section"]] == "SHS 40x40x2.5"
    assert sorted(names.values()) == ["SHS 40x40x2.5", "SHS 40x40x3"]  # one key for one section, however it was written
    whole = made["state"]["sources"][0]
    assert whole["sketch_feature_id"] and len(whole["except"]) == 2
    assert [choice["turn"] for choice in made["state"]["members"].values() if choice["turn"]] == [90]


def test_all_after_a_line_takes_it_back() -> None:
    made = build(new_part(), TABLE, frame(member([RAIL], "SHS 40x40x2.5"), member()))
    assert list(sections(made).values()) == ["SHS 40x40x3"]
    assert len(made["state"]["sources"]) == 1


def test_lines_with_no_section_are_said() -> None:
    result = run(TABLE, frame(member([RAIL, LEG])))
    assert result["report"][0].startswith("2 members")
    assert any(line.startswith("lines with no section, so no member:") for line in result["report"])


def test_the_parts_material_counts_for_a_member_without_one() -> None:
    step = frame(member(material=None))
    result = run(TABLE, step)
    assert "no mass (a material is missing)" in result["report"][0]
    assert any("no material was given for SHS 40x40x3" in line for line in result["report"])

    part = new_part()
    steel = {"material_id": "seed-s275j2h-steel", "name": "S275J2H Steel", "density_g_cm3": 7.85}
    ok(client.put(f"/document/parts/{part}/default-material", json={"material": steel}), 200)
    assert "20.7 kg" in validate(part, TABLE, step)["f"]["report"][0]


# --- Sections and materials -----------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("section", "material", "family", "name", "grade"),
    [
        ("SHS 40x40x3", "S355", None, "shs_cold", "S355J2H Steel"),
        ("SHS 40x40x3", "S235JRH Steel", "shs_hot", "shs_hot", "S235JRH Steel"),
        ("SHS 40 x 40 x 3.0", "316", None, "ss_shs", "Stainless Steel 316"),
        ("Flat 50x5", "stainless 1.4404", None, "ss_flat", "Stainless Steel 316L / 1.4404"),
        ('SHS 2" x 10 SWG', "6082", None, "alu_shs", "Aluminum 6082-T6"),
        ("Flat 50x5", "S275", None, "flat", "S275JR Steel"),
        ("IPE 200", "S355J2", None, "ipe", "S355J2 Steel"),
    ],
)
def test_a_section_and_its_material(section: str, material: str, family: str | None, name: str, grade: str) -> None:
    made = build(new_part(), TABLE, frame(member([LEG], section, material, family=family)))
    used = made["state"]["sections"][0]
    assert (used["section"]["family"], used["material"]["name"]) == (name, grade)
    assert used["section"]["source"] == "catalogue"


def test_a_grade_the_family_is_not_sold_in_is_said() -> None:
    result = run(TABLE, frame(member(material="S275JR Steel")))
    assert result["ok"]
    assert any("S275JR Steel is not a grade that SHS 40x40x3 is usually sold in" in line for line in result["report"])


def test_a_size_that_does_not_exist_names_the_nearest() -> None:
    found = error(TABLE, frame(member(section="SHS 45x45x3")))
    assert found["type"] == "unknown_section"
    assert len(found["suggestions"]) == 5 and "SHS 40x40x3" in found["suggestions"]
    assert all(name.startswith("SHS") for name in found["suggestions"])
    assert "SHS 40x40x3" in found["message"]


def test_nor_is_a_stainless_size_made_of_a_steel_one() -> None:
    found = error(TABLE, frame(member(section="UB 203x133x25", material="304")))
    assert found["type"] == "unknown_section" and "in stainless" in found["message"]


@pytest.mark.parametrize(
    ("change", "type_", "words"),
    [
        (member(material="unobtainium"), "unknown_material", "S275J2H Steel"),
        (member(section="UB 203x133x25", material="S235"), "unknown_material", "S355J2 Steel"),
        (member(family="shs"), "unknown_family", "shs_cold"),
        (member(["a-b"]), "unknown_3d_line", LEG),
        (member([]), "invalid_step_payload", "all"),
    ],
)
def test_what_is_wrong_with_a_member(change: dict, type_: str, words: str) -> None:
    found = error(TABLE, frame(change))
    assert found["type"] == type_ and words in found["message"], found


@pytest.mark.parametrize(
    ("more", "type_", "words"),
    [
        ({"joints": [{"at": "top", "type": "mitre"}]}, "unknown_point_name", "top_front_left"),
        ({"joints": [{"at": "top_front_left", "type": "weld"}]}, "unknown_joint_type", "mitre"),
        ({"joints": [{"at": "bottom_front_left", "type": "mitre"}]}, "no_joint_here", "top_front_left"),
        ({"joints": [{"at": "top_front_left", "type": "through", "order": ["x-y"]}]}, "unknown_3d_line", LEG),
        ({"joints": [{"at": "top_back_left", "type": "through", "order": [RAIL]}]}, "line_not_at_point", "top_back_left"),
        ({"gap": -1}, "invalid_state", "not a usable number"),
        ({"joints": [{"at": "top_front_left", "type": "bend", "radius": -5}]}, "invalid_joint", "number"),
    ],
)
def test_what_is_wrong_with_a_joint(more: dict, type_: str, words: str) -> None:
    found = error(TABLE, frame(**more))
    assert found["type"] == type_ and words in found["message"], found


def test_the_call_refuses_what_the_dry_run_refuses() -> None:
    part = new_part()
    sketch = ok(client.post(f"/document/parts/{part}/ai-sketch-3d-features", json=TABLE))
    step = {**frame(member(section="SHS 45x45x3")), "sketch": sketch["id"]}
    refused = client.post(f"/document/parts/{part}/ai-fabrication-features", json=step)
    assert refused.status_code == 422 and refused.json()["detail"]["type"] == "unknown_section"
    assert client.post(f"/document/parts/{part}/ai-fabrication-features", json=frame()).status_code == 404
    assert len(features(part)) == 1


# --- Joints ---------------------------------------------------------------------------------------------------------------------------------


def test_through_in_the_order_given_and_a_mitre_between_two_of_three() -> None:
    step = frame(
        joints=[
            {"at": "top_front_left", "type": "through", "order": [RAIL]},
            {"at": "top_front_right", "type": "mitre", "order": [RAIL, "top_back_right-top_front_right"]},
        ]
    )
    made = build(new_part(), TABLE, step)

    assert made["warnings"] == []
    by_kind = {joint["kind"]: joint for joint in made["joints"] if joint["chosen"]}
    assert by_kind["through"]["order"][0] == of_line(made, RAIL)["id"]
    assert of_line(made, RAIL)["length_mm"] == pytest.approx(1200, abs=1)  # it runs to the far side of the leg at one end
    assert len(by_kind["mitre"]["ends"]) == 3  # the leg is there too, and is cut back against the two
    mitred = made["state"]["joints"][1]["ends"]
    assert len(mitred) == 2


def test_a_joint_that_is_not_possible_is_a_warning_with_those_that_are() -> None:
    result = run(TABLE, frame(joints=[{"at": "top_front_left", "type": "bend"}]))
    assert result["ok"]
    assert len(result["warnings"]) == 1
    assert "at \"top_front_left\"" in result["warnings"][0] and "mitre" in result["warnings"][0]


def test_a_member_that_touches_nothing_is_named() -> None:
    sketch = {
        "local_id": "s",
        "kind": "sketch_3d",
        "points": {"a": [0, 0, 0], "b": [500, 0, 0], "c": [0, 200, 0], "d": [500, 200, 0]},
        "lines": [["a", "b"], ["c", "d"]],
    }
    result = run(sketch, frame())
    assert result["ok"]
    assert [warning.split(":")[0] for warning in result["warnings"]] == ["member_touches_nothing"] * 2
    assert "(lines a-b)" in result["warnings"][0]


# --- A member as a body ---------------------------------------------------------------------------------------------------------------------


def delete(*body_ids: str) -> dict:
    return {"local_id": "d", "kind": "delete_body", "body_ids": list(body_ids)}


@pytest.mark.parametrize("name", [f"f/{LEG}", "f/top_front_left-bottom_front_left", f"f/{LEG}/1"])
def test_a_later_step_names_a_members_body(name: str) -> None:
    result = run(TABLE, frame(), delete(name))
    assert result["ok"], result


def test_a_members_edges_keep_its_name() -> None:
    fillet = {"local_id": "r", "kind": "fillet", "radius": 2, "edges": {"of": f"f/{LEG}", "selector": "vertical_edges"}}
    result = run(TABLE, frame(member(section="Square 40")), fillet)
    assert result["ok"], result
    assert {edge["body_id"] for edge in result["resolved_edges"]} == {f"f/{LEG}"}


@pytest.mark.parametrize(
    ("name", "type_", "words"),
    [
        ("f", "wrong_kind_reference", f"f/{LEG}"),
        ("f/top_front_left-nowhere", "unknown_member", f"f/{LEG}"),
        (f"f/{LEG}/2", "unknown_member", f"f/{LEG}"),
        (f"g/{LEG}", "unknown_local_id", ""),
    ],
)
def test_a_name_that_is_no_one_member(name: str, type_: str, words: str) -> None:
    found = error(TABLE, frame(), delete(name))
    assert found["type"] == type_ and words in found.get("message", ""), found


def test_a_member_of_a_failed_frame_depends_on_it() -> None:
    found = error(TABLE, frame(member(section="nothing")), delete(f"f/{LEG}"))
    assert found["type"] == "depends_on_failed_step"


def test_a_line_cut_in_two_has_a_second_piece() -> None:
    cross = {
        "local_id": "s",
        "kind": "sketch_3d",
        "points": {"a": [0, 0, 0], "b": [1000, 0, 0], "c": [500, 0, -400], "d": [500, 0, 400]},
        "lines": [["a", "b"], ["c", "d"]],
    }
    made = build(new_part(), cross, frame())
    cut = next(line for line, bodies in made["member_bodies"].items() if len(bodies) == 2)
    assert made["member_bodies"][cut][1] == made["member_bodies"][cut][0] + "_2"
    assert run(cross, frame(), delete(f"f/{cut}/2"))["ok"]


@pytest.mark.parametrize("crossed_first", [True, False])
@pytest.mark.parametrize("ends", [("b", "c"), ("c", "b")])
def test_the_second_piece_is_counted_from_the_lines_start_however_a_bent_run_goes(ends: tuple[str, str], crossed_first: bool) -> None:
    crossed, other = list(ends), ["a", "b"]
    sketch = {
        "local_id": "s",
        "kind": "sketch_3d",
        "points": {"a": [0, 0, 0], "b": [1000, 0, 0], "c": [1000, 1000, 0], "d": [-2000, 500, 0], "e": [4000, 500, 0]},
        "lines": [*([crossed, other] if crossed_first else [other, crossed]), ["d", "e"]],
    }
    # The wide one goes through, and cuts b-c in two.
    made = build(new_part(), sketch, frame(member(), member(["d-e"], "SHS 100x100x5"), joints=[{"at": "b", "type": "bend", "radius": 100}]))

    start = {"b": 0, "c": 1000}[ends[0]]
    first, second = (next(m for m in made["members"] if m["body_id"] == body) for body in made["member_bodies"]["b-c"])
    far = [abs((one["start"][1] + one["end"][1]) / 2 - start) for one in (first, second)]
    assert far[0] < far[1], far


def test_one_line_may_be_written_without_the_list() -> None:
    made = build(new_part(), TABLE, frame(member(), member(RAIL, "SHS 40x40x2.5")))
    assert sections(made)[of_line(made, RAIL)["section"]] == "SHS 40x40x2.5"


def test_two_joints_at_one_point_are_refused() -> None:
    joint = {"at": "top_front_left", "type": "mitre"}
    found = error(TABLE, frame(joints=[joint, joint]))
    assert found["type"] == "invalid_joint" and "already" in found["message"], found


def test_a_family_that_is_not_of_the_materials_metal() -> None:
    found = error(TABLE, frame(member(material="304", family="shs_hot")))
    assert found["type"] == "unknown_material" and "S355" in found["message"], found


@pytest.mark.parametrize(
    ("material", "offered"),
    [
        ("Aluminium", "6082"),
        ("aluminium alloy", "6082"),
        ("aluminium 5083", "6082"),
        ("stainless steel", "304"),
        ("stainless 2205", "304"),
    ],
)
def test_a_metal_without_its_grade_is_offered_that_metals(material: str, offered: str) -> None:
    found = error(TABLE, frame(member(section="SHS 50x50x3", material=material)))
    assert found["type"] == "unknown_material" and offered in found["message"] and "S355" not in found["message"].split("(all")[0], found


def test_a_members_body_is_built_by_the_real_calls() -> None:
    part = new_part()
    made = build(part, TABLE, frame())
    body = made["member_bodies"][LEG][0]
    ok(client.post(f"/document/parts/{part}/delete-body-features", json={"body_ids": [body]}))
    assert body not in {one["body_id"] for one in ok(client.get(f"/document/parts/{part}/mesh"), 200)}


def test_a_fabrication_already_in_the_part_is_not_named() -> None:
    part = new_part()
    made = build(part, TABLE, frame())
    result = validate(part, delete(f"existing:{made['id']}"))["d"]
    assert result["error"]["type"] == "existing_id_not_allowed_here" and "members" in result["error"]["message"]


# --- The rest ---------------------------------------------------------------------------------------------------------------------------------


def test_a_fabrication_turned_off_and_one_without_its_sketch() -> None:
    assert run(TABLE, frame(), disabled_kinds=["fabrication"])["error"]["type"] == "kind_disabled"
    assert error({**TABLE, "box_frame": {"width": 0, "depth": 1, "height": 1}}, frame())["type"] == "depends_on_failed_step"
    assert error(TABLE, frame() | {"sketch": "x"})["type"] == "unknown_local_id"


def test_it_goes_in_at_the_bar() -> None:
    part = new_part()
    first = ok(client.post(f"/document/parts/{part}/ai-sketch-3d-features", json=TABLE))
    made = build(part, TABLE, frame(), insert_before=first["id"])
    assert [feature["type"] for feature in features(part)] == ["sketch_3d", "fabrication", "sketch_3d"]
    assert features(part)[1]["id"] == made["id"]
