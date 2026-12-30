"""Text that follows a curve: the path itself, where the letters stand on it, and the solids and files made of them."""

import math

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.GProp import GProp_GProps

from app.main import app
from app.sketch.models import Plane, Sketch, TextEntity
from app.sketch.text_geometry import text_to_shape
from app.sketch.text_layout import TextStyle, lay_out
from app.sketch.text_path import path_of, place_on_path, placed_text
from tests.conftest import TEST_API_KEY
from tests.wrap_helpers import SketchMaker, bodies, is_valid, new_part, post, round_face, shaft, volume, wrap

client = TestClient(app, headers={"X-API-Key": TEST_API_KEY})

WORD = "HEAD 80"


def _new_sketch() -> Sketch:
    return Sketch(id="s", plane=Plane.XY)


def _circle(sketch: Sketch, radius: float = 50.0) -> str:
    return sketch.add_circle(sketch.add_point(0, 0).id, radius=radius).id


def _text(sketch: Sketch, at: tuple[float, float], path: list[str], content: str = WORD, **fields) -> TextEntity:
    return sketch.add_text(content, "Open Sans", 6.0, sketch.add_point(*at).id, path_entity_ids=path, **fields)


def _straight(text: TextEntity) -> TextStyle:
    return TextStyle(content=text.content, font=text.font, size=text.size, letter_spacing=text.letter_spacing)


def _stands(sketch: Sketch, text: TextEntity) -> list[tuple[tuple[float, float], float, float]]:
    """For each letter that draws something: where the middle of its foot is in the sketch, which way it runs (radians), and its width. Found
    by laying the outline of the straight text over that of the placed one, so it also shows that no letter changed shape."""
    placed, plain = placed_text(sketch, text), _straight(text)
    found = []
    ends = [lay_out(TextStyle(**{**plain.__dict__, "content": text.content[:i]})).box[1][0] if text.content[:i].strip() else 0.0 for i in range(len(text.content) + 1)]
    gap = text.letter_spacing / 100 * text.size
    drawn = [i for i, character in enumerate(text.content) if character != " "]
    for i, was, now in zip(drawn, lay_out(plain).letters, lay_out(placed.style).letters, strict=True):
        a, b = [p for o in was for s in o for p in s], [p for o in now for s in o for p in s]
        far = max(range(len(a)), key=lambda j: math.dist(a[0], a[j]))
        turn = math.atan2(b[far][1] - b[0][1], b[far][0] - b[0][0]) - math.atan2(a[far][1] - a[0][1], a[far][0] - a[0][0])

        def moved(x: float, y: float) -> tuple[float, float]:
            x, y = x - a[0][0], y - a[0][1]
            return b[0][0] + x * math.cos(turn) - y * math.sin(turn), b[0][1] + x * math.sin(turn) + y * math.cos(turn)

        assert all(math.dist(moved(*p), q) < 1e-9 for p, q in zip(a, b, strict=True))
        left, right = ends[i] + (gap if i else 0.0), ends[i + 1]
        x, y = moved((left + right) / 2, 0.0)
        found.append(((x + placed.x, y + placed.y), turn, right - left))
    return found


def _area(style: TextStyle) -> float:
    props = GProp_GProps()
    brepgprop.SurfaceProperties(text_to_shape(style), props)
    return abs(props.Mass())


def _off(angle: float, wanted: float) -> float:
    return abs(math.remainder(angle - wanted, math.tau))


# --- On a circle ---------------------------------------------------------------


@pytest.mark.parametrize("path_reversed", [False, True])
@pytest.mark.parametrize("letter_spacing", [0.0, 40.0])
def test_letters_stand_square_to_a_circle_at_their_middle(path_reversed, letter_spacing):
    sketch = _new_sketch()
    foot = -50 if path_reversed else 50
    text = _text(sketch, (0, foot), [_circle(sketch)], align="center", path_reversed=path_reversed, letter_spacing=letter_spacing)

    stands = _stands(sketch, text)

    for (x, y), turn, _ in stands:
        assert math.hypot(x, y) == pytest.approx(50, abs=1e-6)
        outwards = math.atan2(y, x)
        assert _off(turn + math.pi / 2, outwards + (math.pi if path_reversed else 0)) < 1e-9
        assert abs(turn) < 1  # the right way up: over the top, and reversed round the foot
    # Left to right, and the middle of the text at the anchor.
    assert [x for (x, _), _, _ in stands] == sorted(x for (x, _), _, _ in stands)
    first, last = stands[0], stands[-1]
    ends = [math.atan2(x, abs(y)) * 50 + side * width / 2 for side, ((x, y), _, width) in ((-1, first), (1, last))]
    assert sum(ends) == pytest.approx(0, abs=1e-6)
    assert ends[1] - ends[0] == pytest.approx(lay_out(_straight(text)).box[1][0], abs=1e-6)


def test_the_letters_keep_their_area():
    sketch = _new_sketch()
    text = _text(sketch, (0, 50), [_circle(sketch)], "Hamburg 28 ©")
    assert _area(placed_text(sketch, text).style) == pytest.approx(_area(_straight(text)), rel=1e-4)


@pytest.mark.parametrize("vertical_align, radius", [("baseline", 50), ("middle", 47), ("top", 44)])
def test_vertical_align_moves_the_text_across_the_curve(vertical_align, radius):
    sketch = _new_sketch()
    text = _text(sketch, (0, 50), [_circle(sketch)], vertical_align=vertical_align)
    for (x, y), _, _ in _stands(sketch, text):
        assert math.hypot(x, y) == pytest.approx(radius, abs=1e-6)


@pytest.mark.parametrize("align", ["left", "center", "right"])
def test_spread_round_a_circle_leaves_equal_gaps(align):
    sketch = _new_sketch()
    text = _text(sketch, (0, 50), [_circle(sketch)], "HEADHEAD", align=align, path_spread=True)

    stands = _stands(sketch, text)

    around = [-math.atan2(y, x) * 50 for (x, y), _, _ in stands]
    gaps = []
    for i, (at, (_, _, width)) in enumerate(zip(around, stands)):
        j = (i + 1) % len(stands)
        gaps.append((around[j] - at) % (100 * math.pi) - (width + stands[j][2]) / 2)
    assert gaps == pytest.approx([gaps[0]] * 8, abs=1e-6)
    assert sum(gaps) + sum(width for _, _, width in stands) == pytest.approx(100 * math.pi)
    top = -math.pi / 2 * 50
    if align == "left":
        assert around[0] - stands[0][2] / 2 == pytest.approx(top, abs=1e-6)
    if align == "right":
        assert around[-1] + stands[-1][2] / 2 == pytest.approx(top, abs=1e-6)


def test_letters_that_touch_on_the_inside_of_a_tight_curve_are_joined():
    sketch = _new_sketch()
    text = _text(sketch, (0, 6), [_circle(sketch, 6)], "HHHHH", align="center", path_reversed=True)
    style = placed_text(sketch, text).style
    faces = text_to_shape(style).NbChildren()
    assert faces < 5
    assert _area(style) < _area(_straight(text))


# --- Along other curves --------------------------------------------------------


def _wave(sketch: Sketch, *corners: tuple[float, float]) -> str:
    return sketch.add_spline([sketch.add_point(*at).id for at in corners]).id


def test_a_line_an_arc_and_a_spline_joined():
    sketch = _new_sketch()
    a, b, c, d = (sketch.add_point(*at).id for at in ((0, 0), (40, 0), (60, 20), (90, 60)))
    line = sketch.add_line(b, a).id  # drawn the other way
    arc = sketch.add_arc(sketch.add_point(40, 20).id, b, c).id
    spline = sketch.add_spline([c, sketch.add_point(70, 45).id, d]).id
    text = _text(sketch, (0, 0), [line, arc, spline], "HEAD OF THE ROAD 80")

    path = path_of(sketch, text)

    assert not path.closed
    assert path.at(40)[:2] == pytest.approx((40, 0))
    assert path.at(40 + 5 * math.pi)[:2] == pytest.approx((40 + 20 * math.sin(math.pi / 4), 20 - 20 * math.cos(math.pi / 4)))
    assert path.at(path.length)[:2] == pytest.approx((90, 60))
    at = 0.0
    for i, ((x, y), turn, width) in enumerate(_stands(sketch, text)):
        along = path.nearest(x, y)
        assert math.dist(path.at(along)[:2], (x, y)) < 1e-3
        assert _off(turn, path.at(along)[2]) < 1e-4
        assert along > at or i == 0
        at = along


def _measured_by_steps(path, steps: int = 400_000) -> float:
    """The length of the path's one curve, by summing small steps along it."""
    [curve] = path.curves
    points = [curve.point(i / steps) for i in range(steps + 1)]
    return math.fsum(math.dist(p, q) for p, q in zip(points, points[1:]))


@pytest.mark.parametrize("kind", ["ellipse", "flat ellipse", "ellipse arc", "spline", "spline with a sharp turn"])
def test_lengths_along_ellipses_and_splines_are_exact(kind):
    sketch = _new_sketch()
    center = sketch.add_point(0, 0).id
    if kind == "spline":
        curve = _wave(sketch, (0, 0), (50, 30))
    elif kind == "spline with a sharp turn":
        curve = _wave(sketch, (0, 0), (50, 0))
        for point_id, at in zip(sketch.entities[curve].control_point_ids, ((60, 40), (-10, 40.5))):
            sketch.points[point_id].x, sketch.points[point_id].y = at
    elif kind == "ellipse arc":
        curve = sketch.add_ellipse_arc(center, sketch.add_point(36, 17).id, 15.0, 0.3, 2.9).id
    else:
        curve = sketch.add_ellipse(center, major_radius=40.0, angle=0.4, minor_radius=0.01 if kind == "flat ellipse" else 15.0).id
    text = _text(sketch, (1, 1), [curve])

    path = path_of(sketch, text)

    assert path.closed == (kind in ("ellipse", "flat ellipse"))
    assert path.length == pytest.approx(_measured_by_steps(path), abs=1e-5)
    for share in (0.0, 0.13, 0.5, 0.77):
        distance = share * path.length
        x, y, _ = path.at(distance)
        if kind != "flat ellipse":  # whose two sides are as near as each other
            assert path.nearest(x, y) == pytest.approx(distance, abs=1e-3)


def test_a_text_longer_than_an_open_curve_goes_straight_on():
    sketch = _new_sketch()
    arc = sketch.add_arc(sketch.add_point(0, 0).id, sketch.add_point(10, 0).id, sketch.add_point(0, 10).id).id
    text = _text(sketch, (0, 10), [arc], "HEAD OF THE ROAD")  # clockwise from the top to (10, 0), then down
    past = [((x, y), turn) for (x, y), turn, _ in _stands(sketch, text) if y < -1e-9]
    assert len(past) > 3
    for (x, _), turn in past:
        assert x == pytest.approx(10, abs=1e-6)
        assert _off(turn, -math.pi / 2) < 1e-9


def test_one_letter_and_all_of_them_spread_over_an_open_curve():
    sketch = _new_sketch()
    line = sketch.add_line(sketch.add_point(0, 0).id, sketch.add_point(100, 0).id).id
    [((x, _), _, _)] = _stands(sketch, _text(sketch, (0, 0), [line], "H", path_spread=True))
    assert x == pytest.approx(50)
    stands = _stands(sketch, _text(sketch, (30, 9), [line], "HHH", path_spread=True))
    width = stands[0][2]
    assert [x for (x, _), _, _ in stands] == pytest.approx([width / 2, 50, 100 - width / 2])


def test_the_text_follows_a_changed_curve_and_is_straight_without_it():
    sketch = _new_sketch()
    circle = _circle(sketch)
    text = _text(sketch, (0, 50), [circle], rotation_degrees=30)
    before = placed_text(sketch, text)
    radius_point = sketch.points[sketch.entities[circle].radius_point_id]
    radius_point.x, radius_point.y = 0.0, 80.0

    assert {round(math.hypot(x, y), 6) for (x, y), _, _ in _stands(sketch, text)} == {80}
    assert placed_text(sketch, text).style != before.style

    sketch.delete_circle(circle)
    placed = placed_text(sketch, text)
    assert (placed.style, placed.rotation_degrees) == (text.style(), 30)
    assert lay_out(placed.style).box is not None


def test_two_halves_of_a_circle_are_a_closed_path():
    sketch = _new_sketch()
    center, a, b = (sketch.add_point(*at).id for at in ((0, 0), (-50, 0), (50, 0)))
    arcs = [sketch.add_arc(center, b, a).id, sketch.add_arc(center, a, b).id]
    path = path_of(sketch, _text(sketch, (0, 50), arcs))
    assert path.closed
    assert path.length == pytest.approx(100 * math.pi)
    assert path.at(path.length + 1)[:2] == pytest.approx(path.at(1)[:2])


def test_where_on_its_path_a_text_is():
    sketch = _new_sketch()
    a, b, c = (sketch.add_point(*at).id for at in ((0, 0), (40, 0), (40, 30)))
    lines = [sketch.add_line(a, b).id, sketch.add_line(b, c).id]
    assert place_on_path(sketch, _text(sketch, (45, 12), lines)) == (lines[1], pytest.approx(40), pytest.approx(12))
    assert place_on_path(sketch, _text(sketch, (45, 12), [])) is None
    # From the centre of a circle, the place where the text is the right way up.
    circle = _circle(sketch)
    assert place_on_path(sketch, _text(sketch, (0, 0), [circle])) == (circle, pytest.approx(0, abs=1e-9), pytest.approx(50))
    assert place_on_path(sketch, _text(sketch, (0, 0), [circle], path_reversed=True))[2] == pytest.approx(-50)


def test_a_path_keeps_the_helper_it_follows():
    sketch = _new_sketch()
    circle = _circle(sketch)
    sketch.reference_ids.add(circle)
    text = _text(sketch, (0, 50), [circle])
    sketch.prune_unused_reference_helpers()
    assert circle in sketch.entities
    sketch.delete_text(text.id)
    sketch.prune_unused_reference_helpers()
    assert circle not in sketch.entities


def test_an_axis_of_the_part_goes_both_ways():
    sketch = _new_sketch()
    axis = sketch.add_line(sketch.add_point(0, 0).id, sketch.add_point(10, 0).id, construction=True)
    sketch.world_axis_lines["x"] = axis.id
    [((x, y), _, width)] = _stands(sketch, _text(sketch, (-200, 5), [axis.id], "H"))
    assert (x - width / 2, y) == pytest.approx((-200, 0), abs=1e-6)


# --- Routes --------------------------------------------------------------------


def _post(url: str, json: dict, status: int = 201) -> dict:
    response = client.post(url, json=json)
    assert response.status_code == status, response.text
    return response.json()


def _part() -> tuple[str, dict, str]:
    """A part with an empty sketch: its id, the sketch feature, and the sketch's address."""
    part_id = _post("/document/parts", {"name": "Badge"})["id"]
    feature = _post(f"/document/parts/{part_id}/features/sketch", {"plane": "XY"})
    return part_id, feature, f"/sketch/sketches/{feature['sketch_id']}"


def _point(url: str, x: float, y: float) -> str:
    return _post(f"{url}/points", {"x": x, "y": y})["id"]


def _badge(url: str, *, construction: bool = True, **fields) -> tuple[dict, dict]:
    circle = _post(f"{url}/circles", {"center_point_id": _point(url, 0, 0), "radius": 50, "construction": construction})
    body = {"content": WORD, "size": 6, "anchor_point_id": _point(url, 0, 50), "path_entity_ids": [circle["id"]], **fields}
    return circle, _post(f"{url}/texts", body)


def _volume(part_id: str) -> float:
    response = client.get(f"/document/parts/{part_id}/mass-properties")
    assert response.status_code == 200, response.text
    return math.fsum(response.json()["body_volumes"].values())


def _extrude(part_id: str, feature: dict, kind: str, start: float, end: float, targets: list[str]) -> dict:
    body = {"sketch_feature_id": feature["id"], "extrude_type": kind, "start_distance": start, "end_distance": end, "target_body_ids": targets}
    return _post(f"/document/parts/{part_id}/extrude-features", body)


def test_the_fields_and_the_preview():
    _, _, url = _part()
    circle, text = _badge(url, path_reversed=True, path_spread=True)
    follows = {"path_entity_ids": [circle["id"]], "path_reversed": True, "path_spread": True}
    assert text.items() >= follows.items()
    preview = client.get(f"{url}/texts/{text['id']}/preview").json()
    assert preview["box"] is None
    assert preview["path_place"] == {"entity_id": circle["id"], "x": pytest.approx(0, abs=1e-9), "y": pytest.approx(50)}
    assert all(math.hypot(x, y) < 50.2 for contour in preview["contours"] for x, y in contour["outer"])  # on the inside
    unsaved = {"content": WORD, "size": 6, "anchor_point_id": text["anchor_point_id"], **follows}
    assert _post(f"{url}/texts/preview", unsaved, status=200) == preview

    response = client.patch(f"{url}/texts/{text['id']}", json={"path_entity_ids": [], "path_reversed": False, "path_spread": False})
    assert response.json().items() >= {"path_entity_ids": [], "path_reversed": False, "path_spread": False}.items()
    assert client.get(f"{url}/texts/{text['id']}/preview").json()["box"] is not None


def test_what_cannot_be_followed_is_refused():
    _, _, url = _part()
    circle, text = _badge(url)
    points = [_point(url, x, y) for x, y in ((0, 0), (10, 0), (10, 10), (20, 20), (30, 20))]
    joined, on, apart = (_post(f"{url}/lines", {"start_point_id": points[a], "end_point_id": points[b]})["id"] for a, b in ((0, 1), (1, 2), (3, 4)))
    plain = {"content": "A", "anchor_point_id": points[0]}

    for path in ([joined, apart], [joined, joined], [joined, circle["id"]], [text["id"]], ["gone"], [points[0]]):
        for response in (
            client.post(f"{url}/texts", json={**plain, "path_entity_ids": path}),
            client.post(f"{url}/texts/preview", json={**plain, "path_entity_ids": path}),
            client.patch(f"{url}/texts/{text['id']}", json={"path_entity_ids": path}),
        ):
            assert response.status_code == 422, path
            assert response.json()["detail"]["type"] == "text_path_not_joined"
    for change in ({"mirrored": True}, {"content": "a\nb"}):
        assert client.post(f"{url}/texts", json={**plain, "path_entity_ids": [joined, on], **change}).status_code == 422
        assert client.patch(f"{url}/texts/{text['id']}", json=change).status_code == 422
    assert client.get(f"{url}/texts/{text['id']}").json() == text


def test_a_text_whose_curve_is_deleted():
    _, _, url = _part()
    circle, text = _badge(url)
    assert client.delete(f"{url}/circles/{circle['id']}").status_code == 200
    assert client.get(f"{url}/texts/{text['id']}/preview").json()["box"] is not None
    # Straight now, so it may have what a straight text may. An undo can bring it back as it was.
    assert client.patch(f"{url}/texts/{text['id']}", json={"content": "a\nb", "mirrored": True}).status_code == 200
    fields = {key: text[key] for key in ("content", "size", "anchor_point_id", "path_entity_ids")}
    assert _post(f"{url}/texts", {**fields, "number": 9})["path_entity_ids"] == [circle["id"]]


def test_extruded_engraved_saved_and_opened():
    part_id, feature, url = _part()
    circle, text = _badge(url)
    area = _area(TextStyle(content=WORD, font="Open Sans", size=6.0))
    _extrude(part_id, feature, "boss", 0, 2, [])
    assert _volume(part_id) == pytest.approx(2 * area, rel=1e-4)

    saved = client.get("/document/export/native", params={"part_id": part_id}).json()
    preview = client.get(f"{url}/texts/{text['id']}/preview").json()
    assert client.patch(f"{url}/texts/{text['id']}", json={"path_entity_ids": [], "path_spread": True}).status_code == 200
    _post("/document/import/native", saved, status=200)
    assert client.get(f"{url}/texts/{text['id']}").json() == text
    assert client.get(f"{url}/texts/{text['id']}/preview").json() == preview

    part_id, plate, url = _part()
    _post(f"{url}/circles", {"center_point_id": _point(url, 0, 0), "radius": 70})
    _extrude(part_id, plate, "boss", 0, 5, [])
    whole = _volume(part_id)
    [body_id] = client.get(f"/document/parts/{part_id}/mass-properties").json()["body_volumes"]
    letters = _post(f"/document/parts/{part_id}/features/sketch", {"plane": "XY"})
    _badge(f"/sketch/sketches/{letters['sketch_id']}")
    _extrude(part_id, letters, "cut", 0, 1, [body_id])
    assert whole - _volume(part_id) == pytest.approx(area, rel=1e-4)


def test_wrapped_around_a_shaft():
    radius, height = 20.0, 1.0
    part_id = new_part()
    body_id = shaft(part_id, radius, 60)
    before = volume(bodies(part_id)[body_id])
    sketch = SketchMaker(part_id, "XZ")
    centre = sketch.point(0, 0)
    circle = post(f"{sketch.url}/circles", {"center_point_id": centre, "radius": 12, "construction": True})["id"]
    sketch.text(WORD, 0, 12, font="Open Sans", size=5, align="center", path_entity_ids=[circle])
    wrap(part_id, sketch, round_face(part_id, body_id), "raise", height)
    shape = bodies(part_id)[body_id]
    assert is_valid(shape)
    area = _area(TextStyle(content=WORD, font="Open Sans", size=5.0))
    raised = area * ((radius + height) ** 2 - radius**2) / (2 * radius)
    assert volume(shape) - before == pytest.approx(raised, rel=0.01)


@pytest.mark.parametrize("angle, major, minor", [(0.0, 40.0, 15.0), (0.4, 40.0, 15.0), (3.0, 40.0, 15.0)])
def test_from_the_middle_of_an_ellipse_text_stands_upright(angle, major, minor):
    sketch = _new_sketch()
    ellipse = sketch.add_ellipse(sketch.add_point(0, 0).id, major_radius=major, angle=angle, minor_radius=minor).id
    for backwards, side in ((False, 1), (True, -1)):  # on the top, or run the other way at the foot
        path = path_of(sketch, _text(sketch, (0, 0), [ellipse], path_reversed=backwards))
        x, y, direction = path.at(path.nearest(0, 0))
        assert math.hypot(x, y) == pytest.approx(min(major, minor), abs=1e-6)
        assert math.copysign(1, y) == side and math.cos(direction) > 0.9


def test_a_text_on_an_axis_is_not_spread_over_it():
    sketch = _new_sketch()
    axis = sketch.add_line(sketch.add_point(0, 0).id, sketch.add_point(10, 0).id, construction=True)
    sketch.world_axis_lines["x"] = axis.id
    spread = _text(sketch, (5, 0), [axis.id], path_spread=True)
    assert placed_text(sketch, spread) == placed_text(sketch, _text(sketch, (5, 0), [axis.id]))


# --- A trim of the curve ---------------------------------------------------------


def _line(url: str, a: str, b: str) -> str:
    return _post(f"{url}/lines", {"start_point_id": a, "end_point_id": b})["id"]


def _follows(url: str, text: dict) -> list[str]:
    return client.get(f"{url}/texts/{text['id']}").json()["path_entity_ids"]


def _outline(url: str, text: dict) -> list:
    return client.get(f"{url}/texts/{text['id']}/preview").json()["contours"]


def test_a_text_stays_on_a_circle_that_is_trimmed():
    """The server moves it to the arc: only the app did, and a text whose circle was trimmed in VR went straight."""
    _, _, url = _part()
    circle, text = _badge(url)
    before = _outline(url, text)
    _line(url, _point(url, -60, -20), _point(url, 60, -20))
    arc = _post(f"{url}/circles/{circle['id']}/trim", {"click_x": 0, "click_y": -50}, status=200)["arc"]["id"]
    assert _follows(url, text) == [arc]
    for was, now in zip(before, _outline(url, text), strict=True):
        assert all(math.dist(p, q) < 1e-6 for p, q in zip(was["outer"], now["outer"], strict=True))


def test_a_text_stays_on_an_ellipse_that_is_trimmed():
    _, _, url = _part()
    body = {"center_point_id": _point(url, 0, 0), "major_point_id": _point(url, 60, 0), "minor_radius": 40}
    ellipse = _post(f"{url}/ellipses", body)["id"]
    text = _post(f"{url}/texts", {"content": WORD, "size": 6, "anchor_point_id": _point(url, 0, 40), "path_entity_ids": [ellipse]})
    _line(url, _point(url, -80, -20), _point(url, 80, -20))
    arc = _post(f"{url}/ellipses/{ellipse}/trim", {"click_x": 0, "click_y": -40}, status=200)["ellipse_arc"]["id"]
    assert _follows(url, text) == [arc]


@pytest.mark.parametrize(("anchor_x", "half"), [(10, 0), (90, 1)])
def test_a_text_stays_on_its_half_of_a_line_that_is_cut_in_two(anchor_x, half):
    _, _, url = _part()
    line = _line(url, _point(url, 0, 0), _point(url, 100, 0))
    for x in (40, 60):
        _line(url, _point(url, x, -10), _point(url, x, 10))
    text = _post(f"{url}/texts", {"content": "I", "size": 6, "anchor_point_id": _point(url, anchor_x, 0), "path_entity_ids": [line]})
    made = _post(f"{url}/lines/{line}/split-trim", {"click_x": 50, "click_y": 0}, status=200)
    assert _follows(url, text) == [(made["line1"], made["line2"])[half]["id"]]


def test_a_text_on_two_curves_stays_on_the_half_that_is_joined_to_the_other():
    """Although its anchor is on the other half."""
    _, _, url = _part()
    corner = _point(url, 100, 0)
    line = _line(url, _point(url, 0, 0), corner)
    up = _line(url, corner, _point(url, 100, 80))
    for x in (40, 60):
        _line(url, _point(url, x, -10), _point(url, x, 10))
    text = _post(f"{url}/texts", {"content": "I", "size": 6, "anchor_point_id": _point(url, 10, 0), "path_entity_ids": [line, up]})
    made = _post(f"{url}/lines/{line}/split-trim", {"click_x": 50, "click_y": 0}, status=200)
    assert _follows(url, text) == [made["line2"]["id"], up]
