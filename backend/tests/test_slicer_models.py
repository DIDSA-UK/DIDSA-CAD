"""`app.slicer.models`: reading STL files, telling an open mesh from a closed one, and where a part may stand."""

from types import SimpleNamespace

import numpy as np
import pytest

from app.slicer import models
from app.slicer.errors import SlicerError
from tests.slicer_support import BRACKET, at, box, stl, text_stl


def store(tmp_path, data: bytes) -> tuple:
    source, target = tmp_path / "in", tmp_path / "out.stl"
    source.write_bytes(data)
    return models.store_stl(source, target), target


def printer(outline=((0, 0), (100, 0), (100, 100), (0, 100)), excluded=(), height=100):
    return SimpleNamespace(outline=[list(p) for p in outline], excluded=[[list(p) for p in a] for a in excluded], height_mm=height)


def place(tmp_path, matrix, data=None, **options):
    path = store(tmp_path, data or stl(box()))[1]
    return models.check_place(path, models.read_matrix(matrix, "m"), printer(**options), "items[0]")


def test_binary_and_text_files_read_the_same(tmp_path):
    for data in (stl(box()), text_stl(box())):
        info, _ = store(tmp_path, data)
        assert info == models.MeshInfo(12, [20, 20, 10], True)


def test_the_bracket(tmp_path):
    assert store(tmp_path, BRACKET.read_bytes())[0] == models.MeshInfo(1070, [60, 40, 40], True)


@pytest.mark.parametrize(
    "data",
    [
        b"",
        b"not an stl" * 50,
        stl(box())[:-7],
        stl([]),
        stl([((0, 0, 0), (0, 0, 0), (0, 0, 0))]),
        stl([((0, 0, float("nan")), (1, 0, 0), (0, 1, 0))]),
        text_stl(box())[:-150],
        b"solid x\nfacet normal 0 0 1\nouter loop\nvertex 1 2 3\nvertex 1 2 3\nendloop\nendfacet\n" + b" " * 100,
        b"solid x\n" + b"vertex 0 0 0\n" * 100,
        b"solid x\nfacet\nouter loop\nvertex 1 2 three\n" + b" " * 100,
    ],
)
def test_a_file_that_is_no_use(tmp_path, data):
    with pytest.raises(SlicerError) as error:
        store(tmp_path, data)
    assert error.value.code == "bad_model"


def test_a_missing_triangle_is_a_hole_however_large_the_mesh(tmp_path, monkeypatch):
    monkeypatch.setattr(models, "PIECE", 5)  # across the joins between pieces too
    assert store(tmp_path, stl(box()))[0].closed
    for gone in range(12):
        assert not store(tmp_path, stl([t for i, t in enumerate(box()) if i != gone]))[0].closed


def test_corners_that_nearly_meet_are_closed(tmp_path):
    rng = np.random.default_rng(1)
    near = np.array(box()) + rng.uniform(-1e-4, 1e-4, (12, 3, 3))
    assert store(tmp_path, stl(near.tolist()))[0].closed
    assert not store(tmp_path, stl(near.tolist()[1:]))[0].closed
    apart = np.array(box()) + rng.uniform(-0.1, 0.1, (12, 3, 3))
    assert not store(tmp_path, stl(apart.tolist()))[0].closed


def test_flipped_triangles_do_not_count_as_a_hole(tmp_path):
    assert store(tmp_path, stl([t[::-1] if i % 3 else t for i, t in enumerate(box())]))[0].closed


def test_where_a_part_may_stand(tmp_path):
    placed = place(tmp_path, at(10, 10))
    assert placed.low.tolist() == [0, 0, 0] and placed.high.tolist() == [20, 20, 10]
    place(tmp_path, at(90, 90))
    turned = [0.8, -0.6, 0, 50, 0.6, 0.8, 0, 50, 0, 0, 1, 0]
    assert place(tmp_path, turned).high[:2] == pytest.approx([64, 64])


@pytest.mark.parametrize("matrix", [at(9.9, 50), at(50, 90.1), at(500, 50), at(50, 50, 1), at(50, 50, -1)])
def test_off_the_plate(tmp_path, matrix):
    with pytest.raises(SlicerError) as error:
        place(tmp_path, matrix)
    assert error.value.code == "off_plate" and error.value.field == "items[0]"


def test_too_tall(tmp_path):
    place(tmp_path, at(50, 50), height=10)
    with pytest.raises(SlicerError) as error:
        place(tmp_path, at(50, 50), height=9.9)
    assert error.value.code == "too_tall"


def test_a_round_plate_with_its_zero_in_the_middle(tmp_path):
    angles = np.linspace(0, 2 * np.pi, 72, endpoint=False)
    round_plate = [(50 * np.cos(a), 50 * np.sin(a)) for a in angles]
    place(tmp_path, at(0, 0), outline=round_plate)
    place(tmp_path, at(38, 0), outline=round_plate)
    with pytest.raises(SlicerError):
        place(tmp_path, at(35, 35), outline=round_plate)  # inside the square round it, outside the circle


def test_excluded_areas(tmp_path):
    corner = [(0, 0), (18, 0), (18, 28), (0, 28)]
    place(tmp_path, at(28, 14), excluded=[corner])  # touching
    for matrix in (at(27, 14), at(12, 34), at(12, 12)):
        with pytest.raises(SlicerError) as error:
            place(tmp_path, matrix, excluded=[corner])
        assert error.value.code == "off_plate"
    # A small area under the middle of a large part, and a thin one that only crosses it: no corner of either is inside the other.
    for area in ([(52, 47), (53, 47), (53, 48), (52, 48)], [(0, 47), (100, 47), (100, 48), (0, 48)]):
        with pytest.raises(SlicerError):
            place(tmp_path, at(50, 50), stl(box(60, 60)), excluded=[area])
    # A border drawn as one outline that turns back on itself (Anycubic): the middle is free.
    ring = [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0), (2, 2), (2, 98), (98, 98), (98, 2), (2, 2)]
    place(tmp_path, at(50, 50), excluded=[ring])
    with pytest.raises(SlicerError):
        place(tmp_path, at(11, 50), excluded=[ring])


@pytest.mark.parametrize(
    "matrix", [None, [], at(0, 0)[:11], ["1"] * 12, [True] * 12, [0] * 12, [float("nan")] * 12, [10**400] * 12, at(1e9, 0)]
)
def test_a_position_that_is_no_use(matrix):
    with pytest.raises(SlicerError) as error:
        models.read_matrix(matrix, "items[3].matrix")
    assert error.value.code == "out_of_range" and error.value.field == "items[3].matrix"


def test_a_mirrored_part_is_turned_right_side_out(tmp_path):
    _, path = store(tmp_path, stl(box()))
    target = tmp_path / "moved.stl"
    models.write_moved(path, models.read_matrix([-1, 0, 0, 50, 0, 1, 0, 50, 0, 0, 1, 0], "m"), target)
    v = np.concatenate(list(models._pieces(target))).astype(float)
    assert np.einsum("ij,ij->", v[:, 0], np.cross(v[:, 1], v[:, 2])) / 6 == pytest.approx(4000)  # a positive volume


def test_what_orca_reads_cannot_be_taken_for_text(tmp_path):
    """Orca calls an STL binary only when one of the 128 bytes after the header is over 127. A box at 175,175 had none."""
    _, path = store(tmp_path, stl(box()))
    target = tmp_path / "moved.stl"
    models.write_moved(path, models.read_matrix(at(175, 175), "m"), target)
    assert max(target.read_bytes()[84:212]) > 127
