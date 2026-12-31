"""The user's own sections (docs/fabrications-worker-briefs.md, brief F): a closed sketch, or the one sketch of an AI's plan, as the outline of
a section, and frames made of such sections. Y is up.

The sections here are made up: a T-slot shape and a lopsided one."""

import json
import math

import numpy as np
import pytest

from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.document.extrude import face_for_profile
from app.document.models import ResolvedPlane
from app.fabrication import section_shape
from app.sketch.profile import detect_profile
from app.sketch.store import _current_sketches, get_sketch_or_404
from tests.fabrication_support import box, overlap, solids
from tests.sketch3d_support import line, point
from tests.test_fabrication_cut_list import cut_list
from tests.test_fabrication_feature import STEEL, exact_volume, framed, got, members, mid, section, state, steps, url, whole
from tests.test_sketch_3d_feature import new_sketch_3d
from tests.wall_helpers import arc, bodies, chain, chain_sketch, client, export_native, import_native, new_part, new_sketch, ok, spline
from tests.wall_helpers import line as flat_line
from tests.wall_helpers import point as flat_point

ROOT = 1 - math.pi / 4


def from_sketch(part_id: str, sketch: dict):
    return client.post("/document/sections/from-sketch", json={"part_id": part_id, "sketch_feature_id": sketch["id"]})


def refused(response) -> str:
    assert response.status_code == 422, response.text
    detail = response.json()["detail"]
    assert detail["type"] == "invalid_section"
    return detail["reason"]


def circle(sketch: dict, x: float, y: float, radius: float) -> None:
    centre = flat_point(sketch, x, y)
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/circles", json={"center_point_id": centre, "radius": radius}))


# A T-slot of 20 x 20: in each side an opening 5.2 wide through a lip of 1.5, opening to 11 and narrowing again down to 6 deep; a hole in the
# middle.
_SIDE = [(-10, -10), (-2.6, -10), (-2.6, -8.5), (-5.5, -8.5), (-5.5, -7.25), (-2.9, -4), (2.9, -4), (5.5, -7.25), (5.5, -8.5), (2.6, -8.5), (2.6, -10)]
T_SLOT = [p for quarter in range(4) for p in [((x, y), (-y, x), (-x, -y), (y, -x))[quarter] for x, y in _SIDE]]
T_SLOT_AREA = 400 - 4 * (5.2 * 1.5 + 11 * 1.25 + (11 + 5.8) / 2 * 3.25) - math.pi * 2.1**2


def t_slot(part_id: str, at=(0.0, 0.0)) -> dict:
    sketch = new_sketch(part_id)
    chain(sketch, [(x + at[0], y + at[1]) for x, y in T_SLOT], closed=True)
    circle(sketch, at[0], at[1], 2.1)
    return sketch


def lopsided(part_id: str) -> dict:
    """60 x 50 over all: a foot, a rounded step, a sloping side and a narrow top. Nothing of it matches anything else of it."""
    sketch = new_sketch(part_id)
    corners = {name: flat_point(sketch, *p) for name, p in {"a": (0, 0), "b": (60, 0), "c": (60, 15), "d": (45, 30), "o": (45, 15), "e": (20, 30), "f": (10, 50), "g": (0, 50)}.items()}
    for pair in ("ab", "bc", "de", "ef", "fg", "ga"):
        flat_line(sketch, corners[pair[0]], corners[pair[1]])
    arc(sketch, corners["o"], corners["c"], corners["d"])
    return sketch


# Under the arc: 60 x 15, a quarter circle of 15, 45 x 15 less that; above y = 30 the sloping part.
LOPSIDED_AREA = 60 * 15 + 45 * 15 + math.pi * 15**2 / 4 + (20 + 10) / 2 * 20


def own(answer: dict, name: str) -> dict:
    """The section an app keeps and puts into a fabrication."""
    return section(name, "own", source="own", outline={"loops": answer["loops"], "origin": answer["origin"]})


# --- The outline of a sketch


def test_a_t_slot_from_its_sketch():
    part_id = new_part()
    answer = ok(from_sketch(part_id, t_slot(part_id, at=(100, 40))), 200)
    assert answer["area_mm2"] == pytest.approx(T_SLOT_AREA, rel=1e-9)
    assert answer["kg_m_steel"] == pytest.approx(T_SLOT_AREA * 7.85e-3, rel=1e-9)
    assert answer["centroid"] == pytest.approx([0, 0], abs=1e-9)
    # The sketch was drawn 100 along and 40 up: its own origin is now that far the other way from the middle of the section.
    assert answer["origin"] == pytest.approx([-100, -40])
    assert answer["anchors"]["origin"] == pytest.approx([-100, -40]) and answer["anchors"]["1"] == pytest.approx([-10, 10])
    assert len(answer["loops"]) == 2 and len(answer["loops"][0]) == len(T_SLOT) and len(answer["loops"][1]) == 2
    # Drawn again from what is kept, it is the same.
    again = ok(client.post("/document/sections/outline", json={"shape": "own", "dims": {}, "outline": {"loops": answer["loops"], "origin": answer["origin"]}}), 200)
    assert again["area_mm2"] == pytest.approx(answer["area_mm2"]) and again["anchors"]["origin"] == pytest.approx([-100, -40])


def test_a_lopsided_one():
    part_id = new_part()
    answer = ok(from_sketch(part_id, lopsided(part_id)), 200)
    assert answer["area_mm2"] == pytest.approx(LOPSIDED_AREA, rel=1e-9)
    assert answer["anchors"]["7"] == pytest.approx([-30, -25]) and answer["anchors"]["3"] == pytest.approx([30, 25])
    assert answer["origin"] == pytest.approx([-30, -25])
    assert sum(side["mid"] is not None for side in answer["loops"][0]) == 1


def test_construction_lines_and_a_stray_line_are_left_out():
    part_id = new_part()
    sketch = chain_sketch(part_id, [(0, 0), (30, 0), (30, 20), (0, 20)], closed=True)
    a, b = flat_point(sketch, 0, 0), flat_point(sketch, 30, 20)
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/lines", json={"start_point_id": a, "end_point_id": b, "construction": True}))
    chain(sketch, [(100, 0), (120, 0)])
    assert ok(from_sketch(part_id, sketch), 200)["area_mm2"] == pytest.approx(600)


FLAT = ResolvedPlane(origin=(0, 0, 0), x_axis=(1, 0, 0), y_axis=(0, 1, 0), normal=(0, 0, 1))


def _to_outline(points: np.ndarray, loop: list[dict]) -> np.ndarray:
    """How far each point is from the nearest side."""
    far = np.full(len(points), np.inf)
    for one in loop:
        side = section_shape.Seg(tuple(one["start"]), tuple(one["end"]), tuple(one["mid"]) if one["mid"] else None)
        dense = np.array([side.at(i / 4000)[0] for i in range(4001)])
        far = np.minimum(far, np.sqrt(((points[:, None, :] - dense[None, :, :]) ** 2).sum(axis=2)).min(axis=1))
    return far


def _spline_shape(part_id: str) -> tuple[dict, np.ndarray]:
    """A wavy top on a flat foot, and 400 points of the spline as the sketch has it."""
    sketch = new_sketch(part_id)
    left, right = flat_point(sketch, 0, 0), flat_point(sketch, 60, 0)
    made = spline(sketch, [left, (15, 14), (30, 6), (45, 12), right])
    low_left, low_right = flat_point(sketch, 0, -20), flat_point(sketch, 60, -20)
    for a, b in ((right, low_right), (low_right, low_left), (low_left, left)):
        flat_line(sketch, a, b)
    stored = get_sketch_or_404(sketch["sketch_id"])
    curve = stored.entities[made["id"]]
    samples = []
    for ids in curve.segments():
        p = np.array([(stored.points[i].x, stored.points[i].y) for i in ids])
        for t in np.linspace(0, 1, 100):
            samples.append((1 - t) ** 3 * p[0] + 3 * t * (1 - t) ** 2 * p[1] + 3 * t * t * (1 - t) * p[2] + t**3 * p[3])
    return sketch, np.array(samples)


def test_a_spline_is_followed_by_arcs_within_a_hundredth():
    part_id = new_part()
    sketch, samples = _spline_shape(part_id)
    answer = ok(from_sketch(part_id, sketch), 200)
    loop = answer["loops"][0]
    assert any(side["mid"] for side in loop) and len(loop) < 120
    # The middle of the box has gone to 0,0; the sketch's origin says by how much.
    moved = samples + np.array(answer["origin"])
    assert _to_outline(moved, loop).max() <= 0.0101
    # And the other way: no arc runs off from the curve.
    arcs = [section_shape.Seg(tuple(s["start"]), tuple(s["end"]), tuple(s["mid"])) for s in loop if s["mid"]]
    ours = np.array([side.at(i / 8)[0] for side in arcs for i in range(9)])
    assert np.sqrt(((ours[:, None, :] - moved[None, :, :]) ** 2).sum(axis=2)).min(axis=1).max() < 0.35  # to samples about 0.2 apart
    # The area is the exact one, to what a hundredth along the spline can be.
    stored = get_sketch_or_404(sketch["sketch_id"])
    exact = face_for_profile(stored, detect_profile(stored).profile, FLAT)
    found = GProp_GProps()
    brepgprop.SurfaceProperties(exact, found)
    assert answer["area_mm2"] == pytest.approx(abs(found.Mass()), abs=0.01 * 80)


def test_an_ellipse_and_a_hole():
    part_id = new_part()
    sketch = new_sketch(part_id)
    centre = flat_point(sketch, 0, 0)
    ok(client.post(f"/sketch/sketches/{sketch['sketch_id']}/ellipses", json={"center_point_id": centre, "major_radius": 30, "angle": math.radians(20), "minor_radius": 12}))
    circle(sketch, 5, 0, 4)
    answer = ok(from_sketch(part_id, sketch), 200)
    assert answer["area_mm2"] == pytest.approx(math.pi * (30 * 12 - 16), rel=2e-3)
    c, s = math.cos(math.radians(20)), math.sin(math.radians(20))
    on_it = np.array([(30 * math.cos(t) * c - 12 * math.sin(t) * s, 30 * math.cos(t) * s + 12 * math.sin(t) * c) for t in np.linspace(0, 2 * math.pi, 300)])
    assert _to_outline(on_it + np.array(answer["origin"]), answer["loops"][0]).max() <= 0.0101
    # A round hole stays a circle: two arcs of one.
    assert [bool(side["mid"]) for side in answer["loops"][1]] == [True, True]
    # An ellipse has no corner in it anywhere: the pieces run into each other.
    made = section_shape.outline("own", {}, {"loops": answer["loops"], "origin": answer["origin"]})
    assert made.is_convex


@pytest.mark.parametrize(
    "drawn, words",
    [
        ([[(0, 0), (10, 0), (10, 10)]], "no closed shape"),  # open
        ([[(0, 0), (10, 0), (10, 10), (0, 10), (0, 0)], [(20, 0), (30, 0), (30, 10), (20, 10), (20, 0)]], "several separate shapes"),
        ([[(0, 0), (20, 0), (20, 20), (0, 20), (0, 0)], [(8, 5), (24, 5), (24, 15), (8, 15), (8, 5)]], "cross or touch"),
        ([[(0, 0), (10, 10), (10, 0), (0, 14), (0, 0)]], "crosses itself"),
    ],
)
def test_what_is_no_section(drawn, words):
    part_id = new_part()
    sketch = new_sketch(part_id)
    for corners in drawn:
        closed = len(corners) > 2 and corners[0] == corners[-1]
        chain(sketch, corners[:-1] if closed else corners, closed=closed)
    assert words in refused(from_sketch(part_id, sketch))


def test_a_shape_in_a_hole_and_an_empty_sketch_and_no_sketch():
    part_id = new_part()
    sketch = new_sketch(part_id)
    for radius in (20, 10, 4):
        circle(sketch, 0, 0, radius)
    assert "inside it" in refused(from_sketch(part_id, sketch))
    assert "no closed shape" in refused(from_sketch(part_id, new_sketch(part_id)))
    assert from_sketch(part_id, {"id": "nothing"}).status_code == 404
    assert from_sketch("nothing", sketch).status_code == 404


def test_from_sketch_changes_nothing():
    part_id = new_part()
    sketch = t_slot(part_id)
    before = export_native(part_id)
    revision = lambda: client.get(f"/document/parts/{part_id}/mesh").headers["x-document-revision"]
    at = revision()
    ok(from_sketch(part_id, sketch), 200)
    assert export_native(part_id) == before and revision() == at
    assert "sections.own" in ok(client.get("/health"), 200)["api_features"]


def _rect_loop(x0, y0, x1, y1):
    corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
    return [{"start": list(a), "end": list(b), "mid": None} for a, b in zip(corners, corners[1:] + corners[:1])]


@pytest.mark.parametrize(
    "body, words",
    [
        ({"shape": "own", "dims": {}}, "outline"),
        ({"shape": "own", "dims": {"h": 3}, "outline": {"loops": [_rect_loop(0, 0, 1, 1)]}}, "no sizes"),
        ({"shape": "own", "dims": {}, "outline": {"loops": [_rect_loop(0, 0, 1, 1)[:3]]}}, "not closed"),
        ({"shape": "own", "dims": {}, "outline": {"loops": [_rect_loop(0, 0, 1, 1), _rect_loop(5, 5, 6, 6)]}}, "not inside"),
        ({"shape": "own", "dims": {}, "outline": {"loops": [_rect_loop(0, 0, 1, 1)] * 101}}, "too many"),
        ({"shape": "own", "dims": {}, "outline": {"loops": [_rect_loop(0, 0, 1, 1) * 251]}}, "too many"),
        ({"shape": "own", "dims": {}, "outline": {"loops": [_rect_loop(0, 0, 2e7, 1)]}}, "no outline"),
        ({"shape": "own", "dims": {}, "outline": {"loops": "x"}}, "no outline"),
    ],
)
def test_an_outline_that_is_sent(body, words):
    assert words in refused(client.post("/document/sections/outline", json=body))


# --- The plan of an AI


def plan(*entities: dict) -> list[dict]:
    return [{"local_id": "s", "kind": "sketch", "plane": "XY"}, *({"sketch_feature_id": "s", **one} for one in entities)]


def at(name: str, x: float, y: float) -> dict:
    return {"local_id": name, "kind": "sketch_point", "x": x, "y": y}


def plan_line(name: str, a: str, b: str) -> dict:
    return {"local_id": name, "kind": "sketch_line", "start_point_id": a, "end_point_id": b}


# As a provider might answer "a 30 x 20 bar with a 6 mm hole and a rounded corner".
RECORDED = plan(
    at("a", 0, 0),
    at("b", 30, 0),
    at("c", 30, 15),
    at("d", 25, 20),
    at("o", 25, 15),
    at("e", 0, 20),
    plan_line("ab", "a", "b"),
    plan_line("bc", "b", "c"),
    {"local_id": "cd", "kind": "sketch_arc", "center_point_id": "o", "start_point_id": "c", "end_point_id": "d"},
    plan_line("de", "d", "e"),
    plan_line("ea", "e", "a"),
    at("h", 10, 10),
    {"local_id": "hole", "kind": "sketch_circle", "center_point_id": "h", "radius": 3},
)


def from_plan(steps_of: list[dict]):
    return client.post("/document/sections/from-plan", json={"version": 1, "steps": steps_of})


def test_a_plan_of_one_sketch():
    held = len(_current_sketches())
    answer = ok(from_plan(RECORDED), 200)
    assert answer["area_mm2"] == pytest.approx(600 - 25 * ROOT - math.pi * 9, rel=1e-9)
    assert answer["origin"] == pytest.approx([-15, -10])
    assert len(answer["loops"]) == 2 and len(_current_sketches()) == held


@pytest.mark.parametrize(
    "steps_of, words",
    [
        (RECORDED + [{"local_id": "x", "kind": "delete_body", "body_ids": ["s"]}], "nothing else"),
        (RECORDED + [{"local_id": "t", "kind": "sketch", "plane": "XY"}], "one sketch"),
        (RECORDED[1:], "one sketch"),
        (plan(at("a", 0, 0), plan_line("ab", "a", "nowhere")), "Step ab:"),
        (plan(at("a", 0, 0), at("b", 9, 0), plan_line("ab", "a", "b")), "no closed shape"),
    ],
)
def test_a_plan_that_is_no_section(steps_of, words):
    assert words in refused(from_plan(steps_of))


# --- Frames of them

# A level frame 1000 x 600, round one way.
RECTANGLE = ({"a": (0, 0, 0), "b": (1000, 0, 0), "c": (1000, 0, 600), "d": (0, 0, 600)}, {"ab": "ab", "bc": "bc", "cd": "cd", "da": "da"})


def rectangle(part_id: str, used: dict) -> tuple[dict, dict]:
    sketch = new_sketch_3d(part_id, *steps(*RECTANGLE))
    return sketch, framed(part_id, whole(sketch), sections=(used,))


def shapes(part_id: str, frame: dict) -> dict:
    made = {body_id: shape for body_id, shape in bodies(part_id).items() if body_id.startswith(frame["id"])}
    assert set(made) == {m["body_id"] for m in frame["members"]}
    return made


def sound(part_id: str, frame: dict) -> dict:
    made = shapes(part_id, frame)
    for shape in made.values():
        assert solids(shape) == 1 and BRepCheck_Analyzer(shape).IsValid()
    ids = list(made)
    for i, one in enumerate(ids):
        for other in ids[i + 1 :]:
            assert overlap(made[one], made[other]) < 1, (one, other)
    return made


@pytest.mark.parametrize("drawn, area", [(t_slot, T_SLOT_AREA), (lopsided, LOPSIDED_AREA)], ids=["t-slot", "lopsided"])
def test_mitres_and_the_cut_list(drawn, area):
    part_id = new_part()
    used = own(ok(from_sketch(part_id, drawn(part_id)), 200), "Mine")
    _, frame = rectangle(part_id, used)
    assert frame["warnings"] == []
    assert [(j["kind"], len(j["ends"])) for j in frame["joints"]] == [("mitre", 2)] * 4
    for member in frame["members"]:
        assert member["section"] == "s1" and [end["cut"] for end in member["ends"]] == ["mitre", "mitre"]
        assert [end["angle_deg"] for end in member["ends"]] == pytest.approx([45, 45])
    made = sound(part_id, frame)
    total = sum(exact_volume(shape) for shape in made.values())
    if drawn is t_slot:  # its centroid is on the line, so a mitre takes off as much as it adds
        assert total == pytest.approx(area * 3200, rel=1e-6)
    listed = cut_list(part_id)
    assert [(i["quantity"], i["section"]) for i in listed["items"]] == [(2, "Mine"), (2, "Mine")]
    assert [round(i["length_mm"]) for i in listed["items"]] == sorted((round(i["length_mm"]) for i in listed["items"]), reverse=True)
    assert listed["totals"]["mass_kg"] == pytest.approx(total * 7.85e-6, rel=1e-5)
    assert listed["bars"] and listed["not_counted"] == []


@pytest.mark.parametrize("drawn", [t_slot, lopsided], ids=["t-slot", "lopsided"])
def test_a_cope(drawn):
    """A branch cut to the shape of the rail it lands on."""
    part_id = new_part()
    used = own(ok(from_sketch(part_id, drawn(part_id)), 200), "Mine")
    tee = ({"a": (0, 0, 0), "b": (1000, 0, 0), "m": (500, 0, 0), "t": (500, 0, 400)}, {"ab": "ab", "mt": "mt"})
    sketch = new_sketch_3d(part_id, *steps(*tee))
    chosen = [{"ends": [f"{mid(sketch, 'mt')}:a", f"{mid(sketch, 'ab')}:on"], "kind": "cope", "order": None, "radius": None, "gap": None}]
    frame = framed(part_id, whole(sketch), sections=(used,), joints=chosen)
    assert frame["warnings"] == []
    assert [(j["kind"], j["chosen"]) for j in frame["joints"]] == [("cope", True)]
    branch = members(frame)[mid(sketch, "mt")]
    assert branch["ends"][0]["cut"] == "cope" and branch["length_mm"] < 400
    sound(part_id, frame)
    assert len(cut_list(part_id)["items"]) == 2


def test_where_the_line_runs_in_an_own_section():
    part_id = new_part()
    answer = ok(from_sketch(part_id, lopsided(part_id)), 200)
    sketch = new_sketch_3d(part_id, *steps({"a": (0, 0, 0), "b": (1000, 0, 0)}, {"ab": "ab"}))
    name = mid(sketch, "ab")
    frame = framed(part_id, whole(sketch), sections=(own(answer, "Mine"),), members={name: {"anchor": "origin"}})
    assert frame["state"]["members"][name]["anchor"] == "origin"
    # The origin of its sketch is the bottom left of the lopsided shape: the piece is above the line and, looking along x, to one side of it.
    _, y0, z0, _, y1, z1 = box(next(iter(shapes(part_id, frame).values())))
    assert (y0, y1) == pytest.approx((0, 50), abs=1e-6)
    assert (z0, z1) == pytest.approx((0, 60), abs=1e-6) or (z0, z1) == pytest.approx((-60, 0), abs=1e-6)


def test_the_frame_keeps_its_section_and_is_saved_with_it():
    part_id = new_part()
    sketch_of_section = t_slot(part_id)
    used = own(ok(from_sketch(part_id, sketch_of_section), 200), "Mine")
    _, frame = rectangle(part_id, used)
    # The sketch it was drawn from is nothing to the frame: the section is a copy, and deleting the sketch takes nothing with it.
    gone = ok(client.delete(f"/document/parts/{part_id}/features/{sketch_of_section['id']}/cascade"), 200)
    assert gone["deleted_feature_ids"] == [sketch_of_section["id"]]
    assert got(part_id, frame) == frame
    saved = json.loads(json.dumps(export_native(part_id)))
    import_native(saved)
    assert got(part_id, frame) == frame
    assert frame["state"]["sections"][0]["section"]["outline"] == used["outline"]
