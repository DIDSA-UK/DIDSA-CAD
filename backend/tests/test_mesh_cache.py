"""Brief M (docs/fabrications-worker-briefs.md): meshes are kept by shape, quality and place, and `POST /parts/{id}/mesh` leaves out those whose
`mesh_key` the client holds. What is kept must be what meshing anew would give, and a key must never stand for two meshes."""

import gc
import json
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Copy, BRepBuilderAPI_Transform
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakeBox, BRepPrimAPI_MakeCone, BRepPrimAPI_MakeCylinder
from OCC.Core.gp import gp_Ax1, gp_Ax2, gp_Dir, gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.TopLoc import TopLoc_Location

from app import session_hooks
from app.document import body_cache, mesh_cache
from app.document.body_visibility import body_is_hidden
from app.document.extrude import compute_part_bodies
from app.document.mesh import tessellate_shape
from app.document.mesh_cache import MeshCache, mesh_vertex_data
from app.document.mesh_data import DEFAULT_MESH_QUALITY, mesh_quality_from_slider
from app.document.store import get_document
from app.main import API_FEATURES, app
from tests.conftest import TEST_API_KEY
from tests.test_curve_features import _create_helix
from tests.test_stage_p_feature_pattern_mirror import (
    _create_extrude_feature,
    _create_mirror,
    _create_part,
    _create_pattern_rectangular,
    _create_square_sketch_feature,
    _fixed_axis_direction,
    _fixed_plane_ref,
)

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

_DATA = Path(__file__).parent / "data"
# With bodies, small enough to be quick, and between them: gears, bevels and racks, placed and patterned parts, holes, fillets.
_FILES = [
    path
    for name in ("Hand", "Upper", "Frame_A", "Frame_B", "Table_Top", "Sketch_circle_lost_diameter", "gear_train_demo_current")
    for path in sorted(_DATA.rglob(f"{name}.didsa"))[-1:]
]


@pytest.fixture(autouse=True)
def _empty_cache():
    mesh_cache._cache.clear()
    yield
    mesh_cache._cache.clear()


def _fresh(shape, quality=DEFAULT_MESH_QUALITY) -> dict:
    """The mesh of a copy that has never been meshed."""
    return _plain(mesh_vertex_data(tessellate_shape(BRepBuilderAPI_Copy(shape, True, False).Shape(), quality)))


def _fresh_bodies(part) -> dict[str, dict]:
    """The bodies built and meshed as `GET .../mesh` did before there was a cache. Built again afterwards, so that nothing is left on their faces."""
    body_cache.clear()
    meshes = {body_id: _plain(mesh_vertex_data(tessellate_shape(shape))) for body_id, shape in compute_part_bodies(part, frozenset()).items()}
    body_cache.clear()
    return meshes


def _plain(mesh) -> dict:
    """As the client gets it: lists only."""
    return json.loads(mesh.model_dump_json(warnings=False))


def _flat(value):
    if isinstance(value, list):
        for one in value:
            yield from _flat(one)
    else:
        yield value


def _by_face(mesh: dict) -> list[tuple[int, int, set, list[float]]]:
    """For each face its triangles' number, their corners, and the area they make (as a vector, so that a face turned inside out is not the same)."""
    faces: dict[int, tuple[list, set, list]] = {}
    for i, face in enumerate(mesh["face_ids"]):
        a, b, c = mesh["vertices"][3 * i : 3 * i + 3]
        count, corners, area = faces.setdefault(face, ([], set(), [0.0, 0.0, 0.0]))
        count.append(i)
        corners.update(tuple(round(x, 5) + 0.0 for x in p) for p in (a, b, c))
        u, v = [q - p for p, q in zip(a, b)], [q - p for p, q in zip(a, c)]
        for k in range(3):
            area[k] += (u[k - 2] * v[k - 1] - u[k - 1] * v[k - 2]) / 2
    return [(face, len(count), corners, area) for face, (count, corners, area) in faces.items()]


def _assert_same(got: dict, expected: dict) -> None:
    """Field by field. Where four corners lie on a circle, OpenCASCADE's choice of diagonal depends on where the shape is, and a shape is meshed at
    no place and then moved: so triangles are compared face by face, by their corners and the area they make, and each normal with its own triangle."""
    assert got.keys() == expected.keys()
    for name, value in expected.items():
        if name in ("edges", "topology_vertices"):
            assert list(_flat(got[name])) == pytest.approx(list(_flat(value)), abs=1e-7), name
        elif name not in ("vertices", "normals"):
            assert got[name] == value, name
    assert len(got["vertices"]) == len(got["normals"]) == len(expected["vertices"])
    for (face, count, corners, area), (face_, count_, corners_, area_) in zip(_by_face(got), _by_face(expected), strict=True):
        assert (face, count) == (face_, count_)
        assert area == pytest.approx(area_, abs=1e-3)
        assert len(corners) == len(corners_)
        for one, other in zip(sorted(corners), sorted(corners_)):
            assert one == pytest.approx(other, abs=1e-4)
    for i in range(0, len(got["vertices"]), 3):
        a, b, c = got["vertices"][i : i + 3]
        cross = [(b[k - 2] - a[k - 2]) * (c[k - 1] - a[k - 1]) - (b[k - 1] - a[k - 1]) * (c[k - 2] - a[k - 2]) for k in range(3)]
        length = sum(x * x for x in cross) ** 0.5
        if length > 1e-6:
            assert got["normals"][i] == got["normals"][i + 1] == got["normals"][i + 2]
            assert got["normals"][i] == pytest.approx([x / length for x in cross], abs=1e-6)


def _mesh(part_id: str, **asked) -> list[dict]:
    response = client.post(f"/document/parts/{part_id}/mesh", json=asked)
    assert response.status_code == 200, response.text
    return response.json()


def _get(part_id: str, **params) -> list[dict]:
    response = client.get(f"/document/parts/{part_id}/mesh", params=params)
    assert response.status_code == 200, response.text
    return response.json()


def _keys(bodies: list[dict]) -> list[str]:
    return [b["mesh_key"] for b in bodies]


def _boss(part_id: str, x0: float = 0.0, size: float = 10.0) -> str:
    sketch = _create_square_sketch_feature(part_id, x0=x0, size=size)
    response = _create_extrude_feature(part_id, sketch["id"])
    assert response.status_code == 201, response.text
    return response.json()["id"]


def _several() -> str:
    """A boss, three copies of it in a row, a mirrored one and a helix."""
    part_id = _create_part()["id"]
    boss = _boss(part_id, x0=20.0)
    pattern = _create_pattern_rectangular(part_id, [boss], _fixed_axis_direction("y"), 4, 15.0)
    mirror = _create_mirror(part_id, [boss], _fixed_plane_ref("YZ"))
    assert (pattern.status_code, mirror.status_code) == (201, 201), pattern.text + mirror.text
    _create_helix(part_id)
    return part_id


def _turn_and_move() -> gp_Trsf:
    turn, move = gp_Trsf(), gp_Trsf()
    turn.SetRotation(gp_Ax1(gp_Pnt(1, 2, 3), gp_Dir(1, 1, 0.3)), 0.7)
    move.SetTranslation(gp_Vec(100, -20, 7))
    return move.Multiplied(turn)


def _piece():
    """Flat, round and sloping faces, and the tip of a cone (an edge without length)."""
    block = BRepAlgoAPI_Cut(BRepPrimAPI_MakeBox(30.0, 20.0, 10.0).Shape(), BRepPrimAPI_MakeCylinder(4.0, 10.0).Shape()).Shape()
    return BRepAlgoAPI_Cut(block, BRepPrimAPI_MakeCone(gp_Ax2(gp_Pnt(18, 10, 10), gp_Dir(0, 0, -1)), 5.0, 0.0, 6.0).Shape()).Shape()


# ----- The kept answer is the fresh one


@pytest.mark.parametrize("path", _FILES, ids=lambda p: p.stem)
def test_example_files_give_the_same_kept_as_fresh(path):
    assert client.post("/document/import/native", json=json.loads(path.read_text())).status_code == 200
    checked = 0
    for part in list(get_document().parts.values()):
        if not part.produces_displayable_geometry:
            continue
        fresh = _fresh_bodies(part)
        first, again = _get(part.id), _get(part.id)
        assert first == again
        assert [b["body_id"] for b in first] == list(fresh)
        for body in first:
            _assert_same(body["mesh"], fresh[body["body_id"]])
            assert body["hidden"] == body_is_hidden(part, body["body_id"])
            checked += 1
    assert checked


def test_copies_mirrors_and_curves_give_the_same_kept_as_fresh():
    part_id = _several()
    fresh = _fresh_bodies(get_document().parts[part_id])
    bodies = _get(part_id)
    assert len(bodies) >= 6 and any(b["is_curve"] for b in bodies)
    for body in bodies:
        _assert_same(body["mesh"], fresh[body["body_id"]])
    assert _mesh(part_id) == bodies == _get(part_id)


def test_a_part_without_a_body_has_the_placeholder_and_a_key():
    part_id = _create_part()["id"]
    (body,) = _get(part_id)
    assert body["source"] == "placeholder"
    (again,) = _mesh(part_id, known=[body["mesh_key"]])
    assert (again["mesh"], again["mesh_key"]) == (None, body["mesh_key"])


# ----- One shape in several places


def test_one_shape_turned_and_moved_is_meshed_once():
    cache, piece = MeshCache(), _piece()
    moved = piece.Moved(TopLoc_Location(_turn_and_move()))
    back_to_front = moved.Reversed()
    keys = []
    for shape in (piece, moved):
        key, mesh = cache.keyed_mesh(shape, DEFAULT_MESH_QUALITY)
        _assert_same(_plain(mesh), _fresh(shape))
        keys.append(key)
    assert cache.meshed == 1
    key, mesh = cache.keyed_mesh(back_to_front, DEFAULT_MESH_QUALITY)
    _assert_same(_plain(mesh), _fresh(back_to_front))
    assert len({*keys, key}) == 3
    # The same place again has the same key, and with it nothing is sent.
    again = piece.Moved(TopLoc_Location(_turn_and_move()))
    assert cache.keyed_mesh(again, DEFAULT_MESH_QUALITY, frozenset(keys)) == (keys[1], None)


def test_a_mirrored_shape_is_right_whichever_way_it_was_mirrored():
    cache, piece, mirror = MeshCache(), _piece(), gp_Trsf()
    mirror.SetMirror(gp_Ax2(gp_Pnt(0, 0, 0), gp_Dir(1, 0.2, 0)))
    built = BRepBuilderAPI_Transform(piece, mirror, True).Shape()
    placed = piece.Located(TopLoc_Location(mirror), False)  # what no code here makes, and OpenCASCADE allows
    keys = set()
    for shape in (piece, built, placed):
        key, mesh = cache.keyed_mesh(shape, DEFAULT_MESH_QUALITY)
        _assert_same(_plain(mesh), _plain(mesh_vertex_data(tessellate_shape(shape))))
        keys.add(key)
    assert len(keys) >= 2 and cache.meshed == 3


def test_two_qualities_do_not_mix():
    cache, fine, coarse = MeshCache(), mesh_quality_from_slider(1.0), mesh_quality_from_slider(0.0)
    piece, box = _piece(), BRepPrimAPI_MakeBox(1.0, 2.0, 3.0).Shape()
    coarse_key, coarse_mesh = cache.keyed_mesh(piece, coarse)
    fine_key, fine_mesh = cache.keyed_mesh(piece, fine)
    assert coarse_key != fine_key and len(coarse_mesh.vertices) < len(fine_mesh.vertices)
    _assert_same(_plain(cache.keyed_mesh(piece, coarse)[1]), _fresh(piece, coarse))
    _assert_same(_plain(cache.keyed_mesh(piece, fine)[1]), _fresh(piece, fine))
    # A box has the same triangles at either, so it need not be sent again.
    key, _ = cache.keyed_mesh(box, coarse)
    assert cache.keyed_mesh(box, fine, frozenset({key})) == (key, None)


# ----- What changes, and what is sent


def test_only_a_changed_body_is_sent():
    part_id = _create_part()["id"]
    first, second = _boss(part_id), _boss(part_id, x0=50.0)
    before = _get(part_id)
    known = _keys(before)
    assert [b["mesh"] for b in _mesh(part_id, known=known)] == [None, None]

    assert client.patch(f"/document/parts/{part_id}/extrude-features/{second}", json={"end_distance": 23.0}).status_code == 200
    after = {b["body_id"]: b for b in _mesh(part_id, known=known)}
    assert after[first]["mesh"] is None and after[first]["mesh_key"] == known[0]
    assert after[second]["mesh_key"] not in known
    assert after[second]["mesh"] == next(b for b in _get(part_id) if b["body_id"] == second)["mesh"]

    # Undone: a key the client was given before, for the very same mesh.
    assert client.patch(f"/document/parts/{part_id}/extrude-features/{second}", json={"end_distance": 10.0}).status_code == 200
    undone = _mesh(part_id)
    assert undone == before


def test_hidden_and_deleted_bodies_are_told_without_their_meshes():
    part_id = _create_part()["id"]
    first, second = _boss(part_id), _boss(part_id, x0=50.0)
    known = _keys(_get(part_id))

    assert client.patch(f"/document/parts/{part_id}/visibility", json={"hidden": True, "feature_ids": [first]}).status_code == 200
    assert [(b["hidden"], b["mesh"]) for b in _mesh(part_id, known=known)] == [(True, None), (False, None)]
    assert [b["hidden"] for b in _mesh(part_id, known=known, hidden_feature_ids=[second])] == [True, True]
    assert [b["hidden"] for b in _get(part_id, hidden_feature_ids=[second])] == [True, True]

    # Rolled back before the second boss, and forward again.
    assert [b["body_id"] for b in _mesh(part_id, known=known, rollback_excluded_feature_ids=[second])] == [first]
    assert [b["mesh"] for b in _mesh(part_id, known=known)] == [None, None]

    # Deleted, and made again: another body, the same shape.
    assert client.delete(f"/document/parts/{part_id}/features/{second}").status_code in (200, 204)
    assert [b["body_id"] for b in _mesh(part_id, known=known)] == [first]
    third = _boss(part_id, x0=50.0)
    assert [(b["body_id"], b["mesh"]) for b in _mesh(part_id, known=known)] == [(first, None), (third, None)]


def test_quality_and_tier_are_taken_as_by_get():
    part_id = _several()
    for asked in ({}, {"quality": 0.0}, {"quality": 1.0}, {"tier": "coarse"}):
        assert _mesh(part_id, **asked) == _get(part_id, **asked)
    assert client.post(f"/document/parts/{part_id}/mesh", json={"quality": 2.0}).status_code == 422
    assert client.post("/document/parts/none/mesh", json={}).status_code == 404


def test_a_key_from_elsewhere_is_only_not_known():
    part_id = _create_part()["id"]
    _boss(part_id)
    assert _mesh(part_id, known=["", "x" * 500, "other"]) == _get(part_id)


def test_asking_by_post_changes_nothing_and_waits_for_nobody(monkeypatch):
    part_id = _create_part()["id"]
    _boss(part_id)
    before = client.get(f"/document/parts/{part_id}/mesh").headers["X-Document-Revision"]
    monkeypatch.setattr(session_hooks, "_lock_for", lambda session_id: pytest.fail("the writers' lock was taken"))
    response = client.post(f"/document/parts/{part_id}/mesh", json={})
    assert (response.status_code, response.headers["X-Document-Revision"]) == (200, before)
    assert "mesh.changed" in API_FEATURES


# ----- The cache itself


def test_the_mesh_of_a_shape_that_is_gone_is_not_given_to_another():
    cache = MeshCache()
    seen = {}
    for i in range(300):
        size = 1.0 + i % 150
        key, mesh = cache.keyed_mesh(BRepPrimAPI_MakeBox(size, 2.0, 3.0).Shape(), DEFAULT_MESH_QUALITY)
        gc.collect(0)
        assert max(v[0] for v in mesh.vertices) == pytest.approx(size)
        assert seen.setdefault(size, key) == key
    assert len(set(seen.values())) == 150


def test_over_the_limit_the_oldest_loses_its_numbers_but_not_its_key():
    pieces = [BRepPrimAPI_MakeBox(1.0 + i, 2.0, 3.0).Shape() for i in range(5)]
    probe = MeshCache()
    probe.keyed_mesh(pieces[0], DEFAULT_MESH_QUALITY)
    cache = MeshCache(mesh_limit=probe._mesh_bytes * 2)
    keys = [cache.keyed_mesh(p, DEFAULT_MESH_QUALITY)[0] for p in pieces]
    assert cache._mesh_bytes <= cache.mesh_limit and cache.meshed == 5
    # Every one is still known by its key, without meshing: a part whose meshes do not all fit costs nothing when nothing changed.
    assert [cache.keyed_mesh(p, DEFAULT_MESH_QUALITY, frozenset(keys)) for p in pieces] == [(k, None) for k in keys]
    assert cache.meshed == 5
    key, mesh = cache.keyed_mesh(pieces[0], DEFAULT_MESH_QUALITY)
    assert key == keys[0] and cache.meshed == 6
    _assert_same(_plain(mesh), _fresh(pieces[0]))


def test_over_the_shape_limit_the_oldest_goes_and_the_newest_stays():
    pieces = [BRepPrimAPI_MakeBox(1.0 + i, 2.0, 3.0).Shape() for i in range(4)]
    cache = MeshCache(mesh_limit=1, shape_limit=1)
    for piece in pieces:
        cache.keyed_mesh(piece, DEFAULT_MESH_QUALITY)
        assert len(cache._entries) == 1
        cache.keyed_mesh(piece, DEFAULT_MESH_QUALITY)
    assert cache.meshed == 4
    (entry,) = cache._entries.values()
    assert (cache._mesh_bytes, cache._shape_bytes) == (entry.mesh_bytes, entry.shape_bytes)


def test_a_shape_that_cannot_be_meshed_is_not_kept(monkeypatch):
    cache, box = MeshCache(), BRepPrimAPI_MakeBox(1.0, 2.0, 3.0).Shape()
    real = mesh_cache.tessellate_shape
    monkeypatch.setattr(mesh_cache, "tessellate_shape", lambda *_: 1 / 0)
    with pytest.raises(ZeroDivisionError):
        cache.keyed_mesh(box, DEFAULT_MESH_QUALITY)
    assert not cache._entries
    monkeypatch.setattr(mesh_cache, "tessellate_shape", real)
    assert cache.keyed_mesh(box, DEFAULT_MESH_QUALITY)[1] is not None


def test_two_requests_at_once_mesh_a_shape_once():
    cache, pieces, start = MeshCache(), [_piece() for _ in range(3)], threading.Barrier(6)

    def ask(_):
        start.wait()
        return [(key, _plain(mesh)) for key, mesh in (cache.keyed_mesh(p, DEFAULT_MESH_QUALITY) for p in pieces)]

    with ThreadPoolExecutor(6) as pool:
        answers = list(pool.map(ask, range(6)))
    assert cache.meshed == 3
    assert all(a == answers[0] for a in answers)
    assert len({key for key, _ in answers[0]}) == 1  # three shapes built alike: nothing to tell apart


def test_two_requests_at_once_with_little_room():
    """Entries are let go while others use them: every answer is still right."""
    pieces = [BRepPrimAPI_MakeCylinder(1.0 + i, 5.0).Shape() for i in range(8)]
    expected = [_fresh(p) for p in pieces]
    cache = MeshCache(mesh_limit=20_000, shape_limit=20_000)

    def ask(offset):
        for i in range(24):
            n = (i + offset) % 8
            _assert_same(_plain(cache.keyed_mesh(pieces[n], DEFAULT_MESH_QUALITY)[1]), expected[n])

    with ThreadPoolExecutor(4) as pool:
        list(pool.map(ask, range(4)))
    assert cache._mesh_bytes == sum(e.mesh_bytes for e in cache._entries.values())
    assert cache._shape_bytes == sum(e.shape_bytes for e in cache._entries.values())
