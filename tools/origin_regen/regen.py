"""Regenerates every committed native document for native format version 2 (the origin, `docs/origin-scope.md` sections 4.4 and 12).

Throwaway by design (the owner decision on file compatibility, 3 Dec 2026): it is NOT a loader path - the backend still refuses any
other `schema_version` - and it is deleted by O5a's cleanup. It is committed so the second of O1 and P4-II, and O2, can rerun it on the
other's outputs. Run from anywhere, with the backend's Python (`source /opt/tools/env.sh`):

    $CAD_PY tools/origin_regen/regen.py            # rewrite the files in place
    $CAD_PY tools/origin_regen/regen.py --check    # exit 1 if any file would change

For each file: read it; if it is version 1, set version 2 and rewrite the keys version 2 changed (a Revolve's / Revolve surface's
`axis_ref` Sketch Line becomes `axis: {fixed_axis: null, edge_ref: null, face_ref: null, sketch_line_ref: ...}`; a Part's
`hidden_reference_planes` (or the older `reference_planes_hidden` bool) becomes `hidden_origin_items`; a Pattern's `direction_1` /
`direction_2` / `axis`, a Surface's and a Move Face's `direction_ref` and a Move Body's `rotation_axis` gain the `AxisRef` keys they
lacked, null). Then the result must import into the backend (`native_format.import_native`), or the file is reported and left alone
(exit 1). The written file keeps the file's own layout: compact (the clients' saves), or indented by the same number of spaces.

Deviation from the scope's "import, export, commit the export": the backend's export of these files also rewrites what is not the
format change (it adds every default key, renumbers sketch items, re-resolves `resolved_part_id`, re-derives mates' branches, drops
empty scene `section_planes`), so only the changed keys are rewritten here; the import is the check that the backend reads the result.

Not handled here, rerun their own generators after this: `tools/test_documents/broken_mate_deep.py` (the broken-mate files in
`docs/assembly-tree/test-documents/broken-mate-3-deep/` and `backend/tests/data/broken_mate_deep/`) and
`tools/assembly_tree_vectors/generate.py` (`backend/tests/data/assembly_tree_rollup_vectors.json`). Inline documents in code (tests that
write `"schema_version": 1`) were changed by hand to use the constant or the literal 2.

O2 (`docs/origin-scope.md` section 5 and section 12): the pass then runs the sketch refresh, which places every sketch's origin Point at the part
origin projected onto its plane and makes its world axis lines (`place_sketch_origins`): the file is imported into the backend's stores, every
part's features are listed (that is the refresh), and the refreshed sketches are spliced back into the file's own JSON: moved Points take their
new coordinates, new Points, entities and constraints are appended, `world_axis_lines` is added. Before the refresh, a sketch whose old origin is
not where the part origin projects keeps its shape: everything that named the old origin Point (a constraint, or an entity's end) names a new
Point at the old origin's place instead, held by a Fixed constraint (section 12). `--kept` lists the sketches where that was done.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

CAD_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(CAD_ROOT / "backend"))

from app.document.native_format import SCHEMA_VERSION, import_native  # noqa: E402

# The files of `docs/origin-scope.md` section 12, by repo, as globs from the repo's root.
CAD_FILES = (
    "backend/tests/data/*.didsa",
    "backend/tests/data/*.DIDSAprt",
    "backend/tests/data/mitred_frame_member.didsa.json",
    "backend/tests/data/bug_report_2026_12_03/*.didsa",
    "backend/tests/data/frame_ai_test/*",
    "backend/tests/data/table_top_frame/*.didsa",
    "client/test/data/*.didsa",
    "client/test/fixtures/*.DIDSAprt",
    "tools/ai_eval/fixtures/plt-platform-6m-25t/*.didsa",
)
VR_FILES = (
    "assembly.didsa",
    "demo/assemblies/*/*.didsa",
    "demo/assemblies/*/*.DIDSAprt",
    "tests/data/*.didsa",
    "tests/fixtures/*.didsa",
    "tests/fixtures/*.DIDSAprt",
)

_AXIS_KEYS = ("fixed_axis", "edge_ref", "face_ref", "sketch_line_ref")
_PLANE_IDS = ("XY", "XZ", "YZ")


# The `AxisRef` fields of version 2 that were a `PatternDirectionRef` / `PatternAxisRef` in version 1, by feature type.
_AXIS_FIELDS = {
    "pattern": ("direction_1", "direction_2", "axis"),
    "surface": ("direction_ref",),
    "move_face": ("direction_ref",),
    "move_body": ("rotation_axis",),
}


def _axis_dict(old: dict) -> dict:
    return {key: old.get(key) for key in _AXIS_KEYS}


def to_version_2(data: dict) -> dict:
    """The version 1 -> 2 key changes (section 4.4), in place."""
    data["schema_version"] = SCHEMA_VERSION
    for part in (data.get("document") or {}).get("parts") or []:
        for feature in part.get("features") or []:
            kind = feature.get("type")
            if kind in ("revolve", "revolve_surface") and "axis_ref" in feature and "axis" not in feature:
                line = feature.pop("axis_ref")
                # `axis` where `axis_ref` was, so the key order (and the diff) stays as small as it can.
                rebuilt = {}
                for key, value in feature.items():
                    rebuilt[key] = value
                    if key == "sketch_feature_id":
                        rebuilt["axis"] = _axis_dict({"sketch_line_ref": line})
                rebuilt.setdefault("axis", _axis_dict({"sketch_line_ref": line}))
                feature.clear()
                feature.update(rebuilt)
            for field in _AXIS_FIELDS.get(kind, ()):
                if isinstance(feature.get(field), dict):
                    feature[field] = _axis_dict(feature[field])
        if "hidden_origin_items" not in part:
            planes = part.pop("hidden_reference_planes", None)
            all_hidden = part.pop("reference_planes_hidden", False) is True
            if planes is None and all_hidden:
                planes = list(_PLANE_IDS)
            hidden = [plane for plane in _PLANE_IDS if plane in (planes or [])]
            if hidden:
                part["hidden_origin_items"] = hidden
    return data


def _layout(text: str) -> dict:
    """`json.dumps` arguments that reproduce the file's own layout: compact, or its indent. Keys keep the file's order (new axis keys go in
    `_AXIS_KEYS` order); a key-sorted file is not detected or re-sorted."""
    lines = text.split("\n", 2)
    if len(lines) < 2 or not lines[1].strip():
        return {"separators": (",", ":"), "ensure_ascii": False}
    indent = len(lines[1]) - len(lines[1].lstrip(" "))
    return {"indent": indent, "ensure_ascii": False}


def regenerate(path: Path) -> str:
    """The file's new text (version 2). Raises when the backend cannot import it."""
    text = path.read_text(encoding="utf-8")
    data = json.loads(text)
    if data.get("schema_version") != SCHEMA_VERSION:
        data = to_version_2(data)
    import_native(json.loads(json.dumps(data)))  # the check: raises when the backend cannot read it
    data = place_sketch_origins(data, path)
    out = json.dumps(data, **_layout(text))
    return out + "\n" if text.endswith("\n") else out


# The sketches whose shape the O2 pass kept (section 12), as "path: sketch id (what was moved to the Fixed Point)", for the PR.
KEPT: list[str] = []
# Below this a coordinate counts as unchanged (the refresh's re-solve leaves round-off on Points it did not mean to move).
_MOVED = 1e-9


def _renamed(value, old: str, new: str):
    """`value` (a dataclass field: an id, a list of ids, or anything else) with `old` replaced by `new`."""
    if value == old:
        return new
    if isinstance(value, list) and old in value:
        return [new if item == old else item for item in value]
    if isinstance(value, tuple) and old in value:
        return tuple(new if item == old else item for item in value)
    return value


def _keep_shape(sketch) -> tuple[str, str] | None:
    """Section 12: points everything that names `sketch`'s origin Point at a new Point in the origin's place, held by a Fixed constraint, so the
    refresh's move of the origin Point carries nothing. Returns (the new Point's id, what was moved), or None when nothing named the origin."""
    import dataclasses
    import uuid

    from app.sketch.models import FixedConstraint, Point

    origin_id = sketch.origin_point_id
    origin = sketch.points[origin_id]
    named = []
    for collection, label in ((sketch.constraints, "constraint"), (sketch.entities, "entity")):
        for item_id, item in list(collection.items()):
            if not dataclasses.is_dataclass(item) or isinstance(item, FixedConstraint):
                continue
            changes = {f.name: _renamed(getattr(item, f.name), origin_id, "") for f in dataclasses.fields(item) if f.name != "id"}
            if any(changes[name] != getattr(item, name) for name in changes):
                named.append((collection, item_id, item, label))
    if not named:
        return None
    # Stable ids, so a rerun of this script (or of O2's pass by P4-II) writes the same file.
    anchor_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"didsa-origin-regen/{sketch.id}/old-origin"))
    sketch.points[anchor_id] = Point(id=anchor_id, x=origin.x, y=origin.y)
    for collection, item_id, item, _ in named:
        changes = {f.name: _renamed(getattr(item, f.name), origin_id, anchor_id) for f in dataclasses.fields(item) if f.name != "id"}
        collection[item_id] = dataclasses.replace(item, **{k: v for k, v in changes.items() if v != getattr(item, k)})
    fixed_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"didsa-origin-regen/{sketch.id}/old-origin-fixed"))
    sketch.constraints[fixed_id] = FixedConstraint(id=fixed_id, fixed_point_ids=[anchor_id])
    counts: dict[str, int] = {}
    for _, _, item, label in named:
        kind = f"{label} {type(item).__name__}"
        counts[kind] = counts.get(kind, 0) + 1
    return anchor_id, ", ".join(f"{n} {kind}" for kind, n in sorted(counts.items()))


def _splice_list(old: list, new: list, renamed_ids: dict[str, str], *, points: bool = False) -> list:
    """`old` (a sketch's `points` / `entities` / `constraints` in the file) brought up to `new` (the backend's export of the refreshed sketch),
    changing only what the refresh changed: an item gone from `new` is dropped; a Point that moved takes its new x / y; a key whose value was a
    renamed id takes the new id; an item new in `new` is appended, in `new`'s order."""
    by_id = {item["id"]: item for item in new}
    out = []
    for item in old:
        fresh = by_id.get(item["id"])
        if fresh is None:
            continue
        if points:
            if abs(fresh["x"] - item["x"]) > _MOVED or abs(fresh["y"] - item["y"]) > _MOVED:
                item = {**item, "x": fresh["x"], "y": fresh["y"]}
        else:
            for key, value in list(item.items()):
                if key in fresh and fresh[key] != value and any(_renamed(value, a, b) == fresh[key] for a, b in renamed_ids.items()):
                    item = {**item, key: fresh[key]}
        out.append(item)
    known = {item["id"] for item in old}
    out.extend(item for item in new if item["id"] not in known)
    return out


def place_sketch_origins(data: dict, path: Path | None = None) -> dict:
    """O2's pass (see the module docstring): the refresh's projected origin and world axis lines, spliced into `data` (a version 2 file)."""
    from app.document.models import SketchFeature
    from app.document.native_format import sketch_to_dict
    from app.document.router import _resolved_sketch_basis, list_features
    from app.document.sketch_part_origin import projected_origin
    from app.document.store import replace_document
    from app.sketch.store import replace_all_sketches

    document, sketches = import_native(json.loads(json.dumps(data)))
    replace_document(document)
    replace_all_sketches(sketches)
    renamed: dict[str, dict[str, str]] = {}
    for part in document.parts.values():
        for feature in part.features:
            if not isinstance(feature, SketchFeature):
                continue
            sketch = sketches.get(feature.sketch_id)
            if sketch is None or sketch.origin_point_id not in sketch.points:
                continue
            basis = _resolved_sketch_basis(part, feature)
            if basis is None:
                continue
            u0, v0 = projected_origin(basis)
            origin = sketch.points[sketch.origin_point_id]
            if abs(origin.x - u0) <= _MOVED and abs(origin.y - v0) <= _MOVED:
                continue
            kept = _keep_shape(sketch)
            if kept is not None:
                anchor_id, moved = kept
                renamed[sketch.id] = {sketch.origin_point_id: anchor_id}
                KEPT.append(f"{path}: sketch {sketch.id} ({moved})")
    for part_id in document.parts:
        list_features(part_id)  # the refresh, for every sketch of the part
    for stored in data.get("sketches") or []:
        sketch = sketches.get(stored.get("id"))
        if sketch is None:
            continue
        fresh = sketch_to_dict(sketch)
        ids = renamed.get(sketch.id, {})
        # An older file may name no origin Point (it was made on first use); the refresh made one, which the axis lines start from.
        if stored.get("origin_point_id") != fresh["origin_point_id"]:
            stored["origin_point_id"] = fresh["origin_point_id"]
        for key in ("points", "entities", "constraints"):
            if key in stored:
                stored[key] = _splice_list(stored[key], fresh[key], ids, points=key == "points")
        if "world_axis_lines" in fresh:
            rebuilt = {}
            for key, value in stored.items():
                if key != "world_axis_lines":
                    rebuilt[key] = value
                if key == "origin_point_id":
                    rebuilt["world_axis_lines"] = fresh["world_axis_lines"]
            rebuilt.setdefault("world_axis_lines", fresh["world_axis_lines"])
            stored.clear()
            stored.update(rebuilt)
        for key in ("numbers", "number_counters"):
            if key in stored and stored[key] != fresh.get(key):
                stored[key] = {**stored[key], **{k: v for k, v in fresh.get(key, {}).items() if k not in stored[key] or key == "number_counters"}}
    return data


def files(cad_root: Path, vr_root: Path | None) -> list[Path]:
    found: list[Path] = []
    for root, patterns in ((cad_root, CAD_FILES), (vr_root, VR_FILES)):
        if root is None:
            continue
        for pattern in patterns:
            matches = sorted(p for p in root.glob(pattern) if p.is_file())
            if not matches:
                print(f"no file matches {root.name}/{pattern}", file=sys.stderr)
            found.extend(matches)
    return sorted(set(found))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--check", action="store_true", help="exit 1 if any file would change; write nothing")
    parser.add_argument("--vr", type=Path, default=CAD_ROOT.parent / "DIDSA-VR", help="the DIDSA-VR checkout (default: next to DIDSA-CAD)")
    args = parser.parse_args()
    vr_root = args.vr if args.vr.is_dir() else None
    if vr_root is None:
        print(f"no DIDSA-VR checkout at {args.vr}: its files are skipped", file=sys.stderr)
    changed, failed = [], []
    for path in files(CAD_ROOT, vr_root):
        try:
            new_text = regenerate(path)
        except Exception as error:  # noqa: BLE001 - report every file that does not import, then fail
            failed.append(f"{path}: {type(error).__name__}: {error}")
            continue
        if new_text != path.read_text(encoding="utf-8"):
            changed.append(path)
            if not args.check:
                path.write_text(new_text, encoding="utf-8")
    for path in changed:
        print(("would change " if args.check else "rewrote ") + str(path))
    for line in KEPT:
        print("kept the shape of " + line)
    for line in failed:
        print("FAILED " + line, file=sys.stderr)
    return 1 if failed or (args.check and changed) else 0


if __name__ == "__main__":
    sys.exit(main())
