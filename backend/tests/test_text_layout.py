"""Where a sketch Text's letters go (`app.sketch.text_layout`), and its routes. What shape they are: `test_text_shapes.py`."""

import math

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.main import app
from app.sketch.text_fonts import FONT_ALLOWLIST
from app.sketch.text_geometry import text_to_polygons, text_to_shape
from app.sketch.text_layout import TextStyle, lay_out
from tests.conftest import TEST_API_KEY

client = TestClient(app, headers={"X-API-Key": TEST_API_KEY})

SIZE = 10.0
CUTS = [(name, bold, italic) for name, family in FONT_ALLOWLIST.items() for bold in (False, True) for italic in (False, True) if family.file(bold, italic)]


def _style(content: str, font: str = "Open Sans", size: float = SIZE, **fields) -> TextStyle:
    return TextStyle(content, font, size, **fields)


def _bounds(style: TextStyle) -> tuple[float, float, float, float]:
    points = [point for outer, _ in text_to_polygons(style) for point in outer]
    return min(x for x, _ in points), min(y for _, y in points), max(x for x, _ in points), max(y for _, y in points)


def _sides(style: TextStyle) -> tuple[float, float, float, float]:
    """The box as left, bottom, right, top. Fails if it is not in the promised order."""
    bottom_left, bottom_right, top_right, top_left = lay_out(style).box
    assert (bottom_left[1], top_left[1], bottom_left[0], bottom_right[0]) == (bottom_right[1], top_right[1], top_left[0], top_right[0])
    return *bottom_left, *top_right


def _width(style: TextStyle) -> float:
    left, _, right, _ = _sides(style)
    return right - left


def _area(style: TextStyle) -> float:
    properties = GProp_GProps()
    brepgprop.SurfaceProperties(text_to_shape(style), properties)
    return abs(properties.Mass())


# --- Layout -------------------------------------------------------------------


@pytest.mark.parametrize("font, bold, italic", CUTS)
def test_a_capital_h_is_as_high_as_the_size(font, bold, italic):
    _, bottom, _, top = _bounds(_style("H", font, bold=bold, italic=italic))

    assert (bottom, top) == (pytest.approx(0, abs=0.01), pytest.approx(SIZE, rel=0.003))


def test_letters_are_kerned():
    assert _width(_style("AV", "Lato")) < _width(_style("A", "Lato")) + _width(_style("V", "Lato")) - 0.3


def test_a_line_break_starts_a_line_under_the_first():
    one, two = _style("H"), _style("H\nH")
    _, bottom, _, top = _bounds(two)
    line_height = -_sides(two)[1]

    assert len(text_to_polygons(two)) == 2
    assert top == pytest.approx(SIZE)
    assert bottom == pytest.approx(-line_height)
    assert 1.2 * SIZE < line_height < 2.5 * SIZE
    assert _sides(_style("H\nH", line_spacing=2))[1] == pytest.approx(-2 * line_height)
    assert _sides(_style("H\n\nH"))[1] == pytest.approx(-2 * line_height)
    assert _width(one) == _width(two)


@pytest.mark.parametrize("align, share", [("left", 0), ("center", 0.5), ("right", 1)])
def test_align_puts_the_anchor_at_that_end_and_lines_the_lines_up(align, share):
    style = _style("I\nWWW", align=align)
    left, _, right, _ = _sides(style)
    assert right - left == pytest.approx(_width(_style("WWW")))
    assert left == pytest.approx(-share * (right - left))

    alone_left, _, alone_right, _ = _bounds(_style("I"))
    [first] = [outer for outer, _ in text_to_polygons(style) if max(y for _, y in outer) > 1]
    assert min(x for x, _ in first) == pytest.approx(alone_left - share * _width(_style("I")))
    assert max(x for x, _ in first) == pytest.approx(alone_right - share * _width(_style("I")))


def test_vertical_align_says_where_the_anchor_is_up_the_box():
    height = SIZE - _sides(_style("H\nH"))[1]

    def bottom_and_top(vertical_align: str) -> tuple[float, float]:
        style = _style("H\nH", vertical_align=vertical_align)
        _, bottom, _, top = _bounds(style)
        assert (bottom, top) == pytest.approx((_sides(style)[1], _sides(style)[3]))  # the letters go with their box
        return bottom, top

    assert bottom_and_top("baseline") == pytest.approx((SIZE - height, SIZE))
    assert bottom_and_top("top") == pytest.approx((-height, 0), abs=1e-9)
    assert bottom_and_top("middle") == pytest.approx((-height / 2, height / 2))
    assert bottom_and_top("bottom") == pytest.approx((0, height), abs=1e-9)


@pytest.mark.parametrize("content, gaps", [("H", 0), ("HI", 1), ("office", 5), ("H⌀1", 2), ("e\u0301a", 1)])
def test_letter_spacing_adds_a_gap_between_letters_and_none_after_the_last(content, gaps):
    assert _width(_style(content, letter_spacing=50)) == pytest.approx(_width(_style(content)) + gaps * SIZE / 2)


def test_the_box_holds_letters_set_closer_than_they_are_wide():
    style = _style("iiii", letter_spacing=-50, align="right")

    assert _width(style) > 0
    assert _sides(style)[2] == 0


def test_mirrored_text_is_reversed_about_its_anchor():
    plain, mirrored = _style("F"), _style("F", mirrored=True)
    left, bottom, right, top = _bounds(plain)

    assert _bounds(mirrored) == pytest.approx((-right, bottom, -left, top))
    assert _area(mirrored) == pytest.approx(_area(plain))
    [(outer, _)] = text_to_polygons(mirrored)
    assert max(x for x, y in outer if y < 0.01) == pytest.approx(-left)  # it stands on its stem, now on the right
    assert min(x for x, y in outer if y < 0.01) > -left - (right - left) / 2


@pytest.mark.parametrize("align", ["left", "center", "right"])
def test_align_means_the_same_in_mirrored_text(align):
    plain, mirrored = lay_out(_style("Bo\ni", align=align)), lay_out(_style("Bo\ni", align=align, mirrored=True))

    assert mirrored.box == pytest.approx([(-x, y) for x, y in plain.box])
    assert _area(_style("Bo\ni", align=align, mirrored=True)) == pytest.approx(_area(_style("Bo\ni")))


@pytest.mark.parametrize("font, bold, italic", CUTS)
def test_every_font_draws_an_engineering_label(font, bold, italic):
    style = _style("M8 ⌀10 ±0.1°", font, bold=bold, italic=italic)

    assert lay_out(style).missing == ()
    assert len(lay_out(style).letters) == 10


def test_a_symbol_is_the_same_size_in_every_font():
    """It is scaled by the capitals of the font it comes from, not by the chosen font's."""
    expected = _bounds(_style("⌀"))

    assert 0.5 * SIZE < expected[3] - expected[1] < 1.2 * SIZE
    for font in FONT_ALLOWLIST:
        assert _bounds(_style("⌀", font)) == pytest.approx(expected)


def test_a_letter_a_font_has_under_its_other_code_is_drawn():
    assert lay_out(_style("10 \u03a9 \u03bcm", "PT Sans")).missing == ()  # it has the ohm and micro signs, not the Greek letters
    assert lay_out(_style("e\u0301")).letters == lay_out(_style("\u00e9")).letters


def test_a_character_no_font_has_is_named_and_left_out():
    layout = lay_out(_style("A日本日B"))

    assert layout.missing == ("日", "本")
    assert layout.letters == lay_out(_style("AB")).letters


def test_spaces_and_marks_that_draw_nothing_are_not_missing():
    assert lay_out(_style("1\u202f000\u00a0mm\u200d\ufe0f\u2009x", "Michroma")).missing == ()


def _as_set(content: str) -> list:
    """The letters from left to right, each as its outlines moved to start at 0: the same for the same letter, wherever it is."""
    moved = []
    for letter in lay_out(_style(content)).letters:
        points = [point for outline in letter for segment in outline for point in segment]
        start = min(x for x, _ in points)
        moved.append((start, [(round(x - start, 6), round(y, 6)) for x, y in points]))
    assert moved == sorted(moved, key=lambda letter: letter[0])
    return [points for _, points in moved]


@pytest.mark.parametrize(
    "content, left_to_right",
    [
        ("אב", "ב|א"),
        ("אב 10", "1|0|ב|א"),  # the line reads right to left, its number does not
        ("א M8 ב", "ב|M|8|א"),
        ("אב!", "!|ב|א"),
        ("א (ב)", "(|ב|)|א"),
        ("א ±1.5", "±|1|.|5|א"),
        ("א ⌀5", "5|⌀|א"),
        ("M8 אב", "M|8|ב|א"),
        ("(א) 10", "1|0|(|א|)"),
        ("a (b) 10%", "a|(|b|)|1|0|%"),
    ],
)
def test_hebrew_and_numbers_each_read_their_own_way(content, left_to_right):
    expected = [_as_set(character)[0] for character in left_to_right.split("|")]

    assert _as_set(content) == expected


@pytest.mark.parametrize("size", [0.001, 100_000])
def test_the_smallest_and_largest_text_have_the_right_shape(size):
    assert _area(_style("B&g8", "Lato", size)) / size**2 == pytest.approx(_area(_style("B&g8", "Lato")) / SIZE**2, rel=0.001)


# --- Routes -------------------------------------------------------------------


def _post(url: str, json: dict, status: int = 201) -> dict:
    response = client.post(url, json=json)
    assert response.status_code == status, response.text
    return response.json()


def _sketch() -> tuple[str, str]:
    """The address of a new sketch's texts, and the id of a point to put one at."""
    sketch_id = _post("/sketch/sketches", {"plane": "XY"})["id"]
    return f"/sketch/sketches/{sketch_id}/texts", _post(f"/sketch/sketches/{sketch_id}/points", {"x": 3, "y": 4})["id"]


EVERY_FIELD = {
    "content": "Bo\ng1",
    "font": "Lato",
    "size": 6.0,
    "rotation_degrees": 90.0,
    "construction": True,
    "bold": True,
    "italic": True,
    "align": "right",
    "vertical_align": "middle",
    "letter_spacing": 12.5,
    "line_spacing": 1.5,
    "mirrored": True,
}


def test_the_font_list():
    response = client.get("/sketch/text-fonts")

    assert response.status_code == 200
    fonts = response.json()
    assert [font["name"] for font in fonts] == list(FONT_ALLOWLIST)
    assert fonts[0] == {"name": "Open Sans", "group": "simple", "bold": True, "italic": True}
    assert {font["name"]: (font["bold"], font["italic"]) for font in fonts}["Rajdhani"] == (True, False)
    assert {font["group"] for font in fonts} == {"simple", "technical", "decorative"}


def test_every_field_is_kept_and_can_be_changed():
    url, point = _sketch()
    created = _post(url, {**EVERY_FIELD, "anchor_point_id": point})
    assert created.items() >= EVERY_FIELD.items()
    plain = _post(url, {"content": "A", "anchor_point_id": point})
    assert plain.items() >= {"bold": False, "italic": False, "align": "left", "vertical_align": "baseline"}.items()
    assert plain.items() >= {"letter_spacing": 0, "line_spacing": 1, "mirrored": False}.items()

    changed = client.patch(f"{url}/{plain['id']}", json=EVERY_FIELD).json()

    assert changed.items() >= EVERY_FIELD.items()
    assert client.get(f"{url}/{plain['id']}").json() == changed
    assert client.patch(f"{url}/{plain['id']}", json={"bold": False}).json() == {**changed, "bold": False}


@pytest.mark.parametrize(
    "field, value",
    [
        ("content", ""),
        ("content", " \n "),
        ("content", "a\tb"),
        ("content", "a\r\nb"),
        ("content", "a" * 501),
        ("font", "Comic Sans"),
        ("size", 0),
        ("size", 0.0009),
        ("size", 100_001),
        ("align", "justify"),
        ("vertical_align", "up"),
        ("letter_spacing", -51),
        ("letter_spacing", 501),
        ("line_spacing", 0.4),
        ("line_spacing", 5.1),
    ],
)
def test_values_outside_their_limits_are_refused(field, value):
    url, point = _sketch()
    body = {"content": "A", "anchor_point_id": point}
    text = _post(url, body)

    _post(url, {**body, field: value}, status=422)
    _post(f"{url}/preview", {**body, field: value}, status=422)
    assert client.patch(f"{url}/{text['id']}", json={field: value}).status_code == 422
    assert client.get(url).json() == [text]


def test_a_character_no_font_has_is_refused_with_its_name():
    url, point = _sketch()
    body = {"content": "A日", "anchor_point_id": point}
    detail = {"type": "text_unsupported_characters", "characters": ["日"], "message": "This font has no 日."}
    text = _post(url, {**body, "content": "A"})

    assert _post(url, body, status=422)["detail"] == detail
    assert _post(f"{url}/preview", body, status=422)["detail"] == detail
    response = client.patch(f"{url}/{text['id']}", json={"content": "A日"})
    assert (response.status_code, response.json()["detail"]) == (422, detail)
    assert client.get(url).json() == [text]


def test_a_cut_the_font_does_not_have_is_refused():
    url, point = _sketch()
    body = {"content": "A", "anchor_point_id": point}

    assert _post(url, {**body, "font": "Bungee", "bold": True}, status=422)["detail"] == "Bungee has no bold"
    _post(url, {**body, "font": "Rajdhani", "bold": True, "italic": True}, status=422)
    text = _post(url, {**body, "font": "Rajdhani", "bold": True})
    assert client.patch(f"{url}/{text['id']}", json={"italic": True}).status_code == 422
    assert client.patch(f"{url}/{text['id']}", json={"font": "Bungee"}).status_code == 422
    assert client.patch(f"{url}/{text['id']}", json={"font": "Bungee", "bold": False}).status_code == 200


def test_the_preview_of_an_unsaved_text_is_the_saved_ones():
    url, point = _sketch()
    body = {**EVERY_FIELD, "anchor_point_id": point}

    before = _post(f"{url}/preview", body, status=200)
    assert client.get(url).json() == []
    text = _post(url, body)

    assert client.get(f"{url}/{text['id']}/preview").json() == before
    _post(f"{url}/preview", {**body, "anchor_point_id": "none"}, status=404)


def test_the_box_is_placed_and_turned_with_the_text():
    url, point = _sketch()
    body = {"content": "HI", "anchor_point_id": point, "rotation_degrees": 90}
    width = _width(_style("HI"))

    box = _post(f"{url}/preview", body, status=200)["box"]

    for corner, expected in zip(box, [(3, 4), (3, 4 + width), (3 - SIZE, 4 + width), (3 - SIZE, 4)], strict=True):
        assert corner == pytest.approx(expected)


# --- Save and open ------------------------------------------------------------


def _part_with_text(fields: dict) -> tuple[str, str, dict]:
    """A part with a Text raised 2 mm: its id, the address of the sketch's texts, and the Text."""
    part_id = _post("/document/parts", {"name": "Label"})["id"]
    feature = _post(f"/document/parts/{part_id}/features/sketch", {"plane": "XY"})
    sketch = f"/sketch/sketches/{feature['sketch_id']}"
    point = _post(f"{sketch}/points", {"x": 3, "y": 4})["id"]
    text = _post(f"{sketch}/texts", {**fields, "anchor_point_id": point})
    body = {"sketch_feature_id": feature["id"], "extrude_type": "boss", "start_distance": 0, "end_distance": 2, "target_body_ids": []}
    _post(f"/document/parts/{part_id}/extrude-features", body)
    return part_id, f"{sketch}/texts", text


def _volume(part_id: str) -> float:
    response = client.get(f"/document/parts/{part_id}/mass-properties")
    assert response.status_code == 200, response.text
    return math.fsum(response.json()["body_volumes"].values())


def test_every_field_survives_save_and_open():
    fields = {**EVERY_FIELD, "construction": False}
    part_id, texts, text = _part_with_text(fields)
    volume, preview = _volume(part_id), client.get(f"{texts}/{text['id']}/preview").json()
    saved = client.get("/document/export/native", params={"part_id": part_id}).json()

    assert client.patch(f"{texts}/{text['id']}", json={"content": "x", "mirrored": False, "bold": False}).status_code == 200
    _post("/document/import/native", saved, status=200)

    assert client.get(f"{texts}/{text['id']}").json() == text
    assert text.items() >= fields.items()
    assert client.get(f"{texts}/{text['id']}/preview").json() == preview
    assert _volume(part_id) == pytest.approx(volume)


def test_a_saved_text_with_a_character_no_font_has_opens_and_draws_the_rest():
    part_id, texts, text = _part_with_text({"content": "AB"})
    volume = _volume(part_id)
    saved = client.get("/document/export/native", params={"part_id": part_id}).json()
    [entity] = [entity for sketch in saved["sketches"] for entity in sketch["entities"] if entity["type"] == "text"]
    entity["content"] = "A日B"

    _post("/document/import/native", saved, status=200)

    assert client.get(f"{texts}/{text['id']}").json()["content"] == "A日B"
    assert _volume(part_id) == pytest.approx(volume)
    assert client.patch(f"{texts}/{text['id']}", json={"size": 20}).status_code == 200  # still editable
    assert client.patch(f"{texts}/{text['id']}", json={"font": "Lato"}).status_code == 422

    # Deleted, and brought back by an undo, which sends its number.
    kept = client.get(f"{texts}/{text['id']}").json()
    anchor = _post(texts.replace("/texts", "/points"), {"x": 3, "y": 4})["id"]
    assert client.delete(f"{texts}/{text['id']}").status_code == 200
    again = _post(texts, {"content": kept["content"], "anchor_point_id": anchor, "number": kept["number"]})
    assert (again["content"], again["number"]) == ("A日B", kept["number"])
