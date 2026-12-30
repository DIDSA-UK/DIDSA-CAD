"""The shape of Text, measured: every bundled font's letters against the areas their designers drew, and the solids made from them.

`test_stage19_text.py` checks that Text works; its "non-empty mesh" passed for years while letters lost corners, holes and whole strokes
(volumes were wrong by up to half). These tests compare numbers instead."""

import math

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.main import app
from app.sketch.models import Plane, Sketch
from app.sketch.profile import Profile, ProfileStatus, _classify_nesting, detect_profile, with_islands, with_outlined_islands
from app.sketch.text_fonts import FONT_ALLOWLIST
from app.sketch.text_geometry import text_to_polygons, text_to_shape
from tests.conftest import TEST_API_KEY

client = TestClient(app, headers={"X-API-Key": TEST_API_KEY})

PRINTABLE = [chr(code) for code in range(33, 127)]

# Total area of the characters above at size 1, from each font file as upstream ships it: every outline filled as a screen fills it
# (non-zero winding, overlaps counted once), worked out with fontTools and skia-pathops, not with OCCT.
TRUE_AREA = {
    "Open Sans": 9.6935,
    "Roboto": 10.4580,
    "Lato": 10.0662,
    "Fira Sans": 10.2212,
    "Barlow": 8.1090,
    "PT Sans": 9.0603,
    "IBM Plex Serif": 9.3521,
    "IBM Plex Mono": 9.7289,
    "Space Mono": 10.3071,
    "Rajdhani": 5.4663,
    "Barlow Condensed": 7.4157,
    "Aldrich": 13.0812,
    "Michroma": 14.6218,
    "Audiowide": 16.5366,
    "Arvo": 12.3577,
    "Zilla Slab": 8.6255,
    "Bebas Neue": 11.3763,
    "Bungee": 26.7769,
    "Abril Fatface": 14.4100,
    "Marcellus": 8.4228,
}


def _exact_area(shape) -> float:
    properties = GProp_GProps()
    brepgprop.SurfaceProperties(shape, properties)
    return abs(properties.Mass())


def _polygon_area(points) -> float:
    return abs(sum(x1 * y2 - x2 * y1 for (x1, y1), (x2, y2) in zip(points, points[1:] + points[:1]))) / 2


def _outline_area(content: str, font: str, size: float) -> float:
    return sum(
        _polygon_area(outer) - sum(_polygon_area(hole) for hole in holes)
        for outer, holes in text_to_polygons(content, font, size)
    )


def test_every_font_has_a_measured_area():
    assert TRUE_AREA.keys() == FONT_ALLOWLIST.keys()


@pytest.mark.parametrize("font", FONT_ALLOWLIST)
def test_every_character_has_the_area_its_font_drew(font):
    """Fails for a font file whose outlines overlap or touch (see `app.sketch.text_fonts`), and if outlines become one Edge with corners again."""
    size = 100.0
    total = 0.0
    for character in PRINTABLE:
        shape = text_to_shape(character, font, size)
        exact = _exact_area(shape)
        total += exact
        assert _outline_area(character, font, size) == pytest.approx(exact, rel=0.02), character
        assert BRepCheck_Analyzer(shape).IsValid(), character  # an outline that touches itself cannot be cut or raised
    assert total / size**2 == pytest.approx(TRUE_AREA[font], rel=0.001)


def test_the_preview_outline_keeps_every_corner():
    [(outer, holes)] = text_to_polygons("I", "Open Sans", 10.0)
    assert holes == []
    assert len(outer) == 4


@pytest.mark.parametrize("size", [0.5, 10.0, 500.0])
def test_the_preview_outline_is_smooth_at_any_size(size):
    assert _outline_area("o", "Open Sans", size) == pytest.approx(_exact_area(text_to_shape("o", "Open Sans", size)), rel=0.01)


# --- Nesting ------------------------------------------------------------------


def _sketch_with_text(content: str, font: str = "Open Sans", *, in_a_rectangle: bool = False) -> Sketch:
    sketch = Sketch(id="s", plane=Plane.XY)
    if in_a_rectangle:
        corners = [sketch.add_point(x, y).id for x, y in ((-5, -6), (80, -6), (80, 16), (-5, 16))]
        for a, b in zip(corners, corners[1:] + corners[:1]):
            sketch.add_line(a, b)
    sketch.add_text(content, font, 10.0, sketch.add_point(0.0, 0.0).id)
    return sketch


@pytest.mark.parametrize(
    "content, font, islands",
    [
        ("©", "Open Sans", [0]),  # the ring, and the c in it
        ("®", "Open Sans", [1]),  # the ring, and an R with its own hole
        ("0", "IBM Plex Mono", [0]),  # a zero with a dot in it
    ],
)
def test_a_glyph_with_something_in_its_middle_keeps_it(content, font, islands):
    result = detect_profile(_sketch_with_text(content, font))

    assert result.status == ProfileStatus.CLOSED_LOOP
    assert len(result.profile.inner_loops) == 1
    assert [len(island.inner_loops) for island in result.profile.islands] == islands


def test_the_middles_of_letters_cut_in_a_rectangle_come_with_the_rectangle():
    result = detect_profile(_sketch_with_text("boI", in_a_rectangle=True))

    assert result.status == ProfileStatus.CLOSED_LOOP  # one shape: nothing to choose between
    assert len(result.profile.inner_loops) == 3
    assert [island.text_hole_index for island in result.profile.islands] == [0, 0]
    assert result.profile in with_islands([result.profile]) and len(with_islands([result.profile])) == 3


def test_a_circle_drawn_in_the_middle_of_a_letter_is_a_shape_of_its_own():
    sketch = _sketch_with_text("O")
    center = sketch.add_point(4.0, 3.6)
    circle = sketch.add_circle(center.id, sketch.add_point(5.0, 3.6).id)

    result = detect_profile(sketch)

    assert result.status == ProfileStatus.MULTIPLE_LOOPS
    assert [circle.id] in [loop.line_ids for loop in result.loops]


def _bar_and_text(content: str, y: float) -> Sketch:
    sketch = Sketch(id="s", plane=Plane.XY)
    corners = [sketch.add_point(x, y_).id for x, y_ in ((-5, 0), (80, 0), (80, 20), (-5, 20))]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        sketch.add_line(a, b)
    sketch.add_text(content, "Open Sans", 10.0, sketch.add_point(0.0, y).id)
    return sketch


@pytest.mark.parametrize("content", ["HI", "I", "MAL", "o"])
def test_letters_over_the_edge_of_a_plate_are_refused(content):
    assert detect_profile(_bar_and_text(content, -1.0)).status == ProfileStatus.OVERLAPPING_LOOPS


def test_a_letter_that_runs_into_its_neighbour_is_not_a_hole_in_it():
    def glyph(index: int, x0: float, y0: float, x1: float, y1: float) -> Profile:
        corners = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        return Profile(sketch_id="s", point_ids=[], line_ids=["t"], text_vertices=corners, text_contour_index=index)

    result = _classify_nesting(Sketch(id="s", plane=Plane.XY), [glyph(0, 0, 0, 10, 10), glyph(1, 8, 2, 14, 8)])

    assert result.status == ProfileStatus.MULTIPLE_LOOPS
    assert [loop.inner_loops for loop in result.loops] == [[], []]


@pytest.mark.parametrize("font", FONT_ALLOWLIST)
def test_underscores_in_a_row_are_not_refused(font):
    """In some fonts they overlap, and which of two equal ones is the larger is a matter of rounding."""
    for x in (0.0, 0.1, 3.7, 12.3):
        sketch = Sketch(id="s", plane=Plane.XY)
        sketch.add_text("A____B", font, 10.0, sketch.add_point(x, x / 3).id, rotation_degrees=7.0)
        assert detect_profile(sketch).status == ProfileStatus.MULTIPLE_LOOPS


def test_letters_beside_a_plate_are_not_refused():
    assert detect_profile(_bar_and_text("HI", -9.0)).status == ProfileStatus.MULTIPLE_LOOPS


def test_a_disc_in_the_opening_of_a_c_is_not_an_overlap():
    sketch = _sketch_with_text("C")
    [(outline, _)] = text_to_polygons("C", "Open Sans", 10.0)
    x, y = sum(p[0] for p in outline) / len(outline), sum(p[1] for p in outline) / len(outline)
    sketch.add_circle(sketch.add_point(x + 0.8, y).id, sketch.add_point(x + 2.8, y).id)

    assert detect_profile(sketch).status == ProfileStatus.MULTIPLE_LOOPS


@pytest.mark.parametrize("font", FONT_ALLOWLIST)
def test_no_font_draws_a_character_that_is_refused(font):
    refused = [c for c in PRINTABLE if detect_profile(_sketch_with_text(c, font)).status not in (ProfileStatus.CLOSED_LOOP, ProfileStatus.MULTIPLE_LOOPS)]

    assert refused == []


# --- Solids -------------------------------------------------------------------


def _post(url: str, json: dict, status: int = 201) -> dict:
    response = client.post(url, json=json)
    assert response.status_code == status, response.text
    return response.json()


def _sketch_feature(part_id: str) -> dict:
    return _post(f"/document/parts/{part_id}/features/sketch", {"plane": "XY"})


def _rectangle(sketch_id: str) -> None:
    corners = [_post(f"/sketch/sketches/{sketch_id}/points", {"x": x, "y": y})["id"] for x, y in ((-5, -6), (80, -6), (80, 16), (-5, 16))]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _post(f"/sketch/sketches/{sketch_id}/lines", {"start_point_id": a, "end_point_id": b})


def _text(sketch_id: str, content: str, font: str) -> None:
    anchor = _post(f"/sketch/sketches/{sketch_id}/points", {"x": 0, "y": 0})
    _post(f"/sketch/sketches/{sketch_id}/texts", {"content": content, "anchor_point_id": anchor["id"], "font": font, "size": 10, "rotation_degrees": 5})


def _extrude(part_id: str, sketch: dict, kind: str, start: float, end: float, targets: list[str]) -> None:
    body = {"sketch_feature_id": sketch["id"], "extrude_type": kind, "start_distance": start, "end_distance": end, "target_body_ids": targets}
    _post(f"/document/parts/{part_id}/extrude-features", body)


def _volume(part_id: str) -> float:
    response = client.get(f"/document/parts/{part_id}/mass-properties")
    assert response.status_code == 200, response.text
    return math.fsum(response.json()["body_volumes"].values())


WORDS = [("Open Sans", "I7HR ©"), ("Roboto", "RAab 8"), ("Lato", "BALL 8"), ("Rajdhani", "3*4"), ("IBM Plex Mono", "M10")]
PLATE_AREA = 85.0 * 22.0


@pytest.mark.parametrize("font, content", WORDS)
@pytest.mark.parametrize("kind", ["alone", "raised", "engraved", "in the same sketch as a rectangle"])
def test_text_solids_have_the_right_volume(font, content, kind):
    letters = _exact_area(text_to_shape(content, font, 10.0))
    part_id = _post("/document/parts", {"name": "Label"})["id"]
    targets: list[str] = []
    if kind in ("raised", "engraved"):
        plate = _sketch_feature(part_id)
        _rectangle(plate["sketch_id"])
        _extrude(part_id, plate, "boss", 0, 3, [])
        targets = [body["body_id"] for body in client.get(f"/document/parts/{part_id}/mesh").json()]
    sketch = _sketch_feature(part_id)
    if kind == "in the same sketch as a rectangle":
        _rectangle(sketch["sketch_id"])
    _text(sketch["sketch_id"], content, font)

    if kind == "engraved":
        _extrude(part_id, sketch, "cut", 1, 3, targets)
        expected = PLATE_AREA * 3 - letters * 2
    elif kind == "raised":
        _extrude(part_id, sketch, "boss", 3, 4, targets)
        expected = PLATE_AREA * 3 + letters
    else:
        _extrude(part_id, sketch, "boss", 0, 2, [])
        expected = letters * 2 if kind == "alone" else (PLATE_AREA - letters) * 2

    # Within a thousandth of the LETTERS, not of the plate, which would hide a missing one.
    assert _volume(part_id) == pytest.approx(expected, abs=letters * 0.001)


def _plate_with_text(content: str = "Bo") -> tuple[str, dict, str]:
    part_id = _post("/document/parts", {"name": "Label"})["id"]
    sketch = _sketch_feature(part_id)
    _rectangle(sketch["sketch_id"])
    _text(sketch["sketch_id"], content, "Open Sans")
    line_id = client.get(f"/sketch/sketches/{sketch['sketch_id']}/lines").json()[-1]["id"]  # the first two are its axes
    return part_id, sketch, line_id


def _letters_area(content: str = "Bo") -> float:
    return _exact_area(text_to_shape(content, "Open Sans", 10.0))


def test_picking_the_plate_keeps_the_middles_of_its_letters():
    part_id, sketch, line_id = _plate_with_text()
    ref = {"sketch_id": sketch["sketch_id"], "entity_type": "line", "entity_id": line_id}
    body = {"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0, "end_distance": 2, "target_body_ids": [], "profile_refs": [ref]}
    _post(f"/document/parts/{part_id}/extrude-features", body)

    assert _volume(part_id) == pytest.approx((PLATE_AREA - _letters_area()) * 2, abs=_letters_area() * 0.001)


def test_the_app_is_told_of_the_middles_inside_their_plate():
    _part_id, sketch, _line_id = _plate_with_text()
    answer = client.get(f"/sketch/sketches/{sketch['sketch_id']}/profile").json()

    assert answer["status"] == "closed_loop"
    assert len(answer["profile"]["islands"]) == 3  # two in the B, one in the o
    assert all(island["text_vertices"] for island in answer["profile"]["islands"])


def test_a_plate_with_letters_is_one_shape_to_a_draft():
    """The kernel cannot taper most letters. What matters here is that it is not refused for having several shapes."""
    part_id, sketch, _line_id = _plate_with_text()
    body = {"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0, "end_distance": 2, "target_body_ids": [], "draft_angle": 5}
    response = client.post(f"/document/parts/{part_id}/extrude-features", json=body)

    assert "single profile" not in response.text


@pytest.mark.parametrize("content, pieces", [("©", 2), ("0", 1), ("o", 1)])
def test_a_tool_that_follows_outlines_keeps_the_c_in_its_ring(content, pieces):
    result = detect_profile(_sketch_with_text(content))

    assert len(with_outlined_islands([result.profile])) == pieces


def test_a_surface_along_the_outline_has_no_walls_round_the_middles_of_letters():
    part_id, sketch, _line_id = _plate_with_text()
    _post(f"/document/parts/{part_id}/surface-features", {"sketch_feature_id": sketch["id"], "start_distance": 0, "end_distance": 2})
    [mesh] = client.get(f"/document/parts/{part_id}/mesh").json()

    xs = {round(x, 3) for x, *_ in mesh["mesh"]["vertices"]}
    assert xs == {-5.0, 80.0}
