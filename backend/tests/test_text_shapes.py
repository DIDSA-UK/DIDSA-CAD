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
from app.sketch.profile import ProfileStatus, detect_profile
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


def _holes(result) -> list[int]:
    return [len(loop.inner_loops) for loop in result.loops]


@pytest.mark.parametrize(
    "content, font, holes",
    [
        ("©", "Open Sans", [1, 0]),  # the ring, and the c in it
        ("®", "Open Sans", [1, 1]),  # the ring, and an R with its own hole
        ("0", "IBM Plex Mono", [1, 0]),  # a zero with a dot in it
    ],
)
def test_a_glyph_with_something_in_its_middle_keeps_it(content, font, holes):
    result = detect_profile(_sketch_with_text(content, font))

    assert result.status == ProfileStatus.MULTIPLE_LOOPS
    assert _holes(result) == holes


def test_the_middles_of_letters_cut_in_a_rectangle_are_kept():
    result = detect_profile(_sketch_with_text("boI", in_a_rectangle=True))

    assert result.status == ProfileStatus.MULTIPLE_LOOPS
    assert _holes(result) == [3, 0, 0]  # the rectangle with three letters out of it, and the middles of the b and the o
    assert all(island.text_hole_index == 0 for island in result.loops[1:])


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
