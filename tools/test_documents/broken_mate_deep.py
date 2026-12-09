#!/usr/bin/env python3
"""A test project with a broken mate three levels down (device finding F10; `docs/assembly-tree-overhaul-scope.md` X9).

    python tools/test_documents/broken_mate_deep.py            # (re)writes the project's files
    python tools/test_documents/broken_mate_deep.py --check    # exits 1 if a committed file differs from what this writes

Run it in the backend's environment (pythonocc-core, FastAPI, py-slvs; `backend/environment.yml` plus the patched py-slvs of `backend/third_party/py-slvs/README.md`), from anywhere. It builds the
project in the backend's own in-process app, as the backend tests do, then writes it as the files the client opens: one `.didsa`
per Part, `external_ref`s relative to the project folder, `resolved_part_id` stripped, exactly as Save All writes them
(`client/lib/assembly/assembly_document_client.dart` `savePart`; `docs/save-project-overhaul-scope.md`).

    Rover                      root assembly           mate: Base top face  = Upper bottom face           ok
      Base                     part (fixed)
      Arm                      sub-assembly            mate: Upper top face = Hand bottom face           ok
        Upper                  part (fixed)
        Wrist                  sub-assembly            mate: Hand top face  = Pin bottom face            ok
          Hand                 part (fixed)                  Hand +X face     = Finger -X face            BROKEN
          Finger               part, stored 8 mm off the Hand's +X face
          Pin                  part

Poses are written by hand (exact numbers, no solve), so the files are the same on every machine; ids are made deterministic
(`uuid.uuid4` is replaced by a counter) and every float is rounded to 9 places. Two copies are written: the project for the
owner's devices (`docs/assembly-tree/test-documents/broken-mate-3-deep/`) and the one the backend test loads
(`backend/tests/data/broken_mate_deep/`; the backend's CI image holds `backend/` only, like the assembly tree vectors' copy).
The statuses are read back from the written files before anything is kept (`verify`), so a build that does not give the
intended document fails here.
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import sys
import uuid
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
OUT_DOCS = REPO / "docs" / "assembly-tree" / "test-documents" / "broken-mate-3-deep"
OUT_BACKEND = REPO / "backend" / "tests" / "data" / "broken_mate_deep"
README_NAME = "README.md"
OFF_MM = 8.0  # how far the Finger is stored from the Hand's +X face

os.environ.setdefault("CAD_API_KEY", "test-api-key")
sys.path.insert(0, str(REPO / "backend"))

_counter = [0]


def _deterministic_uuid4() -> uuid.UUID:
    _counter[0] += 1
    return uuid.UUID(int=_counter[0], version=4)


uuid.uuid4 = _deterministic_uuid4  # before the app (and anything that calls `uuid.uuid4()`) is used

from fastapi.testclient import TestClient  # noqa: E402

from app.main import app  # noqa: E402

client = TestClient(app)
client.headers.update({"X-API-Key": os.environ["CAD_API_KEY"]})

# name: (kind, box width and depth in mm). A box is `width` x `width` x `depth`, its corner at the origin, so its faces are at
# z = 0 and z = depth, x = 0 and x = width.
LEAVES = {"Base": (60.0, 10.0), "Upper": (40.0, 30.0), "Hand": (30.0, 10.0), "Finger": (10.0, 10.0), "Pin": (10.0, 20.0)}
ASSEMBLIES = ("Rover", "Arm", "Wrist")
# Each level's occurrences: (occurrence id, the Part it places, translation, fixed). All unrotated.
LEVELS = {
    "Rover": [("base", "Base", (0.0, 0.0, 0.0), True), ("arm", "Arm", (10.0, 10.0, 10.0), False)],  # Upper's bottom (z 0) on Base's top (z 10)
    "Arm": [("upper", "Upper", (0.0, 0.0, 0.0), True), ("wrist", "Wrist", (5.0, 5.0, 30.0), False)],  # Hand's bottom on Upper's top (z 30)
    "Wrist": [
        ("hand", "Hand", (0.0, 0.0, 0.0), True),
        ("pin", "Pin", (10.0, 10.0, 10.0), False),  # Pin's bottom on Hand's top (z 10)
        ("finger", "Finger", (30.0 + OFF_MM, 0.0, 0.0), False),  # Finger's -X face belongs at x 30, on Hand's +X face: stored OFF_MM off it
    ],
}
# Each level's mates: ((occurrence path, leaf Part, face normal), (occurrence path, leaf Part, face normal)); coincident.
MATES = {
    "Rover": [(("base", "Base", (0, 0, 1)), ("arm/upper", "Upper", (0, 0, -1)))],
    "Arm": [(("upper", "Upper", (0, 0, 1)), ("wrist/hand", "Hand", (0, 0, -1)))],
    "Wrist": [
        (("hand", "Hand", (0, 0, 1)), ("pin", "Pin", (0, 0, -1))),
        (("hand", "Hand", (1, 0, 0)), ("finger", "Finger", (-1, 0, 0))),
    ],
}


def _file_for(name: str) -> str:
    return f"{name}.didsa"


def _post(url: str, body: dict, status: int = 201) -> dict:
    response = client.post(url, json=body)
    assert response.status_code == status, (url, response.text)
    return response.json()


def _make_box(name: str, width: float, depth: float) -> dict:
    part = _post("/document/parts", {"name": name})
    sketch = _post(f"/document/parts/{part['id']}/features/sketch", {"plane": "XY"})
    corners = [_post(f"/sketch/sketches/{sketch['sketch_id']}/points", {"x": x, "y": y}) for x, y in [(0, 0), (width, 0), (width, width), (0, width)]]
    for a, b in zip(corners, corners[1:] + corners[:1]):
        _post(f"/sketch/sketches/{sketch['sketch_id']}/lines", {"start_point_id": a["id"], "end_point_id": b["id"]})
    _post(
        f"/document/parts/{part['id']}/extrude-features",
        {"sketch_feature_id": sketch["id"], "extrude_type": "boss", "start_distance": 0.0, "end_distance": depth, "target_body_ids": []},
    )
    mesh = client.get(f"/document/parts/{part['id']}/mesh").json()
    return {"id": part["id"], "body_id": mesh[0]["body_id"]}


def _planar_face(part_id: str, body_id: str, normal: tuple) -> int:
    """The index of the body's planar face with this outward normal, found by measuring each face (the order is not promised)."""
    for index in range(12):
        result = client.post(f"/document/parts/{part_id}/measure", json={"refs": [{"body_id": body_id, "shape_type": "face", "index": index}]}).json()
        if result.get("normal") is not None and all(abs(a - b) < 1e-6 for a, b in zip(result["normal"], normal)):
            return index
    raise AssertionError(f"no planar face with normal {normal} on {part_id}")


def _occurrence(id_: str, part: dict, ref_name: str, translation: tuple, fixed: bool) -> dict:
    return {
        "id": id_,
        "external_ref": _file_for(ref_name),
        "resolved_part_id": part["id"],
        "ref_part_id": part["id"],
        "name_override": None,
        "transform": {"translation": list(translation), "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": 0.0},
        "suppressed": False,
        "hidden": False,
        "fixed": fixed,
        "color": None,
    }


def _rounded(value):
    """Every float to 9 places (and no negative zero), so the files do not depend on the last bits of a platform's arithmetic."""
    if isinstance(value, float):
        rounded = round(value, 9)
        return 0.0 if rounded == 0 else rounded
    if isinstance(value, list):
        return [_rounded(v) for v in value]
    if isinstance(value, dict):
        return {k: _rounded(v) for k, v in value.items()}
    return value


def _strip_session_ids(payload: dict) -> dict:
    """What `stripSessionResolvedIds` does: an occurrence with an `external_ref` is saved without `resolved_part_id`."""
    payload = copy.deepcopy(payload)
    for part in payload["document"]["parts"]:
        for occurrence in part["occurrences"]:
            if occurrence.get("external_ref") is not None:
                occurrence.pop("resolved_part_id", None)
    return payload


def build() -> dict[str, dict]:
    """The project as {file name: file content (a dict)}. Leaves the backend's session holding the project."""
    leaves = {name: _make_box(name, *size) for name, size in LEAVES.items()}
    assemblies = {name: _post("/document/parts", {"name": name}) for name in ASSEMBLIES}
    parts_by_name = {**leaves, **assemblies}

    exports = {name: client.get("/document/export/native", params={"part_id": part["id"]}).json() for name, part in parts_by_name.items()}
    part_dicts = {name: export["document"]["parts"][0] for name, export in exports.items()}
    for level, rows in LEVELS.items():
        part_dicts[level]["occurrences"] = [_occurrence(oid, parts_by_name[child], child, translation, fixed) for oid, child, translation, fixed in rows]
    payload = {
        "schema_version": exports["Rover"]["schema_version"],
        "document": {"id": "broken-mate-3-deep", "root_part_id": assemblies["Rover"]["id"], "parts": [part_dicts[n] for n in parts_by_name]},
        "sketches": [s for export in exports.values() for s in export["sketches"]],
    }
    assert client.post("/document/import/native", json=payload).status_code == 200

    def face(path: str, leaf: str, normal: tuple) -> dict:
        part = leaves[leaf]
        return {"occurrence_id": path, "subshape_ref": {"body_id": part["body_id"], "shape_type": "face", "index": _planar_face(part["id"], part["body_id"], normal)}}

    for level, mates in MATES.items():
        for first, second in mates:
            _post(f"/document/parts/{assemblies[level]['id']}/mates", {"type": "coincident", "references": [face(*first), face(*second)]})

    files: dict[str, dict] = {}
    for name, part in parts_by_name.items():
        exported = client.get("/document/export/native", params={"part_id": part["id"]}).json()
        exported["document"]["id"] = f"broken-mate-3-deep:{name}"
        files[_file_for(name)] = _rounded(_strip_session_ids(exported))
    return files


def serialise(content: dict) -> str:
    return json.dumps(content, indent=2, sort_keys=True) + "\n"


def compose(files: dict[str, dict]) -> dict:
    """The one native payload the client composes from the files (each occurrence's resolved id put back from the file its `external_ref` names), for `verify` and the test."""
    by_path = {path: content["document"]["parts"][0] for path, content in files.items()}
    parts, sketches = [], []
    for content in files.values():
        part = copy.deepcopy(content["document"]["parts"][0])
        for occurrence in part["occurrences"]:
            occurrence["resolved_part_id"] = by_path[occurrence["external_ref"]]["id"]
            assert occurrence["ref_part_id"] == occurrence["resolved_part_id"], occurrence["id"]  # the client also looks a file up by this id
        parts.append(part)
        sketches.extend(content["sketches"])
    root = next(content["document"]["root_part_id"] for path, content in files.items() if path == _file_for("Rover"))
    return {"schema_version": next(iter(files.values()))["schema_version"], "document": {"id": "composed", "root_part_id": root, "parts": parts}, "sketches": sketches}


def verify(files: dict[str, dict]) -> None:
    """Opens the written files in the backend and checks the intended statuses; raises when they are not those."""
    payload = compose(files)
    assert client.post("/document/import/native", json=payload).status_code == 200
    root = payload["document"]["root_part_id"]
    tree = client.get(f"/document/parts/{root}/assembly-tree", params={"status": "true"}).json()
    nodes = {"Rover": tree, "Arm": tree["children"][1], "Wrist": tree["children"][1]["children"][1]}
    for name, node in nodes.items():
        statuses = sorted(m["status"] for m in client.get(f"/document/parts/{node.get('resolved_part_id') or node['part_id']}/mates").json())
        want = ["broken", "ok"] if name == "Wrist" else ["ok"]
        assert statuses == want, (name, statuses)
        assert node["problems"]["broken"] == 1, (name, node["problems"])


README = """# Broken mate, three levels down (X9, finding F10)

A small project for checking the assembly tree's problem roll-up and the Mates folders on a real device: one mate is `broken`
three levels below the root, and each of the three assemblies has an `ok` mate (Wrist has both kinds), so the folders show `ok` and
`broken` side by side.
Written by `tools/test_documents/broken_mate_deep.py` (run it in the backend's environment; `--check` fails when these files
differ from what it writes). Never edit the `.didsa` files by hand. The backend test `test_broken_mate_deep_document.py` loads a
copy of them and asserts what is listed below.

```
Rover (root assembly)                     mate: Base top = Upper bottom                    ok
  Base                                    part, fixed
  Arm (sub-assembly)                      mate: Upper top = Hand bottom                    ok
    Upper                                 part, fixed
    Wrist (sub-assembly)                  mate: Hand top = Pin bottom                      ok
      Hand                                part, fixed                                      mate: Hand +X face = Finger -X face
      Finger                              part, stored 8 mm off the Hand's +X face         BROKEN
      Pin                                 part
```

Eight files, one `.didsa` per Part, with the `external_ref`s relative to the project folder, as Save All writes them:
`Rover.didsa` (open this one), `Arm.didsa`, `Wrist.didsa`, `Base.didsa`, `Upper.didsa`, `Hand.didsa`, `Finger.didsa`, `Pin.didsa`.

## Put it on a device

- **DeX / desktop:** copy this whole folder's eight `.didsa` files (not this README) into one empty folder. In the app use
  *File > Open...*, and choose `Rover.didsa` in it.
- **Phone, as a project folder:** copy the same eight files into one folder on the phone's storage (for example under Documents),
  open the app, *File > Open...*, grant that folder when asked, and choose `Rover.didsa`.
- **As a server project:** open it from a folder first (as above), then *File > Copy this project to cloud storage...* (shown
  when a server is configured), and open it from the server's list on the other device.

Open `Rover.didsa`, not another file: only the root's file pulls the others in. Do not save the project over these files.

## What the check should show (C2's broken-mate check)

Open the tree (the tree button on a phone, the tree panel on desktop). What the backend answers for this project is fixed (the
backend test asserts it); how each client draws it is what you are checking (spec section 6, the bubble rules).

| Level | Its Mates folder | Rolled-up `problems.broken` (on the row while it is collapsed) |
|---|---|---|
| Rover (the root) | one mate, `ok` | 1 |
| Arm | one mate, `ok` | 1 (from Wrist) |
| Wrist | two mates: Hand to Pin `ok`, Hand to Finger **broken** | 1 |

- Collapsed, the `Arm` row (and `Wrist`, once Arm is open) shows a **1 error** bubble: the broken mate is below it.
- Open, a level's own mates are on its Mates folder, so only **Wrist's Mates folder** carries the error bubble; the folders above
  it show none.
- The root counts the broken mate **once**, not once per level.
- In the viewport the Finger sits 8 mm away from the Hand's +X face and nothing else is off. Moving the Finger so that it
  solves pulls it to the Hand and the mate turns `ok` (do not save that).

If the numbers differ, the files were probably edited or re-saved: copy the eight files in again.
"""


def outputs(files: dict[str, dict]) -> dict[Path, str]:
    """Every file written, by path, for both copies."""
    written: dict[Path, str] = {}
    for directory in (OUT_DOCS, OUT_BACKEND):
        for path, content in files.items():
            written[directory / path] = serialise(content)
    written[OUT_DOCS / README_NAME] = README
    return written


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--check", action="store_true", help="exit 1 if a committed file differs from what this writes")
    args = parser.parse_args()
    files = build()
    verify(files)
    written = outputs(files)
    if args.check:
        bad = [str(p.relative_to(REPO)) for p, text in written.items() if not p.exists() or p.read_text() != text]
        for directory in (OUT_DOCS, OUT_BACKEND):
            bad += [str(p.relative_to(REPO)) for p in directory.glob("*.didsa") if p not in written]
        if bad:
            print("differs from what the script writes (regenerate with: python tools/test_documents/broken_mate_deep.py):", *bad, sep="\n  ")
            return 1
        print(f"ok: {len(written)} files match")
        return 0
    for directory in (OUT_DOCS, OUT_BACKEND):
        directory.mkdir(parents=True, exist_ok=True)
        for stale in directory.glob("*.didsa"):
            stale.unlink()
    for path, text in written.items():
        path.write_text(text)
    print(f"wrote {len(written)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
