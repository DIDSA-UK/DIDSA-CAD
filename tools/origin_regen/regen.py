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
    out = json.dumps(data, **_layout(text))
    return out + "\n" if text.endswith("\n") else out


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
    for line in failed:
        print("FAILED " + line, file=sys.stderr)
    return 1 if failed or (args.check and changed) else 0


if __name__ == "__main__":
    sys.exit(main())
