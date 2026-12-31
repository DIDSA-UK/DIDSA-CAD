"""The cut list and the bars to buy (docs/fabrications-worker-briefs.md, brief L). Y is up.

The area of SHS 50x50x3 with an outside radius of 6 is what the numbers below are worked out from."""

import csv
import io
import math
from urllib.parse import quote

import pytest
from fastapi import HTTPException

from app.document import cut_list as cut_list_of_a_part
from app.fabrication.cut_list import Item, bars_for, csv_file
from app.fabrication.state import Section
from tests.sketch3d_support import line, point
from tests.test_extrude_end_conditions import block
from tests.test_fabrication_feature import (
    ALUMINIUM,
    CHS48,
    PORTAL,
    SHS40,
    SHS50,
    STEEL,
    framed,
    members,
    mid,
    post,
    put,
    section,
    state,
    steps,
    whole,
)
from tests.test_sketch_3d_feature import new_sketch_3d
from tests.wall_helpers import bodies, chain_sketch, client, mesh, new_part, ok, post_extrude, volume

L80 = section("L 80x40x6", "angle", h=80, b=40, t=6, r1=7, r2=3.5)
CHS60 = section("CHS 60.3x5", "tube_round", d=60.3, t=5)
SHS50_AREA = 50**2 - (4 - math.pi) * 6**2 - (44**2 - (4 - math.pi) * 3**2)  # mm^2
KG_PER_MM = SHS50_AREA * 7.85e-6


def cut_list(part_id: str, **asked) -> dict:
    return ok(client.post(f"/document/parts/{part_id}/cut-list", json=asked), 200)


def rows(listed: dict) -> list[tuple]:
    return [(i["item"], i["quantity"], i["section"], pytest.approx(i["length_mm"], abs=0.05)) for i in listed["items"]]


def ends(item: dict) -> list[tuple]:
    return sorted((end["cut"], round(end["angle_deg"], 1)) for end in item["ends"])


def made(part_id: str, *steps_of, sections=(SHS50,), **more) -> tuple[dict, dict]:
    sketch = new_sketch_3d(part_id, *steps_of)
    return sketch, framed(part_id, whole(sketch), sections=sections, **more)


def feature(part_id: str, kind: str, **body) -> dict:
    return ok(client.post(f"/document/parts/{part_id}/{kind}-features", json=body))


def rail(part_id: str, sections=(SHS50,), length=1000, z=0, **more) -> tuple[dict, str]:
    """A level member along x, and its body."""
    _, frame = made(part_id, *steps({"a": (0, 0, z), "b": (length, 0, z)}, {"ab": "ab"}), sections=sections, **more)
    return frame, frame["members"][0]["body_id"]


def mirrored(part_id: str, frame: dict, plane="XY", **more) -> dict:
    return feature(part_id, "mirror", source_body_ids=[], source_feature_ids=[frame["id"]], mirror_plane={"fixed_plane": plane}, **more)


def names(part_id: str) -> dict[str, str]:
    return {b["body_id"]: b["name"] for b in mesh(part_id)}


def masses(part_id: str) -> dict[str, float]:
    return ok(client.get(f"/document/parts/{part_id}/mass-properties"), 200)["body_masses"]


# --- Items


# A table 1000 by 600, 700 high: the legs run through to the top, the rails are cut back against them.
TABLE = (
    {"a": (0, 0, 0), "b": (1000, 0, 0), "c": (1000, 0, 600), "d": (0, 0, 600), "A": (0, 700, 0), "B": (1000, 700, 0), "C": (1000, 700, 600), "D": (0, 700, 600)},
    {"la": "aA", "lb": "bB", "lc": "cC", "ld": "dD", "r1": "AB", "r2": "BC", "r3": "CD", "r4": "DA"},
)


def test_a_table_by_hand():
    part_id = new_part()
    sketch, frame = made(part_id, *steps(*TABLE))
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 2, "SHS 50x50x3", 950), (2, 4, "SHS 50x50x3", 725), (3, 2, "SHS 50x50x3", 550)]
    for item in listed["items"]:
        assert item["material"] == STEEL["name"] and item["standard"] is None and not item["handed"]
        assert item["mass_each_kg"] == pytest.approx(item["length_mm"] * KG_PER_MM, rel=1e-6)
        assert item["mass_total_kg"] == pytest.approx(item["quantity"] * item["mass_each_kg"])
        assert ends(item) == [("square", 0), ("square", 0)]
    assert listed["totals"] == {"mass_kg": pytest.approx(5900 * KG_PER_MM, rel=1e-6), "length_mm": pytest.approx(5900), "bars": 1, "least_bars": 1}
    assert listed["not_counted"] == [] and listed["too_long"] == []
    # 5900 and eight saw cuts of 3 leave 76 of 6000.
    assert [(b["stock_mm"], b["quantity"], [p["item"] for p in b["pieces"]]) for b in listed["bars"]] == [(6000, 1, [1, 1, 2, 2, 2, 2, 3, 3])]
    assert listed["bars"][0]["offcut_mm"] == pytest.approx(76, abs=0.05)
    # Each member has the number of its item, in the answer of the frame and in front of its name; the item has its bodies.
    answer = ok(client.get(f"/document/parts/{part_id}/fabrication-features/{frame['id']}"), 200)
    number = {m["body_id"]: m["item"] for m in answer["members"]}
    assert number == {m["body_id"]: m["item"] for m in frame["members"]} == {b: i["item"] for i in listed["items"] for b in i["body_ids"]}
    assert number[f"{frame['id']}#{mid(sketch, 'la')}"] == 2
    assert names(part_id) == {body_id: f"{n} SHS 50x50x3" for body_id, n in number.items()}
    feature_list = ok(client.get(f"/document/parts/{part_id}/features"), 200)
    assert [m["item"] for f in feature_list if f["type"] == "fabrication" for m in f["members"]] == [m["item"] for m in answer["members"]]
    assert cut_list(part_id) == listed


def test_pieces_turned_end_for_end_and_two_fabrications():
    """One rail mitred at one end only, and the same drawn the other way, of an L whose section is turned over for the mirrored one."""
    part_id = new_part()
    _, first = made(part_id, *steps(*PORTAL))
    _, second = made(part_id, *steps({"a": (3000, 0, 1000), "b": (3000, 2000, 1000), "c": (0, 2000, 1000), "d": (0, 0, 1000)}, {"ab": "ab", "bc": "bc", "cd": "cd"}))
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 2, "SHS 50x50x3", 3050), (2, 4, "SHS 50x50x3", 2025)]
    assert [ends(i) for i in listed["items"]] == [[("mitre", 45), ("mitre", 45)], [("mitre", 45), ("square", 0)]]
    assert {body_id.partition("#")[0] for body_id in listed["items"][1]["body_ids"]} == {first["id"], second["id"]}
    answer = ok(client.get(f"/document/parts/{part_id}/fabrication-features/{second['id']}"), 200)
    assert sorted(m["item"] for m in answer["members"]) == [1, 2, 2]


def test_sections_and_materials_are_items_of_their_own():
    part_id = new_part()
    made(part_id, *steps({"a": (0, 0, 0), "b": (500, 0, 0)}, {"ab": "ab"}), sections=(SHS50,))
    made(part_id, *steps({"a": (0, 0, 300), "b": (500, 0, 300)}, {"ab": "ab"}), sections=(SHS40,))
    _, aluminium = made(part_id, *steps({"a": (0, 0, 600), "b": (500, 0, 600)}, {"ab": "ab"}), material=ALUMINIUM)
    _, bare = made(part_id, *steps({"a": (0, 0, 900), "b": (900, 0, 900)}, {"ab": "ab"}), material=None)
    listed = cut_list(part_id)
    # By section, smaller numbers first; then material; then the longest.
    assert [(i["section"], i["material"], i["length_mm"]) for i in listed["items"]] == [
        ("SHS 40x40x3", STEEL["name"], pytest.approx(500)),
        ("SHS 50x50x3", None, pytest.approx(900)),
        ("SHS 50x50x3", ALUMINIUM["name"], pytest.approx(500)),
        ("SHS 50x50x3", STEEL["name"], pytest.approx(500)),
    ]
    assert listed["items"][1]["mass_each_kg"] is None and listed["totals"]["mass_kg"] is None
    # A body's own material counts, as everywhere.
    body_id = aluminium["members"][0]["body_id"]
    ok(client.put(f"/document/parts/{part_id}/bodies/{quote(body_id, safe='')}/material", json={"material": STEEL}), 200)
    assert [(i["quantity"], i["material"]) for i in cut_list(part_id)["items"]][-1] == (2, STEEL["name"])


def test_both_hands_of_an_angle():
    part_id = new_part()
    _, frame = made(part_id, *steps(*PORTAL), sections=(L80,))
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "L 80x40x6", 3080), (2, 1, "L 80x40x6", 2040), (3, 1, "L 80x40x6", 2040)]
    top, one, other = listed["items"]
    assert not top["handed"] and one["handed"] and other["handed"]
    assert ends(top) == [("mitre", 45), ("mitre", 45)] and ends(one) == ends(other) == [("mitre", 45), ("square", 0)]


def test_a_bent_piece():
    part_id = new_part()
    points = {"a": (0, 0, 0), "b": (0, 800, 0), "c": (800, 800, 0)}
    _, frame = made(part_id, *steps(points, {"ab": "ab", "bc": "bc"}), {"op": "set_bend", "point_id": "b", "radius": 150}, sections=(CHS48,))
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "CHS 48.3x3.2", 1600 - 300 + 75 * math.pi)]
    assert listed["items"][0]["body_ids"] == [frame["members"][0]["body_id"]]


def test_rails_coped_onto_posts_of_different_size_are_two_items():
    part_id = new_part()
    points, lines = {}, {}
    for name, z in (("big", 0), ("small", 1000)):
        for x in (0, 800):
            points |= {f"{name}{x}a": (x, 0, z), f"{name}{x}b": (x, 1000, z), f"{name}{x}m": (x, 500, z)}
            lines[f"{name}post{x}"] = (f"{name}{x}a", f"{name}{x}b")
        lines[f"{name}rail"] = (f"{name}0m", f"{name}800m")
    drawn = [point(n, *at) for n, at in points.items()] + [line(n, *pair) for n, pair in lines.items()]
    sketch = new_sketch_3d(part_id, *drawn)
    by_itself = lambda line_id, key: {"id": line_id, "section": key, "line": {"sketch_3d_feature_id": sketch["id"], "sketch_3d_line_id": line_id}}
    posts = [by_itself(f"{name}post{x}", key) for name, key in (("big", "s2"), ("small", "s3")) for x in (0, 800)]
    rails = [by_itself(f"{name}rail", "s1") for name in ("big", "small")]
    frame = framed(part_id, *posts, *rails, sections=(CHS48, CHS60, CHS48))
    rail_of = {name: mid(sketch, f"{name}rail") for name in ("big", "small")}
    assert members(frame)[rail_of["big"]]["item"] != members(frame)[rail_of["small"]]["item"]
    cut = [i for i in cut_list(part_id)["items"] if any(body_id.endswith(tuple(rail_of.values())) for body_id in i["body_ids"])]
    assert [i["quantity"] for i in cut] == [1, 1] and [ends(i) for i in cut] == [[("cope", 0), ("cope", 0)]] * 2


def test_no_fabrication_at_all():
    part_id = new_part()
    base = block(part_id)
    listed = cut_list(part_id)
    assert listed == {"items": [], "bars": [], "too_long": [], "not_counted": [], "totals": {"mass_kg": 0, "length_mm": 0, "bars": 0, "least_bars": 0}}
    assert names(part_id) == {base["id"]: None}
    assert client.post(f"/document/parts/nothing/cut-list", json={}).status_code == 404
    for wrong in ({"stock_mm": 0}, {"kerf_mm": -1}, {"trim_mm": -1}, {"by_section": {"x": [0]}}):
        assert client.post(f"/document/parts/{part_id}/cut-list", json=wrong).status_code == 422


# --- Copies


def test_a_rail_copied_by_move_body():
    part_id = new_part()
    frame, body_id = rail(part_id)
    copy = feature(part_id, "move-body", body_id=body_id, delta=[0, 0, 200], make_copy=True)
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 2, "SHS 50x50x3", 1000)] and listed["items"][0]["body_ids"] == [body_id, copy["id"]]
    assert names(part_id) == {body_id: "1 SHS 50x50x3", copy["id"]: "1 SHS 50x50x3"}
    assert masses(part_id) == pytest.approx(dict.fromkeys((body_id, copy["id"]), 1000 * KG_PER_MM * 1000))
    step = "".join(client.get(f"/document/parts/{part_id}/export/step").text.split())
    assert step.count("PRODUCT('1SHS50x50x3'") == 2 and STEEL["name"].replace(" ", "") in step
    # The member's own material goes with the copy, and the copy may have its own.
    put_material = lambda of: ok(client.put(f"/document/parts/{part_id}/bodies/{quote(of, safe='')}/material", json={"material": ALUMINIUM}), 200)
    put_material(body_id)
    assert [(i["quantity"], i["material"]) for i in cut_list(part_id)["items"]] == [(2, ALUMINIUM["name"])]
    assert masses(part_id)[copy["id"]] == pytest.approx(1000 * KG_PER_MM * 1000 * 2.7 / 7.85)
    ok(client.put(f"/document/parts/{part_id}/bodies/{quote(copy['id'], safe='')}/material", json={"material": STEEL}), 200)
    assert sorted(i["material"] for i in cut_list(part_id)["items"]) == sorted([ALUMINIUM["name"], STEEL["name"]])


def test_a_rail_split_by_a_cut_then_mirrored():
    """Several bodies, one piece to saw; and the same of the copy."""
    part_id = new_part()
    frame, body_id = rail(part_id)
    slot = chain_sketch(part_id, [(495, -100), (505, -100), (505, 100), (495, 100)], closed=True)
    ok(post_extrude(part_id, slot, extrude_type="cut", start_distance=-100, end_distance=100, target_body_ids=[body_id]))
    assert sorted(bodies(part_id)) == [f"{body_id}#0", f"{body_id}#1"]
    assert rows(cut_list(part_id)) == [(1, 1, "SHS 50x50x3", 1000)]
    mirrored(part_id, frame, plane="XZ", merge="keep_separate")
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 2, "SHS 50x50x3", 1000)] and len(listed["items"][0]["body_ids"]) == 4 == len(bodies(part_id))
    assert set(names(part_id).values()) == {"1 SHS 50x50x3"}
    assert masses(part_id) == pytest.approx({body_id: 495 * KG_PER_MM * 1000 for body_id in bodies(part_id)})


def test_a_frame_mirrored_and_patterned():
    part_id = new_part()
    _, frame = made(part_id, *steps(*PORTAL), sections=(L80,))
    before = cut_list(part_id)
    mirrored(part_id, frame)
    listed = cut_list(part_id)
    # The mirror image of the left post is the other hand: that of the right post, and the other way about.
    assert rows(listed) == [(1, 2, "L 80x40x6", 3080), (2, 2, "L 80x40x6", 2040), (3, 2, "L 80x40x6", 2040)]
    assert [i["ends"] for i in listed["items"]] == [i["ends"] for i in before["items"]]
    feature(part_id, "pattern", source_body_ids=[], source_feature_ids=[frame["id"]], direction_1={"fixed_axis": "z"}, count_1=3, spacing_1=500)
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 4, "L 80x40x6", 3080), (2, 4, "L 80x40x6", 2040), (3, 4, "L 80x40x6", 2040)]
    assert listed["totals"]["length_mm"] == pytest.approx(4 * (3080 + 2 * 2040)) and listed["totals"]["mass_kg"] == pytest.approx(4 * before["totals"]["mass_kg"])
    number = {body_id: i["item"] for i in listed["items"] for body_id in i["body_ids"]}
    assert set(number) == set(bodies(part_id)) and names(part_id) == {body_id: f"{n} L 80x40x6" for body_id, n in number.items()}
    each = {i["item"]: i["mass_each_kg"] * 1000 for i in listed["items"]}
    assert masses(part_id) == pytest.approx({body_id: each[n] for body_id, n in number.items()}, rel=1e-4)
    assert listed["not_counted"] == []


def test_copies_of_copies_and_copies_of_several_bodies():
    part_id = new_part()
    frame, body_id = rail(part_id)
    first = feature(part_id, "pattern", source_body_ids=[body_id], direction_1={"fixed_axis": "z"}, count_1=3, spacing_1=200)
    copies = sorted(set(bodies(part_id)) - {body_id})
    assert rows(cut_list(part_id)) == [(1, 3, "SHS 50x50x3", 1000)]
    # Two copies of the member and one of them mirrored once more.
    feature(part_id, "mirror", source_body_ids=[body_id, copies[0]], source_feature_ids=[], mirror_plane={"fixed_plane": "XZ"})
    assert rows(cut_list(part_id)) == [(1, 5, "SHS 50x50x3", 1000)]
    assert len(masses(part_id)) == 5 and first["id"] in copies[0]


def test_copies_joined_with_something_are_not_counted():
    part_id = new_part()
    frame, body_id = rail(part_id)
    # A mirror that makes one body of the two, and a pattern of that: three rails are drawn, the copies are inside.
    joined = mirrored(part_id, frame, plane="YZ", merge="fuse_into_one")
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "SHS 50x50x3", 1000)] and listed["not_counted"] == [{"feature_id": joined["id"], "count": 1}]
    again = feature(part_id, "move-body", body_id=body_id, delta=[0, 0, 500], make_copy=True)
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 2, "SHS 50x50x3", 1000)]
    assert listed["not_counted"] == [{"feature_id": joined["id"], "count": 1}, {"feature_id": again["id"], "count": 1}]
    rows_of_file = list(csv.reader(io.StringIO(client.post(f"/document/parts/{part_id}/cut-list.csv", json={}).content.decode("utf-8-sig"))))
    assert rows_of_file[-1] == ["Copies not counted (joined with something else)", "2"]


def test_a_copy_that_a_later_merge_takes_up():
    part_id = new_part()
    frame, body_id = rail(part_id)
    base = block(part_id, 400, 500, -10, 10, -10, 100)
    copy = feature(part_id, "move-body", body_id=body_id, delta=[0, 0, 80], make_copy=True)
    assert rows(cut_list(part_id)) == [(1, 2, "SHS 50x50x3", 1000)]
    feature(part_id, "merge", body_ids=[base["id"], copy["id"]])
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "SHS 50x50x3", 1000)] and listed["not_counted"] == [{"feature_id": copy["id"], "count": 1}]


def test_what_is_deleted_is_not_sawn():
    part_id = new_part()
    _, frame = made(part_id, *steps(*PORTAL))
    top = max(frame["members"], key=lambda m: m["length_mm"])
    copy = feature(part_id, "move-body", body_id=top["body_id"], delta=[0, 0, 200], make_copy=True)
    feature(part_id, "delete-body", body_ids=[top["body_id"]])
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "SHS 50x50x3", 3050), (2, 2, "SHS 50x50x3", 2025)] and listed["items"][0]["body_ids"] == [copy["id"]]
    answer = ok(client.get(f"/document/parts/{part_id}/fabrication-features/{frame['id']}"), 200)
    assert {m["id"]: m["item"] for m in answer["members"]}[top["id"]] is None
    feature(part_id, "delete-body", body_ids=[copy["id"]])
    assert rows(cut_list(part_id)) == [(1, 2, "SHS 50x50x3", 2025)]


def test_a_dry_run_numbers_the_frame_as_it_would_be():
    part_id = new_part()
    sketch, frame = made(part_id, *steps(*PORTAL))
    feature(part_id, "move-body", body_id=frame["members"][0]["body_id"], delta=[0, 0, 200], make_copy=True)
    before = cut_list(part_id)
    now = frame["state"] | {"members": {mid(sketch, "bc"): {"section": "s2"}}}
    now["sections"] = [*now["sections"], {"key": "s2", "section": SHS40, "material": STEEL}]
    tried = ok(put(part_id, frame, now, dry_run=True), 200)
    assert members(tried)[mid(sketch, "bc")]["item"] == 1  # SHS 40 comes first
    assert cut_list(part_id) == before
    assert members(ok(put(part_id, frame, now), 200))[mid(sketch, "bc")]["item"] == 1


def test_while_the_part_is_rolled_back_the_mesh_runs_nothing_that_comes_later(monkeypatch):
    """Editing an earlier feature asks for the mesh again at each change: the numbers, which are of the whole Part, are left out."""
    part_id = new_part()
    _, frame = made(part_id, *steps(*PORTAL))
    mirrored(part_id, frame)
    later = block(part_id)
    whole_part = names(part_id)
    asked = {"rollback_excluded_feature_ids": [later["id"], later["sketch_feature_id"]]}
    monkeypatch.setattr(cut_list_of_a_part, "part_cut_list", lambda *_: pytest.fail("the whole Part was built"))
    rolled_back = ok(client.post(f"/document/parts/{part_id}/mesh", json=asked), 200)
    copies = {body_id for body_id in whole_part if body_id != later["id"]} - {m["body_id"] for m in frame["members"]}
    assert len(copies) == 3  # the mirror's: they keep their name too
    assert {b["body_id"]: b["name"] for b in rolled_back} == {body_id: "SHS 50x50x3" for body_id in [*copies, *(m["body_id"] for m in frame["members"])]}
    monkeypatch.undo()
    assert names(part_id) == whole_part and all(whole_part[m["body_id"]] == f"{m['item']} SHS 50x50x3" for m in frame["members"])


def test_health_says_so():
    assert "cut_list" in ok(client.get("/health"), 200)["api_features"]


# --- Bars


def item(number: int, quantity: int, length: float, name="SHS 50x50x3") -> Item:
    of = Section(name, "tube_rect", dict(SHS50["dims"]), "catalogue")
    return Item(number, quantity, of, None, length, (), None, (), False)


def bought(buying) -> list[tuple]:
    return [(bar.stock, bar.quantity, [length for _, length in bar.pieces], round(bar.offcut, 3)) for bar in buying.bars]


def test_bars_by_hand():
    # Longest first, each into the bar it fills best: 3 m and 2.5 m, then 2.9 m and 2.9 m, and 0.4 m into the fuller of the two.
    buying = bars_for([item(1, 1, 3000), item(2, 2, 2900), item(3, 1, 2500), item(4, 1, 400)], 6000, {}, 3, 0)
    assert bought(buying) == [(6000, 1, [3000, 2900], 94), (6000, 1, [2900, 2500, 400], 191)]
    assert buying.least_bars == 2 and buying.too_long == []
    # A saw cut decides whether two halves come out of one bar; alike bars are counted together.
    assert bought(bars_for([item(1, 4, 3000)], 6000, {}, 0, 0)) == [(6000, 2, [3000, 3000], 0)]
    assert bought(bars_for([item(1, 4, 3000)], 6000, {}, 3, 0)) == [(6000, 4, [3000], 2997)]
    assert bought(bars_for([item(1, 2, 2998.5)], 6000, {}, 3, 0)) == [(6000, 1, [2998.5, 2998.5], 0)]
    # Trim is cut off both ends.
    assert bought(bars_for([item(1, 2, 2990)], 6000, {}, 3, 10)) == [(6000, 2, [2990], 2987)]
    assert bought(bars_for([item(1, 2, 2988.5)], 6000, {}, 3, 10)) == [(6000, 1, [2988.5, 2988.5], 0)]


def test_a_piece_too_long_and_two_stock_lengths():
    items = [item(1, 2, 7000), item(2, 1, 5000), item(3, 3, 2400), item(4, 1, 6500, "SHS 40x40x3")]
    buying = bars_for(items, 6000, {"SHS 50x50x3": [7500, 6000]}, 3, 0)
    # 7000 comes out of the longer bar; the 2400s fill 7500 better than 6000.
    assert bought(buying) == [(7500, 2, [7000], 497), (7500, 1, [5000, 2400], 94), (6000, 1, [2400, 2400], 1194)]
    # 26.2 m of SHS 50 cannot come out of three bars of 7.5 m.
    assert [i.item for i in buying.too_long] == [4] and buying.least_bars == 4
    # A bar is bought at the shortest length that holds what is on it.
    assert bought(bars_for([item(1, 1, 5000), item(2, 1, 700)], 6000, {"SHS 50x50x3": [7500, 6000]}, 3, 0)) == [(6000, 1, [5000, 700], 294)]
    assert bars_for(items, 100, {}, 0, 60).bars == [] and len(bars_for(items, 100, {}, 0, 60).too_long) == 4
    # Two that cannot share a bar need one each, however short the rest.
    assert bars_for([item(1, 3, 3500)], 6000, {}, 3, 0).least_bars == 3


def test_the_file():
    part_id = new_part()
    awkward = SHS50 | {"name": '=HYPERLINK("x"),a', "standard": "@EN 10219"}
    made(part_id, *steps(*PORTAL), sections=(awkward,))
    made(part_id, *steps({"a": (0, 0, 900), "b": (7000, 0, 900)}, {"ab": "ab"}), sections=(SHS40,), material=STEEL | {"name": "Stål, +1"})
    answer = client.post(f"/document/parts/{part_id}/cut-list.csv", json={})
    assert answer.status_code == 200 and answer.headers["content-type"].startswith("text/csv")
    assert "cut-list.csv" in answer.headers["content-disposition"] and answer.content.startswith(b"\xef\xbb\xbf")
    read = list(csv.reader(io.StringIO(answer.content.decode("utf-8-sig"))))
    assert read[0][:6] == ["Item", "Quantity", "Section", "Standard", "Material", "Length mm"]
    # The longest first in each section; a name that a spreadsheet would run is written as text.
    by_item = {row[0]: row for row in read[1:4]}
    assert by_item["1"][:6] == ["1", "1", "'=HYPERLINK(\"x\"),a", "'@EN 10219", STEEL["name"], "3050.0"]
    assert by_item["1"][6:12] == ["mitre", "45.0", "90.0", "mitre", "45.0", "90.0"]
    assert by_item["3"][:6] == ["3", "1", "SHS 40x40x3", "", "Stål, +1", "7000.0"]
    assert ["Longer than any bar"] in read and ["3", "1", "SHS 40x40x3", "7000.0"] in read
    assert not any(cell.startswith(("=", "@", "+")) for row in read for cell in row)
    listed = cut_list(part_id)
    assert [i["item"] for i in listed["too_long"]] == [3]
    assert csv_file([], bars_for([], 6000, {}, 3, 0), 0).decode("utf-8-sig").startswith("Item,")


# --- Fused, merged, used up


def patterned(part_id: str, body_id: str, spacing: float, count=3, **more) -> dict:
    body = dict(source_body_ids=[body_id], direction_1={"fixed_axis": "z"}, count_1=count, spacing_1=spacing)
    return feature(part_id, "pattern", **body, **more)


def test_a_fused_pattern_counts_each_instance_once():
    """Twenty that overlap: recorded once each, not doubled with every one."""
    part_id = new_part()
    _, body_id = rail(part_id)
    made_by = patterned(part_id, body_id, 10, count=20, merge="fuse_into_one")
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 1, "SHS 50x50x3", 1000)] and listed["not_counted"] == [{"feature_id": made_by["id"], "count": 19}]


def test_fused_copies_that_do_not_touch_are_counted():
    part_id = new_part()
    _, body_id = rail(part_id)
    patterned(part_id, body_id, 200, merge="fuse_into_one")
    assert len(bodies(part_id)) == 3
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 3, "SHS 50x50x3", 1000)] and listed["not_counted"] == []
    assert sorted(listed["items"][0]["body_ids"]) == sorted(bodies(part_id))
    assert set(names(part_id).values()) == {"1 SHS 50x50x3"}
    assert masses(part_id) == pytest.approx(dict.fromkeys(bodies(part_id), 1000 * KG_PER_MM * 1000))
    # One of them copied again is one more, and nothing else with it.
    feature(part_id, "move-body", body_id=sorted(bodies(part_id))[1], delta=[0, 500, 0], make_copy=True)
    listed = cut_list(part_id)
    assert rows(listed) == [(1, 4, "SHS 50x50x3", 1000)] and listed["not_counted"] == []
    other = new_part()
    frame, _ = rail(other)
    feature(other, "move-body", body_id=frame["members"][0]["body_id"], delta=[0, 0, 300])
    mirrored(other, frame, merge="fuse_into_one")
    assert rows(cut_list(other)) == [(1, 2, "SHS 50x50x3", 1000)] and cut_list(other)["not_counted"] == []


def test_a_merged_member_that_is_deleted_is_not_sawn():
    part_id = new_part()
    _, first = rail(part_id)
    _, second = rail(part_id, length=800)
    feature(part_id, "merge", body_ids=[first, second])
    assert [i["quantity"] for i in cut_list(part_id)["items"]] == [1, 1]
    feature(part_id, "delete-body", body_ids=[first])
    assert cut_list(part_id)["items"] == []


def test_what_is_fused_into_clusters_stays_with_its_cluster():
    """A and B cross, C and D cross, the pairs are apart, and all four are merged into two bodies."""
    part_id = new_part()
    crossed = lambda z, a, b: (rail(part_id, length=a, z=z)[1], rail(part_id, length=b, z=z + 20)[1])  # noqa: E731
    (a, b), (c, d) = crossed(0, 1000, 900), crossed(500, 800, 700)
    feature(part_id, "merge", body_ids=[a, b, c, d])
    two = sorted(bodies(part_id))
    assert len(two) == 2 and len(cut_list(part_id)["items"]) == 4
    # Each cluster is named by a member that is in it.
    assert sorted(names(part_id).values()) == ["1 SHS 50x50x3", "3 SHS 50x50x3"]
    feature(part_id, "delete-body", body_ids=[min(two, key=lambda body_id: volume(bodies(part_id)[body_id]))])  # C and D
    assert [i["length_mm"] for i in cut_list(part_id)["items"]] == [pytest.approx(1000), pytest.approx(900)]


def test_a_cluster_merged_again_keeps_what_is_inside():
    part_id = new_part()
    a, b = rail(part_id, length=1000)[1], rail(part_id, length=900, z=20)[1]
    feature(part_id, "merge", body_ids=[a, b])
    c = rail(part_id, length=800, z=500)[1]
    feature(part_id, "merge", body_ids=[a, c])
    pair = next(body_id for body_id in bodies(part_id) if volume(bodies(part_id)[body_id]) > 1000 * SHS50_AREA * 1.2)
    feature(part_id, "delete-body", body_ids=[pair])
    assert [i["length_mm"] for i in cut_list(part_id)["items"]] == [pytest.approx(800)]


def test_what_a_subtract_uses_up_is_not_sawn():
    part_id = new_part()
    _, body_id = rail(part_id)
    plate = block(part_id, 400, 600, -10, 10, -10, 400)
    copy = feature(part_id, "move-body", body_id=body_id, delta=[0, 0, 300], make_copy=True)
    feature(part_id, "boolean", operation="subtract", target_body_ids=[plate["id"]], tool_body_ids=[copy["id"]], consume_tool_bodies=True)
    assert rows(cut_list(part_id)) == [(1, 1, "SHS 50x50x3", 1000)]
    plate = block(part_id, 400, 600, 200, 220, -40, 40)
    feature(part_id, "boolean", operation="subtract", target_body_ids=[plate["id"]], tool_body_ids=[body_id], consume_tool_bodies=True)
    assert cut_list(part_id)["items"] == []


def test_a_piece_of_a_split_member_keeps_its_material():
    part_id = new_part()
    _, body_id = rail(part_id)
    ok(client.put(f"/document/parts/{part_id}/bodies/{quote(body_id, safe='')}/material", json={"material": ALUMINIUM}), 200)
    slot = chain_sketch(part_id, [(495, -100), (505, -100), (505, 100), (495, 100)], closed=True)
    ok(post_extrude(part_id, slot, extrude_type="cut", start_distance=-100, end_distance=100, target_body_ids=[body_id]))
    assert [i["material"] for i in cut_list(part_id)["items"]] == [ALUMINIUM["name"]]
    assert masses(part_id) == pytest.approx({piece: 495 * KG_PER_MM * 1000 * 2.7 / 7.85 for piece in bodies(part_id)})


def test_ends_are_shown_as_they_are_cut_on_the_bar():
    """A mirrored copy of an unequal angle is the same bar stock with its ends the other way round, never a mirrored section."""
    part_id = new_part()
    _, frame = made(part_id, *steps({"a": (0, 0, 0), "b": (0, 700, 0), "c": (900, 700, 0)}, {"ab": "ab", "bc": "bc"}), sections=(L80,))
    shown = lambda item: [(e["cut"], round(e["angle_deg"], 2), round(e["plane_deg"], 2)) for e in item["ends"]]  # noqa: E731
    before = {i["body_ids"][0]: i for i in cut_list(part_id)["items"]}
    mirrored(part_id, frame)
    after = cut_list(part_id)["items"]
    copies_only = [i for i in after if not set(i["body_ids"]) & set(before)]
    assert len(copies_only) == 2  # the other hand of each, which the frame does not draw
    assert sorted(shown(i) for i in copies_only) == sorted(shown(i)[::-1] for i in before.values())


@pytest.mark.parametrize("error", [HTTPException(status_code=422, detail={"type": "broken"}), RuntimeError("the kernel")], ids=["refused", "kernel"])
def test_a_part_that_cannot_be_built_has_no_cut_list(monkeypatch, error):
    part_id = new_part()
    _, frame = made(part_id, *steps(*PORTAL))

    def broken(*_):
        raise error

    monkeypatch.setattr(cut_list_of_a_part, "compute_part_bodies", broken)
    for call in ("cut-list", "cut-list.csv"):
        assert client.post(f"/document/parts/{part_id}/{call}", json={}).status_code == 422
    answer = ok(client.get(f"/document/parts/{part_id}/fabrication-features/{frame['id']}"), 200)
    assert [m["item"] for m in answer["members"]] == [None] * 3


@pytest.mark.parametrize("dry_run", [False, True])
def test_a_change_without_the_numbers_does_not_build_the_part(monkeypatch, dry_run):
    from app.document import fabrication_routes

    part_id = new_part()
    _, frame = made(part_id, *steps(*TABLE))
    asked = []
    numbers = fabrication_routes.item_numbers
    monkeypatch.setattr(fabrication_routes, "item_numbers", lambda *args: asked.append(1) or numbers(*args))
    url = f"/document/parts/{part_id}/fabrication-features/{frame['id']}/state"
    change = {"state": frame["state"] | {"gap": 1.0}, "dry_run": dry_run}
    bare = ok(client.put(url, json=change | {"numbered": False}), 200)
    assert {m["item"] for m in bare["members"]} == {None} and not asked
    with_them = ok(client.put(url, json=change), 200)
    assert asked and {m["item"] for m in with_them["members"]} == {1, 2, 3}
    assert [m | {"item": None} for m in with_them["members"]] == bare["members"]
