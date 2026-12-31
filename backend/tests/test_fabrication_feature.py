"""Fabrications through the API: the feature, its choices and its file (docs/fabrications-worker-briefs.md, brief C). The shapes themselves are
tested in `test_fabrication_shapes.py` and `test_fabrication_joints.py`. Y is up. A flat sketch on XZ has its x along -X."""

import base64
import copy
import hashlib
import json
import math
import re
import time
import types
from urllib.parse import quote

import pytest
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.document import fabrication
from app.document.remint_identity import remint_native_identity
from app.fabrication import options
from tests.fabrication_support import box, is_sound
from tests.sketch3d_support import line, point
from tests.test_extrude_end_conditions import block, feature, refused
from tests.test_sketch_3d_feature import edited, new_sketch_3d, path_3d, put_state
from tests.test_sketch_3d_references import edge_ref
from tests.wall_helpers import bodies, chain_sketch, client, export_native, import_native, mesh, new_part, new_sketch, ok
from tests.wall_helpers import line as flat_line
from tests.wall_helpers import point as flat_point
from tests.wall_helpers import post_extrude, volume
from tests.wrap_helpers import offset_plane

STEEL = {"material_id": "seed-s235jrh-steel", "name": "S235JRH Steel", "density_g_cm3": 7.85}
ALUMINIUM = {"material_id": "seed-6060", "name": "Aluminium", "density_g_cm3": 2.7}


def section(name: str, shape: str, source="catalogue", outline=None, **dims) -> dict:
    return {"key": None, "family": None, "name": name, "standard": None, "shape": shape, "dims": dims, "source": source, "outline": outline}


SHS50 = section("SHS 50x50x3", "tube_rect", h=50, b=50, t=3, ro=6, ri=3)
SHS40 = section("SHS 40x40x3", "tube_rect", h=40, b=40, t=3, ro=6, ri=3)
RHS = section("RHS 100x50x4", "tube_rect", h=100, b=50, t=4, ro=8, ri=4)
CHS48 = section("CHS 48.3x3.2", "tube_round", d=48.3, t=3.2)
IPE100 = section("IPE 100", "beam", h=100, b=55, tw=4.1, tf=5.7, r=7, slope=0)


# --- Asking the API


def url(part_id: str, frame: dict | None = None, call: str = "") -> str:
    return f"/document/parts/{part_id}/fabrication-features" + (f"/{frame['id']}{call}" if frame else "")


def whole(sketch: dict, *left_out: str, section="s1", id="all") -> dict:
    return {"id": id, "section": section, "sketch_feature_id": sketch["id"], "except": list(left_out)}


def one(line_ref: dict, section="s1", id="one") -> dict:
    return {"id": id, "section": section, "line": line_ref}


def line_3d(sketch: dict, line_id: str) -> dict:
    return path_3d(sketch, line_id)[0]


def edge(ref: dict) -> dict:
    return {"edge_ref": ref}


def state(*sources: dict, sections=(SHS50,), material=STEEL, **more) -> dict:
    used = [{"key": f"s{n}", "section": one, "material": material} for n, one in enumerate(sections, 1)]
    return {"sections": used, "sources": list(sources), **more}


def post(part_id: str, state: dict, **params):
    return client.post(url(part_id), json={"state": state}, params=params)


def framed(part_id: str, *sources: dict, **more) -> dict:
    return ok(post(part_id, state(*sources, **more)))


def put(part_id: str, frame: dict, state: dict, **more):
    return client.put(url(part_id, frame, "/state"), json={"state": state, **more})


def changed(part_id: str, frame: dict, **more) -> dict:
    """The state the server has now, with `more` in place of what it has."""
    return ok(put(part_id, frame, {**got(part_id, frame)["state"], **more}), 200)


def got(part_id: str, frame: dict) -> dict:
    return ok(client.get(url(part_id, frame)), 200)


def mid(sketch: dict, line_id: str) -> str:
    """The rule of "Member ids", by itself: an app works it out like this before the server has answered."""
    return "m" + hashlib.sha1(f"{sketch['id']}/{line_id}".encode()).hexdigest()[:12]


def members(frame: dict) -> dict[str, dict]:
    return {one["id"]: one for one in frame["members"]}


def codes(frame: dict) -> list[str]:
    return sorted(one["code"] for one in frame["warnings"])


def joint_of(frame: dict, *ends: str) -> dict:
    return next(j for j in frame["joints"] if set(ends) <= set(j["ends"]))


def exact_volume(shape) -> float:
    """Without a limit, the kernel is out by 3 in 10 000 where round meets round."""
    found = GProp_GProps()
    brepgprop.VolumeProperties(shape, found, 1e-6)
    return found.Mass()


def sound(part_id: str, frame: dict) -> dict:
    """The bodies are those in the answer, each a good solid of the mass that it says, touching another and running into none."""
    made = {body_id: shape for body_id, shape in bodies(part_id).items() if body_id.startswith(frame["id"])}
    assert set(made) == {one["body_id"] for one in frame["members"]}
    is_sound(types.SimpleNamespace(members=[types.SimpleNamespace(id=body_id, shape=shape) for body_id, shape in made.items()]))
    for one in frame["members"]:
        assert one["body_id"] == f"{frame['id']}#{one['id']}"
        assert one["mass_kg"] == pytest.approx(exact_volume(made[one["body_id"]]) * 7.85e-6, rel=1e-5)
        assert one["item"] >= 1
    return frame


def plain(body: dict) -> str | None:
    """The name of a Body without its number in the cut list, which `test_fabrication_cut_list` looks at."""
    return None if body["name"] is None else re.sub(r"^\d+ ", "", body["name"])


def unnumbered(members: list[dict]) -> list[dict]:
    """Item numbers go over every fabrication of the Part, so another one may move them."""
    return [{**one, "item": None} for one in members]


# --- The frames


def steps(points: dict, lines: dict) -> list[dict]:
    """`lines`: {id: "ab"}, from point a to point b."""
    return [point(name, *place) for name, place in points.items()] + [line(name, *ends) for name, ends in lines.items()]


PORTAL = {"a": (0, 0, 0), "b": (0, 2000, 0), "c": (3000, 2000, 0), "d": (3000, 0, 0)}, {"ab": "ab", "bc": "bc", "cd": "cd"}
TABLE = (
    {n: (x, 0, z) for n, x, z in (("a", 0, 0), ("b", 1200, 0), ("c", 1200, 600), ("d", 0, 600))}
    | {n: (x, 700, z) for n, x, z in (("e", 0, 0), ("f", 1200, 0), ("g", 1200, 600), ("h", 0, 600))},
    {n: n for n in ("ae", "bf", "cg", "dh", "ef", "fg", "gh", "he")},
)
SUPPORT = (  # two posts, a beam over them, a shelf half way with a brace under it
    {"a": (0, 0, 0), "b": (0, 1000, 0), "c": (800, 1000, 0), "d": (800, 0, 0), "e": (0, 500, 0), "f": (800, 500, 0), "g": (0, 200, 0), "h": (300, 500, 0)},
    {"ab": "ab", "bc": "bc", "dc": "dc", "ef": "ef", "gh": "gh"},
)
FRAMES = {"table": TABLE, "portal": PORTAL, "support": SUPPORT}


def portal(part_id: str, **more) -> tuple[dict, dict]:
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    return sketch, framed(part_id, whole(sketch), **more)


def corner(part_id: str, frame_state=None) -> tuple[dict, dict]:
    """Three lines at (0, 700, 0): `lz` along Z, `lx` along X, `ly` down."""
    points = {"o": (0, 700, 0), "x": (600, 700, 0), "y": (0, 0, 0), "z": (0, 700, 600), "u": (0, 1300, 0)}
    sketch = new_sketch_3d(part_id, *steps(points, {"lx": "ox", "ly": "yo", "lz": "oz"}))
    return sketch, framed(part_id, whole(sketch), **(frame_state or {}))


@pytest.mark.parametrize("name", FRAMES)
@pytest.mark.parametrize("used", [SHS50, IPE100, CHS48], ids=lambda s: s["name"])
def test_a_frame_from_a_3d_sketch(name, used):
    points, lines = FRAMES[name]
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(points, lines))
    frame = sound(part_id, framed(part_id, whole(sketch), sections=(used,)))
    assert set(members(frame)) == {mid(sketch, line_id) for line_id in lines}
    assert set(frame["state"]["members"]) == set(members(frame)) and frame["unsaved_up"] is False
    assert (frame["type"], frame["locked"], frame["has_lost_reference"], frame["warnings"]) == ("fabrication", False, False, [])
    assert feature(part_id, frame["id"]) == got(part_id, frame) == frame
    assert [(b["body_id"], plain(b)) for b in mesh(part_id)] == [(m["body_id"], used["name"]) for m in frame["members"]]


@pytest.mark.parametrize("name", ["table", "portal"])
def test_a_frame_from_2d_sketches_is_the_one_from_a_3d_sketch(name):
    """The table: two frames on planes of their own, and two single lines on XZ planes for the long rails."""
    part_id = new_part()
    if name == "portal":
        sources = [whole(chain_sketch(part_id, [(0, 0), (0, 2000), (3000, 2000), (3000, 0)]))]
    else:
        ends = []
        for z in (0, 600):
            plane = {"plane": None, "plane_feature_id": offset_plane(part_id, "XY", z)} if z else {}
            ends.append(chain_sketch(part_id, [(0, 0), (0, 700), (1200, 700), (1200, 0)], **plane))
        rails = new_sketch(part_id, None, plane_feature_id=offset_plane(part_id, "XZ", 700))
        lines = [flat_line(rails, flat_point(rails, x, 0), flat_point(rails, x, 600)) for x in (0, -1200)]
        sources = [whole(end, id=f"end {n}") for n, end in enumerate(ends)] + [one(ref, id=ref["entity_id"]) for ref in lines]
    frame = sound(part_id, framed(part_id, *sources))
    points, lines = FRAMES[name]
    wanted = sorted(sorted([points[a], points[b]]) for a, b in lines.values())
    assert sorted(sorted([rounded(m["start"]), rounded(m["end"])]) for m in frame["members"]) == wanted
    other = new_part()
    same = framed(other, whole(new_sketch_3d(other, *steps(points, lines))))
    # Which of two equal rails runs on may differ (the usual order ends with the place in the sketch), not what is needed in all.
    assert sorted(m["section"] for m in same["members"]) == sorted(m["section"] for m in frame["members"])
    assert sum(m["mass_kg"] for m in same["members"]) == pytest.approx(sum(m["mass_kg"] for m in frame["members"]), rel=1e-3)


def rounded(place) -> tuple:
    return tuple(round(c, 6) + 0.0 for c in place)


def rack(part_id: str, rungs=3, columns=1) -> tuple[dict, dict, str, str, str]:
    """A 2D sketch: a post at x = -400 and its mirror image, a rung between them and copies of it, 300 apart. `columns` of racks, 2000 apart."""
    sketch = new_sketch(part_id)
    base = f"/sketch/sketches/{sketch['sketch_id']}"
    post = flat_line(sketch, flat_point(sketch, -400, 0), flat_point(sketch, -400, 1500))["entity_id"]
    rung = flat_line(sketch, flat_point(sketch, -400, 300), flat_point(sketch, 400, 300))["entity_id"]
    axis = flat_line(sketch, flat_point(sketch, 0, -100), flat_point(sketch, 0, 1600))["entity_id"]
    ok(client.patch(f"{base}/lines/{axis}", json={"construction": True}), 200)
    mirror = ok(client.post(f"{base}/mirror-instances", json={"source_entity_ids": [post], "mirror_line_id": axis}))
    body = {"source_entity_ids": [rung], "direction_1": {"fixed_axis": "y"}, "count_1": rungs, "spacing_1": 300}
    body |= {"direction_2": {"fixed_axis": "x"}, "count_2": columns, "spacing_2": 2000}
    pattern = ok(client.post(f"{base}/pattern-instances", json=body))
    return sketch, pattern, post, rung, mirror["id"]


def test_a_2d_sketch_with_a_pattern_and_a_mirror():
    part_id = new_part()
    sketch, pattern, post, rung, _ = rack(part_id)
    frame = sound(part_id, framed(part_id, whole(sketch), sections=(SHS50,)))
    copies = [f"{pattern['id']}#{row},0#{rung}" for row in (1, 2)]
    assert {mid(sketch, i) for i in (post, rung, *copies)} < set(members(frame)) and len(frame["members"]) == 5
    left, right = (next(m for m in frame["members"] if m["start"][0] == m["end"][0] == x) for x in (-400, 400))
    assert left["length_mm"] == pytest.approx(right["length_mm"]) == pytest.approx(1500)
    assert {round(m["start"][1]) for m in frame["members"] if m["start"][1] == pytest.approx(m["end"][1])} == {300, 600, 900}


def half_portal(part_id: str, x=0.0) -> tuple[dict, str, str, str]:
    """A post at `x`, 1000.0005 high, and a beam to the left of its top, both mirrored about x = 0."""
    sketch = new_sketch(part_id)
    points = [flat_point(sketch, *place) for place in ((x, 0), (x, 1000.0005), (-800, 1000.0005), (0, -100), (0, 1600))]
    post, beam, axis = (flat_line(sketch, points[a], points[b])["entity_id"] for a, b in ((0, 1), (1, 2), (3, 4)))
    ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/lines/{axis}", json={"construction": True}), 200)
    body = {"source_entity_ids": [post, beam], "mirror_line_id": axis}
    mirror = ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/mirror-instances", json=body))["id"]
    return sketch, post, beam, f"{mirror}#m#"


def flat_ref(sketch: dict, line_id: str) -> dict:
    return {"sketch_id": sketch["sketch_id"], "entity_type": "line", "entity_id": line_id}


def test_a_line_on_the_mirror_line_is_one_member():
    part_id = new_part()
    sketch, post, beam, copy_of = half_portal(part_id)
    frame = sound(part_id, framed(part_id, whole(sketch), sections=(SHS50, RHS)))
    the_post = mid(sketch, post)
    three = {the_post, mid(sketch, beam), mid(sketch, copy_of + beam)}
    assert set(members(frame)) == three and codes(frame) == []
    frame = changed(part_id, frame, members={the_post: {"turn": 90}})
    # Whichever of the two an app names, it is that one member, with what was chosen for it.
    for named in (post, copy_of + post):
        without = changed(part_id, frame, sources=[whole(sketch, named)])
        assert set(members(without)) == three - {the_post} and without["state"]["sources"][0]["except"] == [post]
        for sources in ([whole(sketch), one(flat_ref(sketch, named), section="s2")], [one(flat_ref(sketch, named), section="s2"), whole(sketch, post)]):
            now = ok(put(part_id, frame, {**frame["state"], "sources": sources}), 200)
            assert {i: m["section"] for i, m in members(now).items()} == {i: "s2" if i == the_post else "s1" for i in three}
            assert now["state"]["members"][the_post]["turn"] == 90
            assert {plain(b) for b in mesh(part_id) if b["body_id"].endswith(the_post)} == {RHS["name"]}


def test_a_post_that_is_moved_onto_the_mirror_line_and_off_it():
    part_id = new_part()
    sketch, post, beam, copy_of = half_portal(part_id, x=-300)
    frame = framed(part_id, whole(sketch, copy_of + post))
    assert set(members(frame)) == {mid(sketch, i) for i in (post, beam, copy_of + beam)}
    both = framed(part_id, one(flat_ref(sketch, post)), one(flat_ref(sketch, copy_of + post), id="two"))
    assert len(both["members"]) == 2

    ends = [p for p in ok(client.get(f"/sketch/sketches/{sketch['sketch_id']}/points"), 200) if p["x"] == -300]

    def move(x: float) -> None:
        for p in ends:
            ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/points/{p['id']}", json={"x": x, "y": p["y"]}), 200)

    move(0)
    assert mid(sketch, post) in members(got(part_id, frame))  # what was left out was the copy
    again = ok(put(part_id, frame, got(part_id, frame)["state"]), 200)
    assert again["state"] == frame["state"] and mid(sketch, post) in members(again)
    assert set(members(got(part_id, both))) == {mid(sketch, post)}
    changed(part_id, frame, sources=[whole(sketch)])
    assert ok(put(part_id, frame, frame["state"]), 200) == again  # Undo: still the copy, not the line it lies on now
    move(-300)
    assert unnumbered(got(part_id, frame)["members"]) == unnumbered(frame["members"])
    assert unnumbered(got(part_id, both)["members"]) == unnumbered(both["members"])


def test_a_pattern_copy_stays_itself_when_the_second_count_changes():
    part_id = new_part()
    sketch, pattern, post, rung, _ = rack(part_id)
    copy_id = f"{pattern['id']}#2,0#{rung}"  # the plain number is 2 now, and 4 once there are two columns
    frame = framed(part_id, whole(sketch, f"{pattern['id']}#1#{rung}"))
    assert frame["state"]["sources"][0]["except"] == [f"{pattern['id']}#1,0#{rung}"]
    member, left_out = mid(sketch, copy_id), mid(sketch, f"{pattern['id']}#1,0#{rung}")
    frame = changed(part_id, frame, members={member: {"turn": 90}})
    place = members(frame)[member]["start"]
    ok(client.patch(f"/sketch/sketches/{sketch['sketch_id']}/pattern-instances/{pattern['id']}", json={"count_2": 2}), 200)
    now = got(part_id, frame)
    assert len(now["members"]) == len(frame["members"]) + 3 and left_out not in members(now)
    assert members(now)[member]["start"] == pytest.approx(place) and now["state"]["members"][member]["turn"] == 90
    # Picked by itself, by the number it has now: the same member.
    alone = framed(part_id, one({"sketch_id": sketch["sketch_id"], "entity_type": "line", "entity_id": f"{pattern['id']}#4#{rung}"}))
    assert list(members(alone)) == [member]
    assert alone["state"]["sources"][0]["line"]["entity_id"] == copy_id


def test_a_2d_and_a_3d_sketch_and_a_body_edge_in_one_frame():
    part_id = new_part()
    base = block(part_id, 0, 800, -40, 0, -100, 0)  # its top at y = 0; the edge from (0, 0, 0) to (800, 0, 0)
    posts = chain_sketch(part_id, [(0, 0), (0, 600), (800, 600), (800, 0)])
    brace = new_sketch_3d(part_id, *steps({"a": (400, 600, 0), "b": (400, 0, 500), "c": (400, 600, 500)}, {"ac": "ac", "bc": "bc"}))
    on_edge = one(edge(edge_ref(part_id, base["id"], (0, 0, 0), (800, 0, 0))), section="s2", id="edge")
    frame = framed(part_id, whole(posts), whole(brace, id="brace"), on_edge, sections=(SHS50, RHS))
    assert len(frame["members"]) == 6 and codes(frame) == []
    foot = "m" + hashlib.sha1(b"edge").hexdigest()[:12]
    assert members(frame)[foot]["section"] == "s2" and members(frame)[foot]["source_id"] == "edge"
    assert frame["state"]["members"][foot]["up"] == [0, 1, 0]
    assert len(joint_of(frame, f"{foot}:a")["ends"]) == 2 == len(joint_of(frame, f"{foot}:b")["ends"])
    # The part gets longer: the member on its edge does too.
    profile = next(f for f in ok(client.get(f"/document/parts/{part_id}/features"), 200) if f["id"] == base["sketch_feature_id"])["sketch_id"]
    for p in ok(client.get(f"/sketch/sketches/{profile}/points"), 200):
        if p["x"] == 800:
            ok(client.patch(f"/sketch/sketches/{profile}/points/{p['id']}", json={"x": 900, "y": p["y"]}), 200)
    longer = got(part_id, frame)
    assert codes(longer) == [] and members(longer)[foot]["end"] == pytest.approx([900, 0, 0])
    # And its state can be sent back as it is, with the edge named by its number only.
    assert ok(put(part_id, frame, longer["state"]), 200) == longer


def test_an_edge_that_comes_to_lean_the_other_way_more_keeps_its_ends():
    part_id = new_part()
    profile = chain_sketch(part_id, [(0, 0), (500, -480), (0, -900)], closed=True)
    solid = ok(post_extrude(part_id, profile, start_distance=0, end_distance=50))
    ref = one(edge(edge_ref(part_id, solid["id"], (0, 0, 0), (500, -480, 0))))
    frame = framed(part_id, ref)
    source = frame["state"]["sources"][0]
    assert source["way"] == pytest.approx([500 / math.hypot(500, 480), -480 / math.hypot(500, 480), 0])
    corner_point = next(p for p in ok(client.get(f"/sketch/sketches/{profile['sketch_id']}/points"), 200) if p["x"] == 500)
    ok(client.patch(f"/sketch/sketches/{profile['sketch_id']}/points/{corner_point['id']}", json={"x": 500, "y": -505}), 200)
    leaned = got(part_id, frame)
    assert (leaned["members"][0]["start"], leaned["members"][0]["end"]) == (pytest.approx([0, 0, 0]), pytest.approx([500, -505, 0]))
    # It goes on from the way it has, whatever is sent for it, so it can turn right round in steps; and it is in the file.
    without = {**leaned["state"], "sources": [{k: v for k, v in source.items() if k != "way"}]}
    for sent in (without, frame["state"], leaned["state"]):
        assert ok(put(part_id, frame, sent), 200) == leaned
    import_native(json.loads(json.dumps(export_native(part_id))))
    assert got(part_id, frame) == leaned
    for degrees in range(-40, 65, 4):  # small steps: an edge that moves far at once is lost
        place = [700 * f(math.radians(degrees)) for f in (math.cos, math.sin)]
        ok(client.patch(f"/sketch/sketches/{profile['sketch_id']}/points/{corner_point['id']}", json=dict(zip("xy", place))), 200)
        turned = ok(put(part_id, frame, frame["state"]), 200)
        assert (turned["members"][0]["start"], turned["members"][0]["end"]) == (pytest.approx([0, 0, 0]), pytest.approx([*place, 0]))
        assert turned == got(part_id, frame)
    for degrees in range(60, -45, -4):  # back again without a save: more than 90 degrees from the stored way
        place = [700 * f(math.radians(degrees)) for f in (math.cos, math.sin)]
        ok(client.patch(f"/sketch/sketches/{profile['sketch_id']}/points/{corner_point['id']}", json=dict(zip("xy", place))), 200)
        got(part_id, frame)
    undone = ok(put(part_id, frame, frame["state"]), 200)
    assert undone["members"][0]["start"] == pytest.approx([0, 0, 0]) and codes(undone) == []


def test_an_edge_in_two_sources_is_one_member():
    part_id = new_part()
    base = block(part_id)
    ref = edge(edge_ref(part_id, base["id"], (-20, 20, 20), (20, 20, 20)))
    frame = framed(part_id, one(ref, id="first"), one(ref, section="s2", id="second"), sections=(SHS50, SHS40))
    assert [(m["source_id"], m["section"]) for m in frame["members"]] == [("second", "s2")]


def test_a_line_taken_twice_is_one_member_of_the_later_source():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    frame = framed(part_id, whole(sketch), one(line_3d(sketch, "bc"), section="s2"), sections=(SHS50, RHS))
    assert {i: m["section"] for i, m in members(frame).items()} == {mid(sketch, "ab"): "s1", mid(sketch, "bc"): "s2", mid(sketch, "cd"): "s1"}
    # A member's own section goes before its source's.
    frame = changed(part_id, frame, members={mid(sketch, "ab"): {"section": "s2"}})
    assert members(frame)[mid(sketch, "ab")]["section"] == "s2"
    names = {b["body_id"].partition("#")[2]: plain(b) for b in mesh(part_id)}
    assert names == {mid(sketch, "ab"): RHS["name"], mid(sketch, "bc"): RHS["name"], mid(sketch, "cd"): SHS50["name"]}


# --- Changing the sketch


def choices(frame: dict, *ids: str) -> dict:
    return {i: frame["state"]["members"][i] for i in ids}


def test_lines_added_moved_split_and_deleted_leave_the_others_as_they_are():
    part_id = new_part()
    sketch, frame = portal(part_id)
    ab, bc, cd = (mid(sketch, i) for i in ("ab", "bc", "cd"))
    mitre = {"ends": [f"{ab}:b", f"{bc}:a"], "kind": "mitre", "order": None, "radius": None, "gap": 2}
    kept = {**frame["state"]["members"], ab: {**frame["state"]["members"][ab], "turn": 30, "shift": [5, 0]}, bc: {**frame["state"]["members"][bc], "anchor": 2}}
    # Turned like that, the two are not alike at the corner; what is asked for is a mitre all the same.
    frame = changed(part_id, frame, members=kept, joints=[mitre])

    def as_chosen():
        now = got(part_id, frame)
        assert {i: c for i, c in now["state"]["members"].items() if i in kept} == frame["state"]["members"]
        assert now["state"]["joints"] == [mitre]
        there = joint_of(now, f"{ab}:b", f"{bc}:a")
        assert (there["kind"], there["gap"], there["chosen"]) == ("mitre", 2, True)
        return now

    edited(part_id, sketch, point("e", 1500, 2000, 1500), point("f", 1500, 2000, 0), line("fe", "f", "e"))  # lands on `bc`
    now = as_chosen()
    assert set(members(now)) == {ab, bc, cd, mid(sketch, "fe")} and now["unsaved_up"] is True
    edited(part_id, sketch, {"op": "move", "points": {"b": [0, 2500, 0], "c": [3000, 2500, 0]}})
    now = as_chosen()
    assert members(now)[ab]["end"][1] == pytest.approx(2500, abs=60) and members(now)[ab]["length_mm"] > 2400
    edited(part_id, sketch, {"op": "split", "line_id": "cd", "parts": 2})  # a point on it: the line stays one
    assert set(members(as_chosen())) == {ab, bc, cd, mid(sketch, "fe")}
    edited(part_id, sketch, {"op": "delete", "ids": ["cd"]})
    now = as_chosen()
    assert set(members(now)) == {ab, bc, mid(sketch, "fe")} and cd in now["state"]["members"]
    assert now["has_lost_reference"] is False  # the sketch is taken whole, and is still there


def test_a_2d_line_split_in_two_leaves_the_others_as_they_are():
    part_id = new_part()
    sketch = new_sketch(part_id)
    base = f"/sketch/sketches/{sketch['sketch_id']}"
    corners = [flat_point(sketch, *p) for p in ((0, 0), (0, 1000), (900, 1000), (900, 0), (300, -100), (300, 1000), (600, -100), (600, 1000))]
    left, top, right = (flat_line(sketch, a, b)["entity_id"] for a, b in zip(corners, corners[1:4]))
    for a, b in (corners[4:6], corners[6:8]):  # they cross the line that is split
        flat_line(sketch, a, b)
    middle = flat_line(sketch, flat_point(sketch, -100, 500), flat_point(sketch, 1000, 500))["entity_id"]
    frame = framed(part_id, whole(sketch))
    kept = [mid(sketch, i) for i in (left, top, right)]
    frame = changed(part_id, frame, members={**frame["state"]["members"], kept[0]: {**frame["state"]["members"][kept[0]], "turn": 45}})
    pieces = ok(client.post(f"{base}/lines/{middle}/split-trim", json={"click_x": 450, "click_y": 500}), 200)
    now = got(part_id, frame)
    assert choices(now, *kept) == choices(frame, *kept)
    assert {mid(sketch, pieces[k]["id"]) for k in ("line1", "line2")} <= {i.partition("_")[0] for i in members(now)}
    ok(client.delete(f"{base}/lines/{right}"), 200)
    now = got(part_id, frame)
    assert choices(now, *kept) == choices(frame, *kept) and kept[2] not in members(now) and codes(now) == []


@pytest.mark.parametrize("degrees", [1, 40])
def test_a_leg_that_is_leaned_over_does_not_turn(degrees):
    part_id = new_part()
    sketch, frame = portal(part_id, sections=(RHS,))
    ab = mid(sketch, "ab")
    assert members(frame)[ab]["up"] == [-1, 0, 0]  # away from the beam at its top
    lean = 2000 * math.tan(math.radians(degrees))
    edited(part_id, sketch, {"op": "move", "points": {"a": [0, 0, lean]}})
    now = got(part_id, frame)
    assert members(now)[ab]["up"] == [-1, 0, 0] and now["state"]["members"][ab] == frame["state"]["members"][ab] and codes(now) == []
    # 100 along X still, 50 across it.
    x0, _, _, x1, _, _ = box(bodies(part_id)[f"{frame['id']}#{ab}"])
    assert (x0, x1) == (pytest.approx(-50, abs=0.1), pytest.approx(50, abs=0.1))


def test_up_is_saved_once_and_not_by_a_rebuild():
    part_id = new_part()
    sketch, frame = portal(part_id, sections=(RHS,))
    edited(part_id, sketch, point("e", 1500, 0, 0), point("f", 1500, 2000, 0), line("ef", "e", "f"))
    ef = mid(sketch, "ef")
    stored = lambda: next(f for f in export_native(part_id)["document"]["parts"][0]["features"] if f["id"] == frame["id"])["state"]["members"]  # noqa: E731
    mesh(part_id)
    now = got(part_id, frame)
    assert now["unsaved_up"] is True and ef not in stored()
    before = now["state"]["members"][ef]["up"]
    dry = ok(put(part_id, frame, now["state"], dry_run=True), 200)
    assert dry["unsaved_up"] is False and ef not in stored() and got(part_id, frame)["unsaved_up"] is True
    sent = ok(put(part_id, frame, now["state"]), 200)  # as the app does, once
    assert sent["unsaved_up"] is False and stored()[ef]["up"] == before
    edited(part_id, sketch, {"op": "move", "points": {"e": [700, 0, 300]}})
    assert members(got(part_id, frame))[ef]["up"] == before


def test_a_member_turned_over_uses_the_default_until_it_is_back():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps({"a": (0, 0, 0), "b": (1000, 0, 0)}, {"ab": "ab"}))
    frame = framed(part_id, whole(sketch))
    ab = mid(sketch, "ab")
    edited(part_id, sketch, {"op": "move", "points": {"b": [0, 1000, 0]}})
    now = got(part_id, frame)
    assert codes(now) == ["turned_over"]
    assert members(now)[ab]["up"] != [0, 1, 0] == now["state"]["members"][ab]["up"] and now["unsaved_up"] is False
    assert ok(put(part_id, frame, now["state"]), 200)["state"] == frame["state"]
    edited(part_id, sketch, {"op": "move", "points": {"b": [1000, 0, 0]}})
    assert got(part_id, frame) == frame


def test_a_fourth_member_joins_a_corner_with_a_choice_and_one_leaves_it():
    part_id = new_part()
    sketch, frame = corner(part_id)
    x, y, z, u = (mid(sketch, i) for i in ("lx", "ly", "lz", "lu"))
    through = {"ends": [f"{x}:a", f"{y}:b", f"{z}:a"], "kind": "through", "order": [z, x, y], "radius": None, "gap": None}
    frame = sound(part_id, changed(part_id, frame, joints=[through]))
    corner_now = lambda: joint_of(got(part_id, frame), f"{z}:a")  # noqa: E731
    assert (corner_now()["order"], corner_now()["chosen"]) == ([z, x, y], True)
    edited(part_id, sketch, line("lu", "o", "u"))
    sound(part_id, got(part_id, frame))
    there = corner_now()
    assert set(there["ends"]) == {f"{x}:a", f"{y}:b", f"{z}:a", f"{u}:a"} and there["order"][:3] == [z, x, y] and there["chosen"]
    edited(part_id, sketch, {"op": "delete", "ids": ["lx"]})
    now = sound(part_id, got(part_id, frame))
    assert set(corner_now()["ends"]) == {f"{y}:b", f"{z}:a", f"{u}:a"} and corner_now()["order"][:2] == [z, y]
    assert now["state"]["joints"] == [through]


def test_a_state_from_before_the_last_answer_changes_no_id_and_no_up():
    part_id = new_part()
    sketch, frame = portal(part_id, sections=(RHS,))
    edited(part_id, sketch, {"op": "move", "points": {"a": [0, 0, 800]}})  # its own default would be another now
    before = got(part_id, frame)
    late = state(whole(sketch), sections=(RHS,))
    assert ok(put(part_id, frame, late), 200) == before
    ab = mid(sketch, "ab")
    late["members"] = {ab: {"turn": 15}}
    now = ok(put(part_id, frame, late), 200)
    assert members(now).keys() == members(before).keys()
    assert {i: c["up"] for i, c in now["state"]["members"].items()} == {i: c["up"] for i, c in before["state"]["members"].items()}
    assert now["state"]["members"][ab]["turn"] == 15
    # Only `up` is filled in: the turn goes when it is not sent.
    assert ok(put(part_id, frame, state(whole(sketch), sections=(RHS,))), 200) == before


def test_a_lost_line_leaves_the_others_and_the_frame_can_still_be_changed():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    sources = [one(line_3d(sketch, i), id=i) for i in ("ab", "bc", "cd")]
    frame = framed(part_id, *sources)
    cd = mid(sketch, "cd")
    edited(part_id, sketch, {"op": "delete", "ids": ["cd"]})
    now = got(part_id, frame)
    assert set(members(now)) == {mid(sketch, "ab"), mid(sketch, "bc")} and len(bodies(part_id)) == 2
    assert [(w["code"], w["member_ids"]) for w in now["warnings"]] == [("line_lost", [cd])]
    assert now["has_lost_reference"] and now["reference_reasons"] == {"state.sources[2].line.sketch_3d_ref": "line_missing"}
    changed_gap = ok(put(part_id, frame, {**now["state"], "gap": 1.5}), 200)
    assert changed_gap["joints"][0]["gap"] == 1.5 and codes(changed_gap) == ["line_lost"] and cd in changed_gap["state"]["members"]
    ok(put_state(part_id, sketch, sketch["state"]), 200)  # the line comes back (Undo in the sketch), and the member as it was
    assert members(got(part_id, frame)).keys() == members(frame).keys()
    assert ok(put(part_id, frame, frame["state"]), 200) == frame


def test_up_is_kept_while_a_whole_sketch_cannot_be_read(monkeypatch):
    """The app changes the gap with a state that has no `up` in it, while the plane of the sketch is lost."""
    part_id = new_part()
    sketch, frame = portal(part_id, sections=(RHS,))
    edited(part_id, sketch, {"op": "move", "points": {"a": [0, 0, 800]}})  # its own default would be another now
    other = new_sketch_3d(part_id, *steps({"a": (0, 0, 900), "b": (900, 0, 900)}, {"ab": "ab"}))
    before = got(part_id, frame)
    more = changed(part_id, frame, sources=[whole(sketch), whole(other, id="other")])
    assert mid(other, "ab") in more["state"]["members"]
    with monkeypatch.context() as broken:
        broken.setattr(fabrication, "_read_sketch", lambda *_: fabrication.NO_PLACE)
        now = ok(put(part_id, frame, state(whole(sketch), sections=(RHS,), gap=1)), 200)
        assert codes(now) == ["line_lost"] and now["members"] == []
        assert now["state"]["members"].keys() == before["state"]["members"].keys()  # and not the one whose source was taken out
    now = got(part_id, frame)
    assert [m["up"] for m in now["members"]] == [m["up"] for m in before["members"]] and now["unsaved_up"] is False


def test_a_line_that_is_made_a_construction_line_is_lost():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    alone, all_of_it = framed(part_id, one(line_3d(sketch, "ab")), one(line_3d(sketch, "bc"), id="two")), framed(part_id, whole(sketch))
    edited(part_id, sketch, {"op": "set_line", "id": "ab", "construction": True})
    now = got(part_id, alone)
    assert codes(now) == ["line_lost"] and list(now["reference_reasons"].values()) == ["construction"] and len(now["members"]) == 1
    now = got(part_id, all_of_it)
    assert codes(now) == [] and len(now["members"]) == 2


# --- Undo, dry runs, files


def test_undo_to_every_earlier_state_is_exact():
    part_id = new_part()
    sketch, frame = corner(part_id, dict(sections=(SHS50, RHS)))
    x, y, z = (mid(sketch, i) for i in ("lx", "ly", "lz"))
    meshes = lambda: {b["body_id"]: b["mesh_key"] for b in mesh(part_id)}  # noqa: E731
    seen = [(frame, meshes())]
    ends = [f"{x}:a", f"{y}:b", f"{z}:a"]
    with_turn = lambda s: {**s, "members": {**s["members"], x: {**s["members"][x], "turn": 45}}}  # noqa: E731
    changes = [
        lambda s: {**s, "joints": [{"ends": ends, "kind": "through", "order": [x, z, y]}]},
        lambda s: {**s, "joints": [{"ends": ends, "kind": "mitre"}]},
        with_turn,
        lambda s: {**s, "gap": 3},
        lambda s: {**s, "sources": [{**s["sources"][0], "section": "s2"}]},
        lambda s: {**s, "sources": [{**s["sources"][0], "except": ["ly"]}]},
        lambda s: {**s, "members": {x: {"section": "s1", "anchor": 7, "shift": [3, -2], "mirror": True}}},
        lambda s: {**s, "sources": []},
    ]
    for change in changes:
        frame = ok(put(part_id, frame, change(frame["state"])), 200)
        assert (frame, meshes()) != seen[-1]
        seen.append((frame, meshes()))
    assert seen[-1][0]["members"] == [] and seen[-1][1] == {}
    for answer, keys in [*reversed(seen), *seen]:
        assert ok(put(part_id, frame, answer["state"]), 200) == answer == got(part_id, frame)
        assert meshes() == keys


def test_a_dry_run_changes_nothing():
    part_id = new_part()
    sketch, frame = portal(part_id)
    held = bodies(part_id)
    revision = lambda: client.get(url(part_id, frame)).headers["X-Document-Revision"]  # noqa: E731
    saved, before = export_native(part_id), revision()
    other = {**frame["state"], "gap": 5, "members": {}}
    tried = put(part_id, frame, other, dry_run=True)
    assert ok(tried, 200)["state"]["gap"] == 5 and tried.headers["X-Document-Revision"] == before == revision()
    assert got(part_id, frame) == frame and export_native(part_id) == saved
    assert all(shape.IsSame(held[body_id]) for body_id, shape in bodies(part_id).items())
    real = put(part_id, frame, other)
    assert ok(real, 200) == tried.json() and real.headers["X-Document-Revision"] != before


def test_a_file_saved_and_read_gives_the_same_frame():
    part_id = new_part()
    base = block(part_id, 0, 3000, -40, 0, -100, 0)
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    foot = one(edge(edge_ref(part_id, base["id"], (0, 0, 0), (3000, 0, 0))), section="s2", id="foot")
    frame = framed(part_id, whole(sketch, "cd"), foot, sections=(SHS50, IPE100))
    ab, bc = mid(sketch, "ab"), mid(sketch, "bc")
    joint = {"ends": [f"{ab}:b", f"{bc}:a"], "kind": "through", "order": [bc, ab]}
    frame = changed(part_id, frame, joints=[joint], gap=2, members={ab: {"turn": 90, "anchor": "centroid", "shift": [1, 2]}})
    volumes = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    saved = json.loads(json.dumps(export_native(part_id)))
    twin = remint_native_identity(copy.deepcopy(saved))  # "Save As": the part and the flat sketches get other ids
    import_native(saved)
    assert got(part_id, frame) == frame and export_native(part_id) == saved
    assert {body_id: volume(shape) for body_id, shape in bodies(part_id).items()} == pytest.approx(volumes)
    import_native(twin)
    again = got(twin["document"]["parts"][0]["id"], frame)
    assert again["members"] == frame["members"] and again["joints"] == frame["joints"]


@pytest.mark.parametrize("wrong", [{"gap": "wide"}, {"sections": []}, {"sources": [{"id": "a", "section": "s1"}]}, {"joints": [{"ends": [], "kind": "mitre"}]}])
def test_a_file_with_no_state_in_it_is_refused_in_words(wrong):
    part_id = new_part()
    _, frame = portal(part_id)
    saved = export_native(part_id)
    next(f for f in saved["document"]["parts"][0]["features"] if f["id"] == frame["id"])["state"].update(wrong)
    answer = client.post("/document/import/native", json=saved)
    assert answer.status_code in (400, 422), answer.text


# --- What is done with the members


def cylinder(part_id: str, x: float, y: float, radius: float) -> dict:
    """A round sketch on XY."""
    sketch = new_sketch(part_id)
    body = {"center_point_id": flat_point(sketch, x, y), "radius": radius}
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/circles", json=body))
    return sketch


def test_a_hole_a_fillet_and_a_mirror_of_the_frame():
    part_id = new_part()
    sketch, frame = portal(part_id)
    ab, bc, cd = (f"{frame['id']}#{mid(sketch, i)}" for i in ("ab", "bc", "cd"))
    before = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    hole = cylinder(part_id, 0, 1000, 10)
    ok(post_extrude(part_id, hole, extrude_type="cut", start_distance=-100, end_distance=100, target_body_ids=[ab]))
    now = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    assert now[ab] == pytest.approx(before[ab] - 2 * 3 * math.pi * 100, rel=1e-6) and now[bc] == before[bc]
    bottom = next(
        {"body_id": cd, "shape_type": "edge", "index": e}
        for e in range(200)
        if client.post(f"/document/parts/{part_id}/fillet-features", json={"edge_refs": [{"body_id": cd, "shape_type": "edge", "index": e}], "radius": 1}).status_code == 201
    )
    assert bottom and volume(bodies(part_id)[cd]) != pytest.approx(before[cd], rel=1e-7)
    mirror = {"source_body_ids": [], "source_feature_ids": [frame["id"]], "mirror_plane": {"fixed_plane": "YZ"}}
    ok(client.post(f"/document/parts/{part_id}/mirror-features", json=mirror))
    all_of_them = bodies(part_id)
    assert len(all_of_them) == 6
    copies = sorted(volume(shape) for body_id, shape in all_of_them.items() if body_id not in now)
    assert copies == pytest.approx(sorted(volume(all_of_them[i]) for i in (ab, bc, cd)), rel=1e-5)
    # The frame changes under all of that, and it all follows.
    edited(part_id, sketch, {"op": "move", "points": {"c": [2900, 2000, 0], "d": [2900, 0, 0]}})
    after = bodies(part_id)
    assert len(after) == 6 and volume(after[bc]) < volume(all_of_them[bc])
    assert not [f for f in ok(client.get(f"/document/parts/{part_id}/features"), 200) if f.get("has_lost_reference")]


def test_members_merged_patterned_and_hidden():
    part_id = new_part()
    sketch, frame = portal(part_id)
    ids = [m["body_id"] for m in frame["members"]]
    body = {"source_body_ids": [ids[0]], "direction_1": {"fixed_axis": "z"}, "count_1": 3, "spacing_1": 500}
    ok(client.post(f"/document/parts/{part_id}/pattern-features", json=body))
    assert len(bodies(part_id)) == 5
    ok(client.patch(f"/document/parts/{part_id}/visibility", json={"hidden": True, "body_ids": [ids[1]]}), 200)
    assert [b["body_id"] for b in mesh(part_id) if b["hidden"]] == [ids[1]]
    ok(client.post(f"/document/parts/{part_id}/merge-features", json={"body_ids": ids[1:]}))
    assert len(bodies(part_id)) == 4


def test_deleting_the_sketch_takes_the_frame_with_it():
    part_id = new_part()
    sketch, frame = portal(part_id)
    assert client.delete(f"/document/parts/{part_id}/features/{sketch['id']}").status_code == 400
    gone = ok(client.delete(f"/document/parts/{part_id}/features/{sketch['id']}/cascade"), 200)
    assert set(gone["deleted_feature_ids"]) == {sketch["id"], frame["id"]} and bodies(part_id) == {}


def test_a_frame_with_lines_of_something_else_stays_without_those_of_a_deleted_sketch():
    """There is no Undo for a deleted feature: the joints and turns chosen for all the other members would be lost for good."""
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    brace = chain_sketch(part_id, [(0, 1500), (500, 2000)])
    tie = new_sketch_3d(part_id, *steps({"a": (0, 0, 0), "b": (3000, 0, 0)}, {"ab": "ab"}))
    base = block(part_id, 0, 3000, -40, 0, -100, -50)
    on_edge = one(edge(edge_ref(part_id, base["id"], (0, 0, -50), (3000, 0, -50))), id="edge")
    frame = framed(part_id, whole(sketch), whole(brace, id="brace"), one(line_3d(tie, "ab"), id="tie"), on_edge)
    ab, bc, cd = (mid(sketch, i) for i in ("ab", "bc", "cd"))
    joint = {"ends": [f"{ab}:b", f"{bc}:a"], "kind": "through", "order": [bc, ab]}
    frame = changed(part_id, frame, joints=[joint], members={cd: {"turn": 90}})
    lost = next(m["body_id"] for m in frame["members"] if m["source_id"] == "brace")
    cut = lambda x, y, *ids: ok(post_extrude(part_id, cylinder(part_id, x, y, 5), extrude_type="cut", start_distance=-100, end_distance=100, target_body_ids=list(ids)))  # noqa: E731
    hole, both, plate = cut(250, 1750, lost), cut(0, 1500, lost, f"{frame['id']}#{ab}"), cut(250, -75, lost, base["id"])
    # A boss on a flat side of the brace: a rebuild refuses the whole part when the plane of a sketch is gone.
    on_face = lambda n: {"plane_type": "offset_face", "face_refs": [{"face_ref": {"body_id": lost, "shape_type": "face", "index": n}}], "offset": 0}  # noqa: E731
    tried = (client.post(f"/document/parts/{part_id}/create-plane-features", json=on_face(n)) for n in range(20))
    plane = next(made.json() for made in tried if made.status_code == 201)
    drawn = new_sketch(part_id, None, plane_feature_id=plane["id"])
    ok(client.post(f"/sketch/sketches/{drawn['sketch_id']}/circles", json={"center_point_id": flat_point(drawn, 0, 0), "radius": 5}))
    boss = ok(post_extrude(part_id, drawn))
    assert len(mesh(part_id)) == len(frame["members"]) + 2

    def deleted(what: dict) -> set[str]:
        path = f"/document/parts/{part_id}/features/{what['id']}/cascade"
        said = ok(client.get(f"{path}-preview"), 200)["feature_ids"]
        assert ok(client.delete(path), 200)["deleted_feature_ids"] == said
        return set(said)

    assert deleted(brace) == {one["id"] for one in (brace, hole, plane, drawn, boss)}
    now = got(part_id, frame)
    assert now["state"] == frame["state"] and codes(now).count("line_lost") == 1 and now["has_lost_reference"]
    assert {m["id"] for m in now["members"]} == {m["id"] for m in frame["members"] if m["body_id"] != lost}
    assert joint_of(now, f"{ab}:b", f"{bc}:a")["kind"] == "through"
    assert {b["body_id"] for b in mesh(part_id)} == {base["id"]} | {m["body_id"] for m in now["members"]}
    assert deleted(tie) == {tie["id"]} and deleted(base) == {base["id"], plate["id"]}
    left = {f["id"] for f in ok(client.get(f"/document/parts/{part_id}/features"), 200)}
    assert both["id"] in left  # it is in a member that stayed, too
    now = got(part_id, frame)
    assert set(members(now)) == {ab, bc, cd}
    import_native(json.loads(json.dumps(export_native(part_id))))
    assert got(part_id, frame) == now
    tidy = changed(part_id, frame, sources=frame["state"]["sources"][:1])  # what is gone can be taken out
    assert codes(tidy) == [] and tidy["state"]["joints"] == frame["state"]["joints"] and tidy["state"]["members"][cd]["turn"] == 90
    assert deleted(sketch) == {sketch["id"], frame["id"], both["id"]}  # its last lines


def test_what_is_made_on_a_member_along_an_edge_of_a_lost_member_goes_too():
    part_id = new_part()
    stays, goes = (new_sketch_3d(part_id, *steps({"a": (x, 0, 0), "b": (x, 900, 0)}, {"ab": "ab"})) for x in (0, 500))
    first = framed(part_id, whole(stays), whole(goes, id="goes"))
    lost = f"{first['id']}#{mid(goes, 'ab')}"
    straight = (post(part_id, state(whole(stays), one(edge({"body_id": lost, "shape_type": "edge", "index": n}), id="edge"))) for n in range(40))
    second = next(made.json() for made in straight if made.status_code == 201)
    along = next(m["body_id"] for m in second["members"] if m["source_id"] == "edge")
    hole = ok(post_extrude(part_id, cylinder(part_id, 500, 400, 5), extrude_type="cut", start_distance=-100, end_distance=100, target_body_ids=[along]))
    gone = ok(client.delete(f"/document/parts/{part_id}/features/{goes['id']}/cascade"), 200)
    assert set(gone["deleted_feature_ids"]) == {goes["id"], hole["id"]} and len(mesh(part_id)) == 2


def test_two_deletes_take_no_more_than_was_said_of_each():
    """An app that deletes several features asks what goes with each, and then deletes them one after another."""
    part_id = new_part()
    sketches = [chain_sketch(part_id, [(0, 0), (0, 500)]), new_sketch_3d(part_id, *steps({"a": (0, 500, 0), "b": (600, 500, 0)}, {"ab": "ab"}))]
    frame = framed(part_id, *(whole(sketch, id=str(n)) for n, sketch in enumerate(sketches)))
    paths = [f"/document/parts/{part_id}/features/{sketch['id']}/cascade" for sketch in sketches]
    said = [ok(client.get(f"{path}-preview"), 200)["feature_ids"] for path in paths]
    assert [ok(client.delete(path), 200)["deleted_feature_ids"] for path in paths] == said == [[sketch["id"]] for sketch in sketches]
    assert got(part_id, frame)["members"] == [] and got(part_id, frame)["state"] == frame["state"]


def test_the_flat_sketch_of_a_frame_is_used_up():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (0, 500), (500, 500)])
    frame = framed(part_id, whole(sketch))
    sketch_ids = [f["id"] for f in ok(client.get(f"/document/parts/{part_id}/features"), 200)]
    assert sketch_ids == [sketch["id"], frame["id"]] and feature(part_id, sketch["id"])["locked"] is True


def test_a_ring_is_refused():
    part_id = new_part()
    sketch, frame = portal(part_id)
    mirror = {"source_body_ids": [], "source_feature_ids": [frame["id"]], "mirror_plane": {"fixed_plane": "XY"}}
    made = ok(client.post(f"/document/parts/{part_id}/mirror-features", json=mirror))
    copy_id = next(i for i in bodies(part_id) if i.startswith(made["id"]))
    before = got(part_id, frame)
    for body_id in (copy_id, frame["members"][0]["body_id"]):
        source = one(edge({"body_id": body_id, "shape_type": "edge", "index": 0}), id="ring")
        for dry_run in (True, False):
            answer = put(part_id, frame, {**before["state"], "sources": [*before["state"]["sources"], source]}, dry_run=dry_run)
            assert refused(answer)["type"] == "depends_on_this_feature"
    assert got(part_id, frame) == before


# --- Materials and names


def test_a_member_is_of_its_own_material_then_its_sections_then_the_parts():
    part_id = new_part()
    sketch, frame = portal(part_id, material=None)
    ids = [m["body_id"] for m in frame["members"]]
    masses = lambda: ok(client.get(f"/document/parts/{part_id}/mass-properties"), 200)["body_masses"]  # noqa: E731
    volumes = {body_id: volume(shape) for body_id, shape in bodies(part_id).items()}
    assert masses() == {} and [m["mass_kg"] for m in frame["members"]] == [None] * 3
    ok(client.put(f"/document/parts/{part_id}/default-material", json={"material": ALUMINIUM}), 200)
    of = lambda density: {i: v * density * 1e-3 for i, v in volumes.items()}  # noqa: E731
    assert masses() == pytest.approx(of(2.7))
    sections = [{**used, "material": STEEL} for used in frame["state"]["sections"]]
    now = changed(part_id, frame, sections=sections)
    assert masses() == pytest.approx(of(7.85)) and now["members"][0]["mass_kg"] == pytest.approx(of(7.85)[ids[0]] / 1000)
    ok(client.put(f"/document/parts/{part_id}/bodies/{quote(ids[0], safe='')}/material", json={"material": ALUMINIUM}), 200)
    assert masses() == pytest.approx(of(7.85) | {ids[0]: of(2.7)[ids[0]]})
    assert got(part_id, frame)["members"][0]["mass_kg"] == pytest.approx(of(2.7)[ids[0]] / 1000)


def test_names_in_the_mesh_and_in_a_step_file():
    part_id = new_part()
    base = block(part_id)
    sketch, frame = portal(part_id, sections=(CHS48,))
    names = {b["body_id"]: b["name"] for b in mesh(part_id)}
    assert names == {base["id"]: None} | {m["body_id"]: f"{m['item']} CHS 48.3x3.2" for m in frame["members"]}
    by_key = ok(client.post(f"/document/parts/{part_id}/mesh", json={"known": [b["mesh_key"] for b in mesh(part_id)]}), 200)
    assert {b["body_id"]: b["name"] for b in by_key} == names and all(b["mesh"] is None for b in by_key)
    step = client.get(f"/document/parts/{part_id}/export/step")
    assert step.status_code == 200 and step.text.count("PRODUCT('1 CHS 48.3x3.2'") >= 1


def test_equal_members_are_solids_of_their_own_in_a_step_file():
    """They are one shape in several places, and one of them is of another material."""
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps({n: (x, y, 0) for n, x, y in (("a", 0, 0), ("b", 0, 1000), ("c", 500, 0), ("d", 500, 1000))}, {"ab": "ab", "cd": "cd"}))
    frame = framed(part_id, whole(sketch))
    body_id = frame["members"][0]["body_id"]
    ok(client.put(f"/document/parts/{part_id}/bodies/{quote(body_id, safe='')}/material", json={"material": ALUMINIUM}), 200)
    text = "".join(client.get(f"/document/parts/{part_id}/export/step").text.split())
    products = re.findall(r"PRODUCT\('([^']*)'", text)
    assert sorted(products) == ["1SHS50x50x3", "2SHS50x50x3"]  # two items: they differ in material
    of_material = re.findall(r"PROPERTY_DEFINITION\('materialproperty','materialname',(#\d+)\)", text)
    assert len(of_material) == len(set(of_material)) == 2
    # And each is still in its place.
    data = base64.b64encode(client.get(f"/document/parts/{part_id}/export/step").content).decode()
    read = new_part()
    ok(client.post(f"/document/parts/{read}/import-features", json={"source_format": "step", "data_base64": data}))
    corners = lambda part: [tuple(round(f(c), 2) for c in zip(*(v for b in mesh(part) for v in b["mesh"]["vertices"]))) for f in (min, max)]  # noqa: E731
    assert corners(read) == corners(part_id) == [(-25, 0, -25), (525, 1000, 25)]


def test_a_bent_piece_and_a_member_cut_in_two():
    part_id = new_part()
    points, lines = {"a": (0, 0, 0), "b": (0, 800, 0), "c": (800, 800, 0), "d": (400, 800, -300), "e": (400, 800, 300)}, {"ab": "ab", "bc": "bc", "de": "de"}
    sketch = new_sketch_3d(part_id, *steps(points, lines), {"op": "set_bend", "point_id": "b", "radius": 150})
    frame = sound(part_id, framed(part_id, whole(sketch), sections=(CHS48,)))
    ab, bc, de = (mid(sketch, i) for i in ("ab", "bc", "de"))
    bent = next(m for m in frame["members"] if ab in m["line_ids"])
    assert sorted(bent["line_ids"]) == sorted([ab, bc]) and bent["length_mm"] == pytest.approx(1600 - 300 + 75 * math.pi)
    assert set(members(frame)) == {bent["id"], de, f"{de}_2"}
    assert {plain(b) for b in mesh(part_id)} == {"CHS 48.3x3.2"}


def test_a_bent_piece_is_told_of_by_the_line_it_is_named_after():
    """The beam is drawn first and the post runs into its start, so the piece begins with the other line."""
    part_id = new_part()
    points = {"o": (0, 0, 0), "x": (1000, 0, 0), "a": (0, -500, 0)}
    bend = {"op": "set_bend", "point_id": "o", "radius": 150}
    sketch = new_sketch_3d(part_id, *steps(points, {"beam": "ox", "post": "ao"}), bend)
    beam, post_ = mid(sketch, "beam"), mid(sketch, "post")
    frame = framed(part_id, one(line_3d(sketch, "beam"), id="b"), one(line_3d(sketch, "post"), section="s2", id="p"), sections=(SHS50, SHS50))
    (bent,) = frame["members"]
    assert bent["id"] == beam and bent["line_ids"] == [post_, beam]
    assert (bent["source_id"], bent["section"]) == ("b", "s1") and bent["up"] == [0, 1, 0]


# --- Joints


def test_the_ways_to_make_a_corner():
    part_id = new_part()
    sketch, frame = corner(part_id)
    before = export_native(part_id)
    ends = [f"{mid(sketch, i)}:{side}" for i, side in (("lx", "a"), ("ly", "b"), ("lz", "a"))]
    ways = ok(client.post(url(part_id, frame, "/joint-options"), json={"ends": ends}), 200)
    assert [o["kind"] for o in ways if o["chosen"]] == ["through"] and {"mitre", "through", "open"} == {o["kind"] for o in ways}
    for option in ways:
        assert {b["member_id"] for b in option["bodies"]} == {e.partition(":")[0] for e in ends} and all(b["mesh"]["vertices"] for b in option["bodies"])
        made = changed(part_id, frame, joints=[{k: option[k] for k in ("ends", "kind", "order", "radius")}])
        there = joint_of(made, *ends)
        assert (there["kind"], there["chosen"]) == (option["kind"], True) and there["order"] == option["order"]
    ok(put(part_id, frame, frame["state"]), 200)
    assert export_native(part_id) == before
    assert ok(client.post(url(part_id, frame, "/joint-options"), json={"ends": ["m1:a", "m2:b"]}), 200) == []


def test_a_way_to_make_a_corner_that_cannot_be_built_is_left_out(monkeypatch):
    part_id = new_part()
    sketch, frame = corner(part_id)
    ends = [f"{mid(sketch, i)}:{side}" for i, side in (("lx", "a"), ("ly", "b"), ("lz", "a"))]
    ask = lambda: ok(client.post(url(part_id, frame, "/joint-options"), json={"ends": ends}), 200)  # noqa: E731
    build = options.built_shapes

    def fails(layout):
        if any(joint.kind in broken for joint in layout.joints):
            raise RuntimeError("the kernel gave up")
        return build(layout)

    monkeypatch.setattr(options, "built_shapes", fails)
    kinds = lambda ways: {o["kind"]: (o["chosen"], bool(o["bodies"]), [w["code"] for w in o["warnings"]]) for o in ways}  # noqa: E731
    fine, now = (False, True, []), (True, True, [])
    broken = ("mitre",)
    assert kinds(ask()) == {"through": now, "open": fine}
    broken = ("through",)  # the one in use is still there, without a picture
    assert kinds(ask()) == {"mitre": fine, "through": (True, False, ["not_built"]), "open": fine}
    assert got(part_id, frame) == frame


def test_a_frame_that_cannot_be_built_can_still_be_read_and_changed(monkeypatch):
    part_id = new_part()
    sketch, frame = portal(part_id)

    def fails(*_):
        raise RuntimeError("the kernel gave up")

    with monkeypatch.context() as broken:
        broken.setattr(fabrication, "build_frame", fails)
        now = changed(part_id, frame, gap=1)
        assert codes(now) == ["not_built"] and now["members"] == [] and bodies(part_id) == {}
        ends = frame["joints"][0]["ends"]
        ways = ok(client.post(url(part_id, frame, "/joint-options"), json={"ends": ends}), 200)
        assert {"mitre", "open"} <= {o["kind"] for o in ways} and all(o["bodies"] for o in ways)  # so the corner can be put right
        assert refused(post(part_id, state(whole(sketch), gap=7)))["type"] == "fabrication_failed"
    assert ok(put(part_id, frame, frame["state"]), 200) == frame


def test_a_member_of_which_nothing_is_left_does_not_stop_the_part():
    """An upright post and a leaning one cross a rail in all but the same place: the rail's middle piece is 0.003 mm long."""
    part_id = new_part()
    base = block(part_id)
    points = {"a": (0, 500, 0), "b": (1000, 500, 0), "c": (500, 500.009, -500), "d": (500, 500.009, 500), "e": (500, 199.994, -500), "f": (500, 799.994, 500)}
    posts = new_sketch_3d(part_id, *steps({k: points[k] for k in "cdef"}, {"one": "cd", "two": "ef"}))
    rail = new_sketch_3d(part_id, *steps({k: points[k] for k in "ab"}, {"rail": "ab"}))
    both = state(whole(posts), whole(rail, section="s2", id="rail"), sections=(RHS, SHS40))
    assert refused(post(part_id, both))["type"] == "fabrication_failed"
    frame = framed(part_id, whole(posts), sections=(RHS, SHS40))
    now = changed(part_id, frame, sources=both["sources"])
    assert codes(now) == ["not_built"] and now["members"] == []
    assert [b["body_id"] for b in mesh(part_id)] == [base["id"]]


def test_a_joint_that_is_no_longer_possible_falls_back_and_is_kept():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    frame = framed(part_id, whole(sketch), sections=(CHS48, SHS50))
    ab, bc = mid(sketch, "ab"), mid(sketch, "bc")
    bend = {"ends": [f"{ab}:b", f"{bc}:a"], "kind": "bend", "order": None, "radius": 200, "gap": None}
    frame = changed(part_id, frame, joints=[bend])
    assert len(frame["members"]) == 2
    now = changed(part_id, frame, members={bc: {"section": "s2"}})
    assert "joint_fell_back" in codes(now) and len(now["members"]) == 3 and now["state"]["joints"] == [bend]


# --- What is refused


def test_refusals():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    flat_sketch = chain_sketch(part_id, [(0, 0), (100, 0)])
    good = state(whole(sketch))
    frame = ok(post(part_id, good))
    member = mid(sketch, "ab")
    thick = section("Too thick", "tube_rect", source="typed", h=50, b=50, t=30, ro=6, ri=3)
    wrong = {
        "invalid_section": [
            state(whole(sketch), sections=(thick,)),
            state(whole(sketch), sections=(section("What", "hexagon", h=5),)),
            state(whole(sketch), sections=(section("Own", "own", source="own"),)),
            state(whole(sketch, section="s9")),
            {**good, "members": {member: {"section": "s9"}}},
        ],
        "invalid_joint": [
            {**good, "joints": [{"ends": [f"{member}:a", "m2:b"], "kind": "glue"}]},
            {**good, "joints": [{"ends": [f"{member}:a"], "kind": "mitre"}]},
            {**good, "joints": [{"ends": ["a", "b"], "kind": "mitre"}]},
            {**good, "joints": [{"ends": [f"{member}:a", "m2:b"], "kind": "bend", "radius": -1}]},
        ],
        "invalid_state": [
            {**good, "gap": -1},
            {**good, "members": {member: {"anchor": 12}}},
            state(whole(sketch), whole(sketch)),
            state({"id": "a", "section": "s1"}),
        ],
        "not_a_straight_line": [state(one({"sketch_id": flat_sketch["sketch_id"], "entity_type": "arc", "entity_id": "a"}))],
    }
    for kind, states in wrong.items():
        for each in states:
            for answer in (post(part_id, each), put(part_id, frame, each), put(part_id, frame, each, dry_run=True)):
                detail = refused(answer)
                assert detail["type"] == kind and (kind == "not_a_straight_line" or detail["reason"]), detail
    assert refused(post(part_id, state()))["type"] == "no_lines"
    assert refused(post(part_id, state(whole(sketch, "ab", "bc", "cd"))))["type"] == "no_lines"
    gone = [one(line_3d(sketch, "zz")), whole({"id": "nowhere"}), one({"sketch_id": flat_sketch["sketch_id"], "entity_type": "line", "entity_id": "zz"})]
    for source in gone:
        detail = refused(post(part_id, state(source)))
        assert (detail["type"], detail["source_id"]) == ("line_missing", source["id"])
        now = ok(put(part_id, frame, state(source)), 200)  # changing one never fails for that
        assert now["members"] == [] and codes(now) == ["line_lost"]
    assert ok(put(part_id, frame, frame["state"]), 200) == frame
    assert client.get(url(part_id, {"id": sketch["id"]})).status_code == 404


def test_a_round_edge_is_no_line_and_a_straight_one_that_becomes_round_is_lost():
    part_id = new_part()
    ok(post_extrude(part_id, cylinder(part_id, 0, 0, 30), end_distance=50))
    (tube,) = bodies(part_id)
    sketch = new_sketch_3d(part_id, *steps({"a": (0, 0, 100), "b": (0, 200, 100)}, {"ab": "ab"}))
    frame = framed(part_id, whole(sketch))
    refusals = []
    for index in range(3):
        source = one(edge({"body_id": tube, "shape_type": "edge", "index": index}), id=f"edge {index}")
        answers = post(part_id, state(source)), put(part_id, frame, {**frame["state"], "sources": [whole(sketch), source]})
        assert (answers[0].status_code, answers[1].status_code) in ((201, 200), (422, 422))
        refusals += [refused(a) for a in answers if a.status_code == 422]
    assert len(refusals) == 4 and {r["type"] for r in refusals} == {"not_a_straight_line"}  # its two circles


def test_a_frame_made_further_up_the_tree():
    part_id = new_part()
    sketch = new_sketch_3d(part_id, *steps(*PORTAL))
    later = block(part_id)
    frame = ok(post(part_id, state(whole(sketch)), insert_before=later["sketch_feature_id"]))
    ids = [f["id"] for f in ok(client.get(f"/document/parts/{part_id}/features"), 200)]
    assert ids == [sketch["id"], frame["id"], later["sketch_feature_id"], later["id"]]


def test_the_server_says_that_it_can():
    assert "fabrications" in ok(client.get("/health"), 200)["api_features"]


def test_a_section_the_user_drew_with_a_place_for_the_line():
    part_id = new_part()
    corners = [(0, 0), (40, 0), (40, 10), (0, 10)]
    sides = [{"start": a, "end": b} for a, b in zip(corners, corners[1:] + corners[:1])]
    own = section("My flat", "own", source="own", outline={"loops": [sides], "origin": [0, 0]})
    sketch = new_sketch_3d(part_id, *steps({"a": (0, 0, 0), "b": (0, 0, 500)}, {"ab": "ab"}))
    frame = framed(part_id, whole(sketch), sections=(own,), members={mid(sketch, "ab"): {"anchor": "origin"}})
    (shape,) = bodies(part_id).values()
    assert volume(shape) == pytest.approx(400 * 500)
    x0, y0, z0, x1, y1, z1 = box(shape)
    assert (abs(x1 - x0), y1 - y0, z0, z1) == pytest.approx((40, 10, 0, 500), abs=1e-3) and min(abs(x0), abs(x1)) == pytest.approx(0, abs=1e-3) == abs(y0)
    assert codes(frame) == []


# --- Speed


def test_one_joint_of_200_members_is_changed_quickly():
    """The brief asks for under 1 s; it took 0.1 to 0.2 s where this was written. The limit here is wider, for busy CI machines; what does not
    depend on the machine is that only the two members at the joint are meshed again."""
    part_id = new_part()
    points, lines = {}, {}
    for i in range(21):
        points |= {f"{n}{i}": (i * 1000, y, z) for n, y, z in (("a", 0, 0), ("b", 800, 0), ("c", 800, 700), ("d", 0, 700))}
        lines |= {f"{a}{b}{i}": (f"{a}{i}", f"{b}{i}") for a, b in ("ab", "bc", "dc", "ad")}
        if i:
            lines |= {f"{n}{n}{i}": (f"{n}{i - 1}", f"{n}{i}") for n in "abcd"} | {f"x{i}": (f"a{i - 1}", f"b{i}"), f"y{i}": (f"d{i - 1}", f"c{i}")}
    sketch = new_sketch_3d(part_id, *steps(points, lines))
    frame = framed(part_id, whole(sketch))
    assert len(frame["members"]) >= 200 and codes(frame) == []
    known = [b["mesh_key"] for b in mesh(part_id)]
    there = joint_of(frame, f"{mid(sketch, 'ab0')}:b")
    start = time.perf_counter()
    choice = {"ends": there["ends"], "kind": "through", "order": there["order"][::-1]}
    now = ok(put(part_id, frame, {**frame["state"], "joints": [choice]}), 200)
    sent = ok(client.post(f"/document/parts/{part_id}/mesh", json={"known": known}), 200)
    took = time.perf_counter() - start
    again = {b["body_id"] for b in sent if b["mesh"] is not None}
    assert joint_of(now, *there["ends"])["chosen"] and 0 < len(again) <= len(there["ends"])
    assert took < 5, took
