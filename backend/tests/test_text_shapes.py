"""The shape of Text, measured: every bundled font's letters against the areas their designers drew, and the solids made from them.

`test_stage19_text.py` checks that Text works; its "non-empty mesh" passed for years while letters lost corners, holes and whole strokes
(volumes were wrong by up to half). These tests compare numbers instead."""

import math
from pathlib import Path

import pytest
import uharfbuzz as hb
from fastapi.testclient import TestClient
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.document.extrude import compute_part_bodies
from app.document.store import get_part_or_404
from app.main import app
from app.sketch import text_fonts
from app.sketch.models import Plane, Sketch
from app.sketch.profile import Profile, ProfileStatus, _classify_nesting, detect_profile, with_islands, with_outlined_islands
from app.sketch.text_fonts import FONT_ALLOWLIST, SYMBOL_FONT_FILE
from app.sketch.text_geometry import text_to_polygons, text_to_shape
from app.sketch.text_layout import TextStyle, lay_out
from tests.conftest import TEST_API_KEY
from tests.wrap_helpers import SketchMaker, bodies, new_part, post, volume

client = TestClient(app, headers={"X-API-Key": TEST_API_KEY})

FONTS_DIR = Path(text_fonts.__file__).parent / "fonts"
PRINTABLE = [chr(code) for code in range(33, 127)]

CUTS = [(name, bold, italic) for name, family in FONT_ALLOWLIST.items() for bold in (False, True) for italic in (False, True) if family.file(bold, italic)]

# Total area of the characters above in each font file, for an em of 1: every outline filled as a screen fills it (non-zero winding,
# overlaps counted once), worked out with fontTools and skia-pathops, not with OCCT (`tools/text_fonts/check_font.py`).
TRUE_AREA = {
    "OpenSans-Regular.ttf": 9.6935,
    "OpenSans-Bold.ttf": 16.1330,
    "OpenSans-Italic.ttf": 9.4013,
    "OpenSans-BoldItalic.ttf": 15.6311,
    "Roboto-Regular.ttf": 10.4580,
    "Roboto-Bold.ttf": 15.0670,
    "Roboto-Italic.ttf": 10.1730,
    "Roboto-BoldItalic.ttf": 14.6537,
    "Lato-Regular.ttf": 10.0662,
    "Lato-Bold.ttf": 13.5909,
    "Lato-Italic.ttf": 9.6119,
    "Lato-BoldItalic.ttf": 12.9817,
    "FiraSans-Regular.ttf": 10.2212,
    "FiraSans-Bold.ttf": 16.4930,
    "FiraSans-Italic.ttf": 10.1711,
    "FiraSans-BoldItalic.ttf": 16.2936,
    "Barlow-Regular.ttf": 8.1090,
    "Barlow-Bold.ttf": 15.1160,
    "Barlow-Italic.ttf": 7.8651,
    "Barlow-BoldItalic.ttf": 14.6721,
    "PTSans-Regular.ttf": 9.0603,
    "PTSans-Bold.ttf": 14.0114,
    "PTSans-Italic.ttf": 8.6439,
    "PTSans-BoldItalic.ttf": 13.3710,
    "IBMPlexSerif-Regular.ttf": 9.3521,
    "IBMPlexSerif-Bold.ttf": 15.5100,
    "IBMPlexSerif-Italic.ttf": 8.7311,
    "IBMPlexSerif-BoldItalic.ttf": 14.2731,
    "IBMPlexMono-Regular.ttf": 9.7289,
    "IBMPlexMono-Bold.ttf": 16.0799,
    "IBMPlexMono-Italic.ttf": 9.6378,
    "IBMPlexMono-BoldItalic.ttf": 16.0335,
    "SpaceMono-Regular.ttf": 10.3071,
    "SpaceMono-Bold.ttf": 15.5546,
    "SpaceMono-Italic.ttf": 10.4083,
    "SpaceMono-BoldItalic.ttf": 15.6799,
    "Rajdhani-Regular.ttf": 5.4663,
    "Rajdhani-Bold.ttf": 12.4887,
    "BarlowCondensed-Regular.ttf": 7.4157,
    "BarlowCondensed-Bold.ttf": 13.8432,
    "BarlowCondensed-Italic.ttf": 7.1934,
    "BarlowCondensed-BoldItalic.ttf": 13.4334,
    "Aldrich-Regular.ttf": 13.0812,
    "Michroma-Regular.ttf": 14.6218,
    "Audiowide-Regular.ttf": 16.5366,
    "Arvo-Regular.ttf": 12.3577,
    "Arvo-Bold.ttf": 19.6034,
    "Arvo-Italic.ttf": 12.7837,
    "Arvo-BoldItalic.ttf": 20.4603,
    "ZillaSlab-Regular.ttf": 8.6255,
    "ZillaSlab-Bold.ttf": 14.4942,
    "ZillaSlab-Italic.ttf": 8.2445,
    "ZillaSlab-BoldItalic.ttf": 13.8867,
    "BebasNeue-Regular.ttf": 11.3763,
    "Bungee-Regular.ttf": 26.7769,
    "AbrilFatface-Regular.ttf": 14.4100,
    "Marcellus-Regular.ttf": 8.4228,
}


def _style(content: str, font: str = "Open Sans", size: float = 10.0, **fields) -> TextStyle:
    return TextStyle(content, font, size, **fields)


def _exact_area(shape) -> float:
    properties = GProp_GProps()
    brepgprop.SurfaceProperties(shape, properties)
    return abs(properties.Mass())


def _polygon_area(points) -> float:
    return abs(sum(x1 * y2 - x2 * y1 for (x1, y1), (x2, y2) in zip(points, points[1:] + points[:1]))) / 2


def _outline_area(style: TextStyle) -> float:
    return sum(
        _polygon_area(outer) - sum(_polygon_area(hole) for hole in holes)
        for outer, holes in text_to_polygons(style)
    )


def _is_valid(shape) -> bool:
    return BRepCheck_Analyzer(shape).IsValid()


def test_every_font_has_a_measured_area():
    assert TRUE_AREA.keys() == {FONT_ALLOWLIST[font].file(bold, italic) for font, bold, italic in CUTS}
    assert TRUE_AREA.keys() | {SYMBOL_FONT_FILE} == {path.name for path in FONTS_DIR.glob("*.ttf")}


@pytest.mark.parametrize("font, bold, italic", CUTS)
def test_every_character_has_the_area_its_font_drew(font, bold, italic):
    """Fails for a font file whose outlines touch themselves (see `app.sketch.text_fonts`), and if outlines become one Edge with corners again."""
    size = 100.0
    total = 0.0
    for character in PRINTABLE:
        style = _style(character, font, size, bold=bold, italic=italic)
        shape = text_to_shape(style)
        exact = _exact_area(shape)
        total += exact
        assert _outline_area(style) == pytest.approx(exact, rel=0.02), character
        assert _is_valid(shape), character  # an outline that touches itself cannot be cut or raised
    file = FONT_ALLOWLIST[font].file(bold, italic)
    reader = hb.Font(hb.Face(hb.Blob.from_file_path(str(FONTS_DIR / file))))
    em = size * reader.face.upem / reader.get_metric_position(hb.OTMetricsTag.CAP_HEIGHT)
    assert total / em**2 == pytest.approx(TRUE_AREA[file], rel=0.001)


@pytest.mark.parametrize(
    "character, font, bold, italic, pieces, holes",
    [
        ("0", "Fira Sans", False, True, 1, 1),  # both its outlines run the other way round to every other letter's
        ("ď", "Fira Sans", True, False, 2, 1),  # its caron does
        ("n", "Arvo", True, True, 1, 0),  # a line of one unit in it doubles back
        ("Å", "Arvo", True, False, 1, 2),  # the ring runs into the A
        ("®", "Open Sans", False, False, 2, 2),
    ],
)
def test_letters_with_a_slip_in_their_font_are_whole(character, font, bold, italic, pieces, holes):
    style = _style(character, font, bold=bold, italic=italic)

    contours = text_to_polygons(style)
    assert (len(contours), sum(len(own) for _, own in contours)) == (pieces, holes)
    assert _is_valid(text_to_shape(style))


def test_the_preview_outline_keeps_every_corner():
    [(outer, holes)] = text_to_polygons(_style("I"))
    assert holes == []
    assert len(outer) == 4


@pytest.mark.parametrize("size", [0.5, 10.0, 500.0])
def test_the_preview_outline_is_smooth_at_any_size(size):
    assert _outline_area(_style("o", size=size)) == pytest.approx(_exact_area(text_to_shape(_style("o", size=size))), rel=0.01)


# --- Letters that overlap -----------------------------------------------------

OVERLAPPING = [("&g", "Marcellus", 0), ("boo", "Open Sans", -40)]


def _raster_area(style: TextStyle, steps: int = 400) -> float:
    """The area the letters cover, overlaps counted once, without OCCT joining anything: along lines across each letter's own outlines."""
    letters = [text_to_polygons(_style(character, style.font)) for character in style.content]
    starts, x = [], 0.0
    for before, character in enumerate(style.content):
        width = lay_out(_style(style.content[: before + 1], style.font, letter_spacing=style.letter_spacing)).box[1][0]
        alone = lay_out(_style(character, style.font)).box[1][0]
        starts.append(width - alone)
    low = min(y for letter in letters for outer, _ in letter for _, y in outer)
    high = max(y for letter in letters for outer, _ in letter for _, y in outer)
    covered = 0.0
    for step in range(steps):
        y = low + (step + 0.5) * (high - low) / steps
        spans = []
        for start, letter in zip(starts, letters):
            crossings = sorted(
                start + x0 + (y - y0) * (x1 - x0) / (y1 - y0)
                for outer, holes in letter
                for ring in (outer, *holes)
                for (x0, y0), (x1, y1) in zip(ring, ring[1:] + ring[:1])
                if (y0 > y) != (y1 > y)
            )
            spans += zip(crossings[::2], crossings[1::2])
        reached = -math.inf
        for a, b in sorted(spans):
            covered += max(0.0, b - max(a, reached))
            reached = max(reached, b)
    return covered * (high - low) / steps


@pytest.mark.parametrize("content, font, letter_spacing", OVERLAPPING)
def test_letters_that_overlap_are_joined(content, font, letter_spacing):
    style = _style(content, font, letter_spacing=letter_spacing)
    apart = sum(_exact_area(text_to_shape(_style(character, font))) for character in content)
    shape = text_to_shape(style)

    assert len(text_to_polygons(style)) == 1
    assert _is_valid(shape)
    assert _exact_area(shape) < apart * 0.999
    assert _exact_area(shape) == pytest.approx(_raster_area(style), rel=0.005)
    assert _outline_area(style) == pytest.approx(_exact_area(shape), rel=0.01)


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
    [(outline, _)] = text_to_polygons(_style("C"))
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


def _text(sketch_id: str, content: str, font: str, **fields) -> None:
    anchor = _post(f"/sketch/sketches/{sketch_id}/points", {"x": 0, "y": 0})
    _post(f"/sketch/sketches/{sketch_id}/texts", {"content": content, "anchor_point_id": anchor["id"], "font": font, "size": 10, "rotation_degrees": 5, **fields})


def _extrude(part_id: str, sketch: dict, kind: str, start: float, end: float, targets: list[str]) -> None:
    body = {"sketch_feature_id": sketch["id"], "extrude_type": kind, "start_distance": start, "end_distance": end, "target_body_ids": targets}
    _post(f"/document/parts/{part_id}/extrude-features", body)


def _volume(part_id: str) -> float:
    response = client.get(f"/document/parts/{part_id}/mass-properties")
    assert response.status_code == 200, response.text
    return math.fsum(response.json()["body_volumes"].values())


WORDS = [
    ("Open Sans", "I7HR ©", {}),
    ("Roboto", "RAab 8", {}),
    ("Lato", "BALL 8", {}),
    ("Rajdhani", "3*4", {}),
    ("IBM Plex Mono", "M10", {}),
    ("Marcellus", "&g", {}),  # these two overlap
    ("Open Sans", "boo", {"letter_spacing": -40}),
    ("Fira Sans", "Ra 0", {"bold": True, "italic": True, "mirrored": True, "align": "right"}),
]
PLATE_AREA = 85.0 * 22.0


@pytest.mark.parametrize("font, content, fields", WORDS)
@pytest.mark.parametrize("kind", ["alone", "raised", "engraved", "in the same sketch as a rectangle"])
def test_text_solids_have_the_right_volume(font, content, fields, kind):
    letters = _exact_area(text_to_shape(_style(content, font, **fields)))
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
    _text(sketch["sketch_id"], content, font, **fields)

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
    assert all(_is_valid(body) for body in compute_part_bodies(get_part_or_404(part_id)).values())


def _plate_with_text(content: str = "Bo") -> tuple[str, dict, str]:
    part_id = _post("/document/parts", {"name": "Label"})["id"]
    sketch = _sketch_feature(part_id)
    _rectangle(sketch["sketch_id"])
    _text(sketch["sketch_id"], content, "Open Sans")
    line_id = client.get(f"/sketch/sketches/{sketch['sketch_id']}/lines").json()[-1]["id"]  # the first two are its axes
    return part_id, sketch, line_id


def _letters_area(content: str = "Bo") -> float:
    return _exact_area(text_to_shape(_style(content)))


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


# --- A text moved into a shape that is picked with it ------------------------------------------------------------------------------------------


@pytest.mark.parametrize("word", ["HI", "boo"])
def test_a_text_moved_onto_a_plate_picked_with_it_is_built_as_part_of_the_plate(word):
    """The Extrude failed: the text was no longer an outline of its own."""
    part = new_part()
    sketch = SketchMaker(part, "XY")
    plate = sketch.rectangle(0, 0, 60, 30)[0]
    anchor = sketch.point(100, 10)
    text = post(f"{sketch.url}/texts", {"content": word, "size": 10, "anchor_point_id": anchor})["id"]
    sketch_id = sketch.url.rsplit("/", 1)[1]
    refs = [{"sketch_id": sketch_id, "entity_type": kind, "entity_id": entity} for kind, entity in (("line", plate), ("text", text))]
    body = {"sketch_feature_id": sketch.id, "extrude_type": "boss", "start_distance": 0, "end_distance": 2, "target_body_ids": []}
    url = f"/document/parts/{part}/extrude-features"
    feature = post(url, {**body, "profile_refs": refs})["id"]
    beside = sum(map(volume, bodies(part).values()))

    assert client.patch(f"{sketch.url}/points/{anchor}", json={"x": 10, "y": 10}).status_code == 200
    letters = beside - 60 * 30 * 2
    assert sum(map(volume, bodies(part).values())) == pytest.approx(60 * 30 * 2 - letters, rel=1e-6)
    assert client.patch(f"{url}/{feature}", json={"end_distance": 3}).status_code == 200

    alone = client.post(url, json={**body, "profile_refs": refs[1:]})
    assert alone.status_code == 422 and alone.json()["detail"]["type"] == "invalid_profile_ref"  # the plate was not picked


def test_a_text_moved_over_two_plates_needs_both_picked():
    """With one of them the letters on the other would be missing, and nothing would say so."""
    part = new_part()
    sketch = SketchMaker(part, "XY")
    left, right = (sketch.rectangle(x, 0, x + 20, 20)[0] for x in (0, 21))
    text = post(f"{sketch.url}/texts", {"content": "I    I", "size": 10, "anchor_point_id": sketch.point(14, 5)})["id"]
    sketch_id = sketch.url.rsplit("/", 1)[1]

    def tried(*lines: str):
        refs = [{"sketch_id": sketch_id, "entity_type": "line", "entity_id": line} for line in lines]
        refs.append({"sketch_id": sketch_id, "entity_type": "text", "entity_id": text})
        body = {"sketch_feature_id": sketch.id, "extrude_type": "boss", "start_distance": 0, "end_distance": 2, "target_body_ids": []}
        return client.post(f"/document/parts/{part}/extrude-features", json={**body, "profile_refs": refs})

    refused = tried(left)
    assert refused.status_code == 422 and refused.json()["detail"]["type"] == "invalid_profile_ref", refused.text
    assert tried(left, right).status_code == 201
    made = sorted(map(volume, bodies(part).values()))
    assert len(made) == 2 and made[0] == pytest.approx(made[1], rel=1e-6) and made[0] < 800
