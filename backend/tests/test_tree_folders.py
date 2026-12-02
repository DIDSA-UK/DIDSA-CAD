"""Assembly tree overhaul D1 (`docs/assembly-tree/spec.md` section 15, tree overhaul scope 14.2, #18): user folders.

`Part.tree_folders`, the three calls (`POST /parts/{id}/tree-folders`, `PATCH` / `DELETE .../{folder_id}`), an occurrence delete
taking its occurrence out of its folder, the tree answer's `folders` (the root, a nested level, a part), and the native format
(round trip; a file from before D1 loads with no folders and writes none). Featureless documents: no OCCT work."""

import json
from pathlib import Path

from fastapi.testclient import TestClient

from app.document.store import get_part_or_404
from app.main import app
from tests.conftest import TEST_API_KEY
from tests.test_assembly_tree import _import, _occ, _part, _tree

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})
DATA = Path(__file__).parent / "data"


def _shelf():
    """shelf places a, b, c (parts) and a drawer sub-assembly; drawer places handle and rail."""
    return _import(
        "shelf",
        [
            _part("shelf", "Shelf", [_occ("a", "pa"), _occ("b", "pa"), _occ("c", "pa"), _occ("dr", "drawer")]),
            _part("drawer", "Drawer", [_occ("handle", "pa"), _occ("rail", "pa")]),
            _part("pa", "Bolt"),
        ],
    )


def _create(part_id, name, ids=(), expect=201):
    response = client.post(f"/document/parts/{part_id}/tree-folders", json={"name": name, "occurrence_ids": list(ids)})
    assert response.status_code == expect, response.text
    return response.json()


def _patch(part_id, folder_id, expect=200, **body):
    response = client.patch(f"/document/parts/{part_id}/tree-folders/{folder_id}", json=body)
    assert response.status_code == expect, response.text
    return response.json()


def _stored(part_id):
    return [(f.name, list(f.occurrence_ids)) for f in get_part_or_404(part_id).tree_folders]


def test_create_rename_members_delete():
    _shelf()
    folder = _create("shelf", "  Fasteners  ", ["c", "a"])
    assert folder["name"] == "Fasteners"  # trimmed
    assert folder["occurrence_ids"] == ["a", "c"]  # the Part's occurrence order
    assert folder["id"]
    second = _create("shelf", "Fasteners", [])  # two folders may share a name; an empty one is allowed
    assert second["id"] != folder["id"]
    assert _patch("shelf", folder["id"], name="Bolts") == {"id": folder["id"], "name": "Bolts", "occurrence_ids": ["a", "c"]}
    assert _patch("shelf", folder["id"], occurrence_ids=["b"])["occurrence_ids"] == ["b"]  # the whole member list
    assert _stored("shelf") == [("Bolts", ["b"]), ("Fasteners", [])]
    assert client.delete(f"/document/parts/shelf/tree-folders/{folder['id']}").status_code == 204
    assert _stored("shelf") == [("Fasteners", [])]
    assert [o.id for o in get_part_or_404("shelf").occurrences] == ["a", "b", "c", "dr"]  # the members stay in the level
    assert client.delete(f"/document/parts/shelf/tree-folders/{folder['id']}").status_code == 404
    assert client.patch("/document/parts/shelf/tree-folders/nope", json={"name": "x"}).status_code == 404
    assert client.post("/document/parts/nope/tree-folders", json={"name": "x"}).status_code == 404


def test_one_folder_per_occurrence():
    _shelf()
    first = _create("shelf", "One", ["a", "b"])
    second = _create("shelf", "Two", ["b", "c"])  # adding b takes it out of One
    assert _stored("shelf") == [("One", ["a"]), ("Two", ["b", "c"])]
    _patch("shelf", first["id"], occurrence_ids=["a", "c"])  # and c out of Two
    assert _stored("shelf") == [("One", ["a", "c"]), ("Two", ["b"])]
    assert second["id"] in {f.id for f in get_part_or_404("shelf").tree_folders}


def test_a_foreign_id_and_a_blank_name_are_refused_and_change_nothing():
    _shelf()
    folder = _create("shelf", "One", ["a"])
    for ids in (["handle"], ["dr/handle"], ["a", "zzz"], ["a#pattern:p:1"]):  # another Part's, a path, unknown, a pattern copy
        response = client.post("/document/parts/shelf/tree-folders", json={"name": "X", "occurrence_ids": ids})
        assert response.status_code == 422, ids
        assert response.json()["detail"]["type"] == "occurrence_not_found"
    for name in ("", "   ", "x" * 81):
        assert client.post("/document/parts/shelf/tree-folders", json={"name": name}).status_code == 422, name
    assert _create("shelf", "y" * 80)["name"] == "y" * 80  # at most 80 characters
    before = _stored("shelf")
    # A PATCH with a good name and a bad member list changes neither.
    assert client.patch(f"/document/parts/shelf/tree-folders/{folder['id']}", json={"name": "Renamed", "occurrence_ids": ["zzz"]}).status_code == 422
    assert client.patch(f"/document/parts/shelf/tree-folders/{folder['id']}", json={"name": " ", "occurrence_ids": ["b"]}).status_code == 422
    assert _stored("shelf") == before


def test_deleting_an_occurrence_takes_it_out_of_its_folder():
    _shelf()
    _create("shelf", "One", ["a", "b"])
    assert client.delete("/document/parts/shelf/occurrences/a").status_code == 204
    assert _stored("shelf") == [("One", ["b"])]
    assert client.delete("/document/parts/shelf/occurrences/b").status_code == 204
    assert _stored("shelf") == [("One", [])]  # the folder stays, empty
    assert _tree("shelf")["folders"][0]["occurrence_ids"] == []


def test_the_tree_answer_carries_folders_on_the_root_a_nested_level_and_a_part():
    _shelf()
    root_folder = _create("shelf", "Bolts", ["c", "a"])
    nested = _create("drawer", "Hardware", ["rail"])
    tree = _tree("shelf")
    assert tree["folders"] == [{"id": root_folder["id"], "name": "Bolts", "occurrence_ids": ["a", "c"]}]
    by_id = {n["occurrence_id"]: n for n in tree["children"]}
    assert by_id["dr"]["folders"] == [{"id": nested["id"], "name": "Hardware", "occurrence_ids": ["rail"]}]
    assert by_id["a"]["folders"] == []  # a part node
    assert all(child["folders"] == [] for child in by_id["dr"]["children"])
    assert _tree("pa")["folders"] == []  # a part on its own
    # The status walk fills them the same way.
    assert _tree("shelf", status="true")["folders"] == tree["folders"]


def test_the_answer_leaves_out_ids_that_are_no_longer_occurrences():
    """The store keeps the rule, but the answer does not rely on it: a member id that is gone (or in an earlier folder) is not listed."""
    _shelf()
    _create("shelf", "One", ["a"])
    _create("shelf", "Two", ["b"])
    part = get_part_or_404("shelf")
    part.tree_folders[0].occurrence_ids = ["gone", "c", "a"]
    part.tree_folders[1].occurrence_ids = ["a", "b"]
    assert [f["occurrence_ids"] for f in _tree("shelf")["folders"]] == [["a", "c"], ["b"]]


def test_a_missing_part_node_has_no_folders():
    _import("root", [_part("root", "Root", [_occ("gone", None, external_ref="parts/gone.didsa")])])
    tree = _tree("root")
    assert tree["children"][0]["kind"] == "missing"
    assert tree["children"][0]["folders"] == []


def test_native_round_trip():
    _shelf()
    _create("shelf", "Bolts", ["c", "a"])
    _create("shelf", "Empty")
    _create("drawer", "Hardware", ["rail"])
    exported = client.get("/document/export/native").json()
    parts = {p["id"]: p for p in exported["document"]["parts"]}
    assert [(f["name"], f["occurrence_ids"]) for f in parts["shelf"]["tree_folders"]] == [("Bolts", ["a", "c"]), ("Empty", [])]
    assert "tree_folders" not in parts["pa"]  # left out when empty
    raw = client.get("/document/export/native").content
    assert client.post("/document/import/native", json=json.loads(raw)).status_code == 200
    assert client.get("/document/export/native").content == raw
    assert _stored("drawer") == [("Hardware", ["rail"])]


def test_a_hand_edited_file_is_read_forgivingly():
    """An id that is not an occurrence of the Part, or is already in an earlier folder, is dropped on load; an entry without an id is
    skipped, as is a second folder with an id already used; a member list that is not a list, or members that are not strings, read as
    nothing. The rest loads (no 500)."""
    parts = [
        {**_part("shelf", "Shelf", [_occ("a", "pa"), _occ("b", "pa")]), "tree_folders": [
            {"id": "f1", "name": "One", "occurrence_ids": ["b", "zzz", "a"]},
            {"id": "f2", "name": "Two", "occurrence_ids": ["a"]},
            {"name": "No id", "occurrence_ids": ["b"]},
            {"id": "f1", "name": "Same id", "occurrence_ids": []},
            {"id": "f3", "name": "Not a list", "occurrence_ids": 5},
            {"id": "f4", "name": "Odd members", "occurrence_ids": [["a"], {"b": 1}, 7]},
            {"id": "", "name": "Empty id", "occurrence_ids": []},
            {"id": "f5", "name": ["A"], "occurrence_ids": []},
        ]},
        _part("pa", "Bolt"),
    ]  # fmt: skip
    _import("shelf", parts)
    assert _stored("shelf") == [("One", ["b", "a"]), ("Two", []), ("Not a list", []), ("Odd members", []), ("Folder", [])]  # D1-5
    assert [f["occurrence_ids"] for f in _tree("shelf")["folders"]] == [["a", "b"], [], [], [], []]


def test_a_file_from_before_d1_loads_unchanged():
    """A native file written before user folders existed (DIDSA-VR's gear-train demo, committed here) loads with no folders, and
    writing it back adds no `tree_folders` key, so an older client reading it sees nothing new."""
    raw = json.loads((DATA / "gear_train_demo_current.didsa").read_text())
    assert all("tree_folders" not in p for p in raw["document"]["parts"])
    assert client.post("/document/import/native", json=raw).status_code == 200
    exported = client.get("/document/export/native").json()
    assert all("tree_folders" not in p for p in exported["document"]["parts"])
    assert all(get_part_or_404(p["id"]).tree_folders == [] for p in raw["document"]["parts"])
    assert _tree(raw["document"]["root_part_id"])["folders"] == []


def test_the_undo_of_a_delete_puts_the_occurrence_back_in_its_folder():
    """Manager review 1: `POST /parts/{id}/occurrences` (a delete's undo, keeping the id) takes `folder_id`; without it the occurrence
    comes back loose, as before. A folder deleted since (or "") is ignored: the occurrence is still restored, loose (medium review)."""
    _shelf()
    folder = _create("shelf", "Fasteners", ["a", "b"])
    restore = {**_occ("a", "pa"), "folder_id": folder["id"]}
    assert client.delete("/document/parts/shelf/occurrences/a").status_code == 204
    assert _stored("shelf") == [("Fasteners", ["b"])]
    assert client.post("/document/parts/shelf/occurrences", json=restore).status_code == 201
    assert _stored("shelf") == [("Fasteners", ["b", "a"])]  # the Part's occurrence order: a is appended last
    assert _tree("shelf")["folders"][0]["occurrence_ids"] == ["b", "a"]
    assert client.delete("/document/parts/shelf/occurrences/c").status_code == 204
    assert client.post("/document/parts/shelf/occurrences", json=_occ("c", "pa")).status_code == 201
    assert _stored("shelf") == [("Fasteners", ["b", "a"])]  # no folder_id: loose
    for gone in ("nope", ""):
        assert client.delete("/document/parts/shelf/occurrences/c").status_code == 204
        assert client.post("/document/parts/shelf/occurrences", json={**_occ("c", "pa"), "folder_id": gone}).status_code == 201
        assert "c" in [o.id for o in get_part_or_404("shelf").occurrences]
        assert _stored("shelf") == [("Fasteners", ["b", "a"])]


def test_a_load_mends_folder_ids_and_names_the_calls_would_refuse():
    """D1-5 (14.8): a row key is built from a folder's id (spec 8), so an id holding `#` or `/` gets a new one on load; a name is
    trimmed and cut to 80 code points, and a blank one reads "Folder"."""
    parts = [
        {**_part("shelf", "Shelf", [_occ("a", "pa"), _occ("b", "pa")]), "tree_folders": [
            {"id": "f#1", "name": "  Hash  ", "occurrence_ids": ["a"]},
            {"id": "f/2", "name": "x" * 90, "occurrence_ids": ["b"]},
            {"id": "f3", "name": "   ", "occurrence_ids": []},
        ]},
        _part("pa", "Bolt"),
    ]  # fmt: skip
    _import("shelf", parts)
    folders = get_part_or_404("shelf").tree_folders
    assert [(f.name, f.occurrence_ids) for f in folders] == [("Hash", ["a"]), ("x" * 80, ["b"]), ("Folder", [])]
    assert all("#" not in f.id and "/" not in f.id for f in folders) and folders[2].id == "f3"
    assert len({f.id for f in folders}) == 3


def test_a_folder_on_a_part_with_no_occurrences_is_refused():
    """D1-6 (14.8): the tree answers no folders for a Part that places nothing, so one made there would never show."""
    _shelf()
    response = client.post("/document/parts/pa/tree-folders", json={"name": "Never shown"})
    assert response.status_code == 422 and response.json()["detail"]["type"] == "not_assembly"
    assert get_part_or_404("pa").tree_folders == []


def test_the_undo_of_a_delete_puts_the_occurrence_back_in_its_place():
    """D1-9 (14.8): `before` on POST occurrences restores the order (and so a folder's place in the level); an id the Part no longer
    has puts it at the end, as before."""
    _shelf()
    _create("shelf", "Pair", ["a", "b"])
    assert client.delete("/document/parts/shelf/occurrences/a").status_code == 204
    body = {"id": "a", "external_ref": "parts/pa.didsa", "resolved_part_id": "pa", "folder_id": None, "before": "b"}
    body["folder_id"] = get_part_or_404("shelf").tree_folders[0].id
    assert client.post("/document/parts/shelf/occurrences", json=body).status_code == 201
    assert [o.id for o in get_part_or_404("shelf").occurrences] == ["a", "b", "c", "dr"]
    assert _stored("shelf") == [("Pair", ["a", "b"])]
    assert client.delete("/document/parts/shelf/occurrences/c").status_code == 204
    restored = {"id": "c", "external_ref": "parts/pa.didsa", "resolved_part_id": "pa", "before": "gone"}
    assert client.post("/document/parts/shelf/occurrences", json=restored).status_code == 201
    assert [o.id for o in get_part_or_404("shelf").occurrences] == ["a", "b", "dr", "c"]
