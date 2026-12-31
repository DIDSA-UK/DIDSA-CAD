"""The section catalogue (docs/fabrications-worker-briefs.md, brief B). The sizes used here are made up to exercise the checks: they are no real
section and nothing here is a table."""

import json
import math
from pathlib import Path

import pytest
from fastapi import HTTPException

from app.fabrication import section_shape
from app.sections import catalogue
from app.sections.check import SHAPE_DIMS, check_dims
from tests.wall_helpers import client

# One size that fits for every shape.
FITS = {
    "tube_rect": {"h": 100, "b": 60, "t": 5, "ro": 10, "ri": 5},
    "tube_round": {"d": 50, "t": 3},
    "angle": {"h": 50, "b": 40, "t": 5, "r1": 6, "r2": 3},
    "channel": {"h": 100, "b": 50, "tw": 5, "tf": 8, "r1": 8, "r2": 4, "slope": 0.1},
    "beam": {"h": 100, "b": 60, "tw": 5, "tf": 8, "r": 7, "slope": 0},
    "tee": {"h": 50, "b": 50, "tw": 6, "tf": 6, "r": 6},
    "bar_round": {"d": 20},
    "bar_rect": {"h": 5, "b": 50},
}


def test_every_shape_has_a_size_that_fits():
    assert set(FITS) == set(SHAPE_DIMS)
    for shape, dims in FITS.items():
        assert check_dims(shape, dims) == {name: float(value) for name, value in dims.items()}


@pytest.mark.parametrize(
    "shape, changes",
    [
        ("tube_rect", {"t": 30}),  # no hole
        ("tube_rect", {"ro": 31}),
        ("tube_rect", {"ri": 26}),
        ("tube_rect", {"ro": 25, "ri": 0}),  # the outer corner cuts the wall
        ("tube_round", {"t": 25}),
        ("angle", {"t": 40}),
        ("angle", {"r2": 6}),
        ("angle", {"r1": 34}),
        ("channel", {"tw": 50}),
        ("channel", {"tf": 50}),  # no web
        ("channel", {"slope": 0.4}),  # tips run out
        ("channel", {"r2": 8}),
        ("channel", {"r1": 60}),
        ("beam", {"tw": 60}),
        ("beam", {"tf": 50}),
        ("beam", {"slope": 0.6}),
        ("beam", {"r": 30}),
        ("tee", {"tf": 50}),
        ("tee", {"tw": 50}),
        ("tee", {"r": 23}),
        ("bar_round", {"d": 0}),
        ("bar_rect", {"h": -1}),
    ],
)
def test_a_size_that_cannot_exist_is_refused(shape, changes):
    with pytest.raises(HTTPException) as error:
        check_dims(shape, {**FITS[shape], **changes})
    assert error.value.status_code == 422
    assert error.value.detail["type"] == "invalid_section"
    assert error.value.detail["reason"]


@pytest.mark.parametrize(
    "shape, dims",
    [
        ("own", {}),
        ("nonsense", {"d": 1}),
        ("bar_round", {}),
        ("bar_round", {"d": 1, "t": 1}),
        ("bar_round", {"d": "20"}),
        ("bar_round", {"d": True}),
        ("bar_round", {"d": math.nan}),
        ("bar_round", {"d": math.inf}),
        ("bar_round", {"d": 10**400}),
    ],
)
def test_dimensions_that_are_not_those_of_the_shape_are_refused(shape, dims):
    with pytest.raises(HTTPException) as error:
        check_dims(shape, dims)
    assert error.value.detail["type"] == "invalid_section"


def test_a_toe_radius_as_big_as_a_sloped_tip_takes_fits():
    """The corner at a sloped tip is more than a right angle, so its arc needs less than its radius of each face."""
    dims = {"h": 100, "b": 50, "tw": 5, "tf": 7, "r1": 8, "r2": 5, "slope": 0.08}  # 5 thick at the tip
    check_dims("channel", dims)
    check_dims("channel", {**dims, "r2": 5.4})  # reaches 4.99
    with pytest.raises(HTTPException):
        check_dims("channel", {**dims, "r2": 5.6})


def test_flats_lie_flat():
    for family in SECTIONS.families:
        if family.id.endswith("flat"):
            assert all(size.dims["h"] <= size.dims["b"] for size in family.sizes), family.id


def test_sharp_corners_and_parallel_flanges_are_allowed():
    check_dims("tube_rect", {**FITS["tube_rect"], "ro": 0, "ri": 0})
    check_dims("channel", {**FITS["channel"], "r1": 0, "r2": 0, "slope": 0})


def family(**changes):
    data = {
        "id": "test_only",
        "name": "Test only",
        "region": "none",
        "standard": "none",
        "edition": "none",
        "sources": ["made up, one", "made up, two"],
        "shape": "bar_round",
        "materials": ["seed-s235jr-steel"],
        "sizes": [{"name": "TEST 20", "dims": {"d": 20}, "kg_m": 1.0, "common": True}],
    }
    return {**data, **changes}


def write(tmp_path: Path, data: dict) -> Path:
    path = tmp_path / "test_only.json"
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def test_a_family_file_is_read(tmp_path):
    write(tmp_path, family())
    read = catalogue.load_catalogue(tmp_path)
    assert [f.id for f in read.families] == ["test_only"]
    assert read.families[0].source == "made up, one; made up, two"
    assert read.families[0].sizes[0].dims == {"d": 20.0}


@pytest.mark.parametrize(
    "changes",
    [
        {"sources": []},
        {"sources": "a text, not a list"},
        {"materials": ["seed-unobtainium"]},
        {"id": "another"},
        {"edition": ""},
        {"extra": 1},
        {"sizes": []},
        {"sizes": [{"name": "A", "dims": {"d": 0}, "kg_m": 1.0, "common": True}]},
        {"sizes": [{"name": "A", "dims": {"d": 1}, "kg_m": 0, "common": True}]},
        {"sizes": [{"name": "A", "dims": {"d": 1}, "kg_m": 1.0}]},
        {"sizes": [{"name": "A", "dims": {"d": 1}, "kg_m": 1.0, "common": True}] * 2},
    ],
)
def test_a_wrong_family_file_is_an_error(tmp_path, changes):
    with pytest.raises(ValueError, match="test_only.json"):
        catalogue.load_family(write(tmp_path, family(**changes)))


def test_the_catalogue_answers_what_the_data_folder_holds():
    answer = client.get("/document/sections")
    assert answer.status_code == 200, answer.text
    body = answer.json()
    assert set(body) == {"families", "materials"}
    assert [f["id"] for f in body["families"]] == sorted(path.stem for path in catalogue.DATA_DIR.glob("*.json"))


def test_the_materials_are_the_recorded_ones():
    """The app checks its own built-in materials against the same file (client/test/material_seeding_test.dart)."""
    recorded = json.loads((Path(__file__).parent / "data" / "section_materials.json").read_text(encoding="utf-8"))
    assert client.get("/document/sections").json()["materials"] == recorded


def test_health_names_the_feature():
    assert "sections" in client.get("/health").json()["api_features"]


# --- the tables themselves ------------------------------------------------------------------------------------------------------------------

# What the publishers' masses are worked out with, g/cm3 (app/sections/data/README.md).
MASS_DENSITIES = {"steel": [7.85], "aluminium": [2.70], "stainless": [7.90, 7.96, 8.00]}

EXCEPTIONS = Path(__file__).parent / "data" / "section_mass_exceptions.json"

SECTIONS = catalogue.load_catalogue(catalogue.DATA_DIR)


def area_mm2(shape: str, d: dict) -> float:
    """Worked out here from the dimensions alone, so that it checks the tables and not the code that draws them."""
    corner = 1 - math.pi / 4  # what rounding a square corner of radius 1 takes away, or a fillet adds
    if shape == "tube_rect":
        outer = d["h"] * d["b"] - 4 * corner * d["ro"] ** 2
        inner = (d["h"] - 2 * d["t"]) * (d["b"] - 2 * d["t"]) - 4 * corner * d["ri"] ** 2
        return outer - inner
    if shape == "tube_round":
        return math.pi / 4 * (d["d"] ** 2 - (d["d"] - 2 * d["t"]) ** 2)
    if shape == "angle":
        return d["t"] * (d["h"] + d["b"] - d["t"]) + corner * (d["r1"] ** 2 - 2 * d["r2"] ** 2)
    if shape == "beam":
        assert d["slope"] == 0
        return 2 * d["b"] * d["tf"] + (d["h"] - 2 * d["tf"]) * d["tw"] + 4 * corner * d["r"] ** 2
    if shape == "channel":
        # tf is measured half way along the flange, so the slope does not change the flange's area, only the angle each radius turns through.
        lean = math.atan(d["slope"])
        flat = d["h"] * d["tw"] + 2 * (d["b"] - d["tw"]) * (d["tf"] - d["slope"] * d["tw"] / 2)
        turn = math.pi / 2 - lean  # both arcs, at the web and at the tip
        return flat + 2 * (d["r1"] ** 2 - d["r2"] ** 2) * (math.tan(turn / 2) - turn / 2)
    if shape == "tee":
        return d["b"] * d["tf"] + (d["h"] - d["tf"]) * d["tw"] + 2 * corner * d["r"] ** 2
    if shape == "bar_round":
        return math.pi / 4 * d["d"] ** 2
    assert shape == "bar_rect"
    return d["h"] * d["b"]


def mass_fits(shape: str, dims: dict, published: float, densities: list) -> bool:
    """Within 1 %, or, for a light section, within half the last figure printed."""
    half_figure = 0.5 * 10 ** -len(repr(float(published)).split(".")[1]) if published < 10 else 0
    allowed = max(0.01 * published, half_figure + 1e-9)
    return any(abs(area_mm2(shape, dims) * density / 1000 - published) <= allowed for density in densities)


def densities_for(family) -> list:
    if all("aluminum" in m for m in family.materials):
        return MASS_DENSITIES["aluminium"]
    if all("stainless" in m for m in family.materials):
        return MASS_DENSITIES["stainless"]
    assert all(m.endswith("-steel") for m in family.materials), family.id
    return MASS_DENSITIES["steel"]


def listed_exceptions() -> dict:
    listed = {}
    for group in json.loads(EXCEPTIONS.read_text(encoding="utf-8")):
        assert group["reason"]
        for family, names in group["sizes"].items():
            for name in names:
                assert (family, name) not in listed, f"{family} {name} is listed twice"
                listed[family, name] = group["reason"]
    return listed


def test_the_mass_of_every_size_agrees_with_its_dimensions():
    """Or the size is listed with the reason. A listed size that now agrees, or is gone, fails too."""
    off = {
        (family.id, size.name)
        for family in SECTIONS.families
        for size in family.sizes
        if not mass_fits(family.shape, size.dims, size.kg_m, densities_for(family))
    }
    listed = set(listed_exceptions())
    assert sorted(off - listed) == [], "these disagree and are not listed"
    assert sorted(listed - off) == [], "these are listed and need not be"


def test_the_families_the_app_is_told_of():
    assert {f.id for f in SECTIONS.families} >= {
        "shs_hot", "rhs_hot", "chs_hot", "shs_cold", "rhs_cold", "chs_cold",
        "angle_equal", "angle_unequal", "pfc", "upe", "upn", "ipe", "hea", "heb", "ub", "uc", "flat", "round_bar", "square_bar",
    }
    for family in SECTIONS.families:
        assert family.source and family.standard and family.materials and family.sizes, family.id
        assert len({size.name for size in family.sizes}) == len(family.sizes), family.id


def test_every_server_material_is_sold_in_some_family():
    used = {m for family in SECTIONS.families for m in family.materials}
    assert used == {m.id for m in SECTIONS.materials}


def test_a_deep_upn_flange_is_thick_half_way_along():
    """ArcelorMittal prints 17.5 for UPN 320 at (b - tw)/2 from the toe; half way, 7 mm nearer the web on a 5 % slope, it is 17.85."""
    upn = next(f for f in SECTIONS.families if f.id == "upn")
    size = next(s for s in upn.sizes if s.name == "UPN 320")
    assert size.dims["slope"] == 0.05
    assert size.dims["tf"] == pytest.approx(17.5 + 0.05 * 7)


# --- the outline call -----------------------------------------------------------------------------------------------------------------------


def outline_of(shape: str, dims: dict):
    return client.post("/document/sections/outline", json={"shape": shape, "dims": dims})


@pytest.mark.parametrize("shape", sorted(SHAPE_DIMS))
def test_every_shape_has_an_outline(shape):
    answer = outline_of(shape, FITS[shape])
    assert answer.status_code == 200, answer.text
    body = answer.json()
    assert set(body) == {"loops", "area_mm2", "centroid", "kg_m_steel", "anchors"}
    assert len(body["loops"]) == (2 if shape.startswith("tube") else 1)
    assert set(body["anchors"]) == {*"123456789", "centroid"}
    assert body["area_mm2"] == pytest.approx(area_mm2(shape, FITS[shape]), rel=1e-6)
    assert body["kg_m_steel"] == pytest.approx(body["area_mm2"] * 7.85 / 1000)
    for loop in body["loops"]:
        for side, after in zip(loop, loop[1:] + loop[:1]):
            assert side["end"] == pytest.approx(after["start"], abs=1e-9)


def test_every_catalogue_size_has_an_outline_of_the_area_its_dimensions_give():
    """The app is drawn what the masses were checked with."""
    for family in SECTIONS.families:
        for size in family.sizes:
            made = section_shape.outline(family.shape, size.dims)
            assert made.area == pytest.approx(area_mm2(family.shape, size.dims), rel=1e-6), (family.id, size.name)


@pytest.mark.parametrize(
    "shape, dims",
    [
        ("tube_round", {"d": 50, "t": 30}),
        ("tube_round", {"d": 50}),
        ("tube_round", {"d": "50", "t": 3}),
        ("tube_round", {"d": 50, "t": None}),
        ("bar_rect", {"h": 1e-7, "b": 1e-7}),  # too small to draw
        ("bar_rect", {"h": 1e7, "b": 20}),
        ("tube_rect", {"h": 50, "b": 50, "t": 24.9999999, "ro": 0, "ri": 0}),  # a hole too narrow to draw
        ("tube_round", {"d": 50, "t": 24.9999999}),
        ("own", {}),
        ("nonsense", {}),
    ],
)
def test_the_outline_of_a_size_that_cannot_exist_is_refused(shape, dims):
    answer = outline_of(shape, dims)
    assert answer.status_code == 422, answer.text
    assert answer.json()["detail"]["type"] == "invalid_section"
    assert answer.json()["detail"]["reason"]


def test_asking_for_an_outline_leaves_the_document_revision_alone():
    before = client.get("/document/sections").headers["x-document-revision"]
    assert outline_of("bar_round", {"d": 20}).headers["x-document-revision"] == before


@pytest.mark.parametrize("shape", sorted(SHAPE_DIMS))
def test_a_square_size_pushed_to_the_edge_is_drawn_or_refused(shape):
    """Every dimension of a size with equal sides, taken as far as the check lets it go, still gives an outline or a refusal, never an error."""
    start = {**FITS[shape], **{name: 60 for name in ("h", "b") if name in FITS[shape]}}
    for name in SHAPE_DIMS[shape]:
        for far in (0.0, 1e6):
            near, beyond = float(start[name]), far
            for _ in range(60):
                middle = (near + beyond) / 2
                try:
                    check_dims(shape, {**start, name: middle})
                    near = middle
                except HTTPException:
                    beyond = middle
            answer = outline_of(shape, {**start, name: near})
            assert answer.status_code in (200, 422), (name, near, answer.text)


def test_a_radius_too_small_to_draw_is_a_sharp_corner():
    assert check_dims("angle", {**FITS["angle"], "r1": 1.05e-6, "r2": 0})["r1"] == 0.0


def test_the_corner_of_a_tube_keeps_some_wall():
    dims = {"h": 50, "b": 50, "t": 3, "ri": 0}
    check_dims("tube_rect", {**dims, "ro": 10.2})
    with pytest.raises(HTTPException):
        check_dims("tube_rect", {**dims, "ro": 10.2426})  # 0.00002 mm left on the diagonal


def test_a_size_over_the_limit_is_told_the_limit():
    with pytest.raises(HTTPException) as error:
        check_dims("bar_rect", {"h": 1e7, "b": 20})
    assert error.value.detail["reason"] == "h must be 1000000 or less."
