"""The section catalogue (docs/fabrications-worker-briefs.md, brief B). The sizes used here are made up to exercise the checks: they are no real
section and nothing here is a table."""

import json
import math
from pathlib import Path

import pytest
from fastapi import HTTPException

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
        "materials": ["seed-astm-a36-steel"],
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
        {"sources": ["only one"]},
        {"sources": ["the same", "the same"]},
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
