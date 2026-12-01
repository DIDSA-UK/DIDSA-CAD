"""Test document X9 (`docs/assembly-tree-overhaul-scope.md` 13.6; finding F10): a project with a broken mate three levels down,
written by `tools/test_documents/broken_mate_deep.py` as the files the client opens (one `.didsa` per Part, relative `external_ref`s).

`tests/data/broken_mate_deep/` is the generator's copy for this test (the CI image holds `backend/` only); when the repository's
`docs/` is there too, the owner's copy must be byte for byte the same. The files are composed the way the client composes a project
(each occurrence's `resolved_part_id` put back from its `external_ref`), opened, and the `assembly-tree` answer is read with status:
the broken mate sits in Wrist's listing, and the roll-up carries it up through Arm to Rover, counted once.

Needs the real pythonocc-core environment: the mates' status is measured on real faces."""

import json
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
client.headers.update({"X-API-Key": TEST_API_KEY})

PROJECT = Path(__file__).parent / "data" / "broken_mate_deep"
DOCS_COPY = Path(__file__).resolve().parents[2] / "docs" / "assembly-tree" / "test-documents" / "broken-mate-3-deep"
NAMES = ["Arm", "Base", "Finger", "Hand", "Pin", "Rover", "Upper", "Wrist"]
OFF_MM = 8.0


def _files() -> dict:
    return {path.name: json.loads(path.read_text()) for path in sorted(PROJECT.glob("*.didsa"))}


def _compose(files: dict) -> dict:
    """One native payload from the project's files, as the client's composer does it: a file's Part is the one the other files'
    `external_ref`s name, so each occurrence gets its `resolved_part_id` from the file it points to."""
    part_by_path = {path: content["document"]["parts"][0] for path, content in files.items()}
    parts, sketches = [], []
    for content in files.values():
        part = json.loads(json.dumps(content["document"]["parts"][0]))
        for occurrence in part["occurrences"]:
            occurrence["resolved_part_id"] = part_by_path[occurrence["external_ref"]]["id"]
        parts.append(part)
        sketches.extend(content["sketches"])
    root = files["Rover.didsa"]["document"]["root_part_id"]
    return {"schema_version": files["Rover.didsa"]["schema_version"], "document": {"id": "x9", "root_part_id": root, "parts": parts}, "sketches": sketches}


@pytest.fixture
def opened():
    files = _files()
    payload = _compose(files)
    assert client.post("/document/import/native", json=payload).status_code == 200
    root = payload["document"]["root_part_id"]
    response = client.get(f"/document/parts/{root}/assembly-tree", params={"status": "true"})
    assert response.status_code == 200, response.text
    return files, root, response.json()


def _by_id(node):
    return {child["occurrence_id"]: child for child in node["children"]}


def test_the_files_are_what_save_all_writes():
    files = _files()
    assert sorted(path[: -len(".didsa")] for path in files) == NAMES
    for path, content in files.items():
        assert list(content) == sorted(content)  # keys sorted: the generator's own output
        (part,) = content["document"]["parts"]
        assert content["document"]["root_part_id"] == part["id"] and path == f"{part['name']}.didsa"
        for occurrence in part["occurrences"]:
            assert occurrence["external_ref"] in files  # relative to the project folder, and the file is there
            assert "resolved_part_id" not in occurrence  # session ids are not saved
            assert occurrence["ref_part_id"] == files[occurrence["external_ref"]]["document"]["root_part_id"]
    assert [p["name"] for p in (files[f"{n}.didsa"]["document"]["parts"][0] for n in ("Rover", "Arm", "Wrist"))] == ["Rover", "Arm", "Wrist"]


def test_the_owners_copy_is_the_same_files():
    if not DOCS_COPY.is_dir():
        pytest.skip("docs/ is not part of this checkout (the backend's CI image holds backend/ only)")
    for path in PROJECT.glob("*.didsa"):
        assert (DOCS_COPY / path.name).read_bytes() == path.read_bytes(), path.name
    assert sorted(p.name for p in DOCS_COPY.glob("*.didsa")) == sorted(p.name for p in PROJECT.glob("*.didsa"))


def test_the_tree_is_three_assembly_levels_deep(opened):
    _files_, root, tree = opened
    assert (tree["part_name"], tree["kind"], tree["status_included"], tree["status_failed"]) == ("Rover", "assembly", True, False)
    assert [c["occurrence_id"] for c in tree["children"]] == ["base", "arm"]
    arm = _by_id(tree)["arm"]
    assert (arm["part_name"], arm["kind"], [c["occurrence_id"] for c in arm["children"]]) == ("Arm", "assembly", ["upper", "wrist"])
    wrist = _by_id(arm)["wrist"]
    assert (wrist["part_name"], wrist["kind"], [c["occurrence_id"] for c in wrist["children"]]) == ("Wrist", "assembly", ["hand", "pin", "finger"])
    assert [c["kind"] for c in wrist["children"]] == ["part"] * 3
    assert wrist["path"] == ["arm", "wrist"] and not tree["truncated"]


def test_problems_roll_up_to_every_level_once(opened):
    _files_, _root, tree = opened
    arm = _by_id(tree)["arm"]
    wrist = _by_id(arm)["wrist"]
    one_broken = {"missing": 0, "cycles": 0, "broken": 1, "over_constrained": 0, "near": 0}
    assert tree["problems"] == arm["problems"] == wrist["problems"] == one_broken
    # the levels' own mates: only Wrist's level has the broken one
    assert (tree["mates"]["count"], tree["mates"]["broken"], tree["mates"]["near"]) == (1, 0, 0)
    assert (arm["mates"]["count"], arm["mates"]["broken"], arm["mates"]["near"]) == (1, 0, 0)
    assert (wrist["mates"]["count"], wrist["mates"]["broken"], wrist["mates"]["near"]) == (2, 1, 0)
    # parts have no problems of their own
    assert all(c["problems"] is None for c in wrist["children"])


def test_the_broken_mate_is_in_wrists_listing_and_touches_hand_and_finger(opened):
    _files_, _root, tree = opened
    wrist = _by_id(_by_id(tree)["arm"])["wrist"]
    mates = client.get(f"/document/parts/{wrist['resolved_part_id']}/mates").json()
    assert sorted(m["status"] for m in mates) == ["broken", "ok"]
    broken = next(m for m in mates if m["status"] == "broken")
    assert sorted(r["occurrence_id"] for r in broken["references"]) == ["finger", "hand"]
    ok = next(m for m in mates if m["status"] == "ok")
    assert sorted(r["occurrence_id"] for r in ok["references"]) == ["hand", "pin"]
    rows = _by_id(wrist)
    assert (rows["hand"]["constraint"]["broken_mates"], rows["finger"]["constraint"]["broken_mates"], rows["pin"]["constraint"]["broken_mates"]) == (1, 1, 0)


def test_one_ok_mate_at_each_level_above(opened):
    _files_, _root, tree = opened
    arm = _by_id(tree)["arm"]
    for level_id in (tree["part_id"], arm["resolved_part_id"]):
        mates = client.get(f"/document/parts/{level_id}/mates").json()
        assert [m["status"] for m in mates] == ["ok"], level_id


def test_the_case_bites_the_finger_is_off_the_hand_by_the_stored_gap():
    """The mate is broken because of the Finger's stored pose, nothing else: put it back on the Hand's face and every mate reads ok."""
    files = _files()
    wrist = files["Wrist.didsa"]["document"]["parts"][0]
    finger = next(o for o in wrist["occurrences"] if o["id"] == "finger")
    assert finger["transform"]["translation"] == [30.0 + OFF_MM, 0.0, 0.0]
    finger["transform"]["translation"] = [30.0, 0.0, 0.0]
    payload = _compose(files)
    assert client.post("/document/import/native", json=payload).status_code == 200
    mates = client.get(f"/document/parts/{wrist['id']}/mates").json()
    assert [m["status"] for m in mates] == ["ok", "ok"]
