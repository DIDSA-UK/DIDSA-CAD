"""One-off converter for the owner's own native files: version 1 (before the origin, Dec 2026) to version 2, with the origin's sketch pass.

Recovered from `tools/origin_regen/regen.py` (`git show b2a01e5:tools/origin_regen/regen.py`; deleted in O5a's cleanup) and made to take
paths. It is NOT a loader path: the backend still refuses any `schema_version` but 2 (`native_format.import_native`). Run it with the
backend's Python, from anywhere (`source /opt/tools/env.sh`, or the `didsa` conda environment):

    $CAD_PY tools/origin_convert/convert.py PATH [PATH ...] --out FOLDER
    $CAD_PY tools/origin_convert/convert.py PATH [PATH ...] --in-place

A PATH is a file (`*.didsa`, `*.DIDSAprt`, `*.didsa.json`) or a folder (searched, dot-folders skipped, for those names). Exactly one of:

  --out FOLDER   write the converted files under FOLDER and touch nothing else. The layout is relative to the common parent of the paths
                 you gave, so a folder keeps its own name (`convert.py ~/Documents/DIDSA/Frame --out out` writes `out/Frame/...`) and an
                 assembly's relative links to its parts still find them. A file that needed no change is copied across as it is, so
                 FOLDER holds the whole project. A file FOLDER already holds is not overwritten (reported as failed).
  --in-place     replace each file that changes, after copying it to `<name>.v1` beside it (an existing `.v1` is not overwritten: that file
                 is reported as failed and left alone). Files that need no change are not touched.

Also: `--dry-run` (report what would happen, write nothing) and `--kept` (list the sketches where the keep-the-shape step was used).

Each file is reported as `converted`, `unchanged` or `failed` with the reason; a file that fails is left as it was and the run goes on, then
exits 1. Both passes of the old script, in order:

1. Version 1 -> 2, the key rewrite (`docs/origin-scope.md` 4.4): a Revolve's / Revolve surface's `axis_ref` Sketch Line becomes
   `axis: {fixed_axis: null, edge_ref: null, face_ref: null, sketch_line_ref: ...}`; a Part's `hidden_reference_planes` (or the older
   `reference_planes_hidden` bool) becomes `hidden_origin_items`; a Pattern's `direction_1` / `direction_2` / `axis`, a Surface's and a Move
   Face's `direction_ref` and a Move Body's `rotation_axis` gain the `AxisRef` keys they lacked, null. Then the result must import into the
   backend (`native_format.import_native`), or the file is reported as failed. The written file keeps the file's own layout (compact, or
   the same indent); only the changed keys are rewritten, not the whole export.
2. The O2 pass (section 5 and 12): the file is imported into the backend's stores, every part's features are listed (that is the sketch refresh,
   which places each sketch's origin Point at the part origin projected onto its plane and makes its world axis lines), and the refreshed
   sketches are spliced back into the file's own JSON: moved Points take their new coordinates, new Points, entities and constraints are
   appended, `world_axis_lines` is added. **Keep the shape (section 12):** before the refresh, a sketch whose old origin Point is not where
   the part origin projects keeps its shape: everything that named the old origin Point (a constraint, or an entity's end) names a new
   Point at the old origin's place instead, held by a Fixed constraint. `--kept` lists those sketches.

A file already at version 2 gets only the second pass, and only when a sketch of it has no `world_axis_lines`; otherwise it is `unchanged`.
Nothing here has been run against the owner's real files: see `docs/backend-setup.md`, "Upgrading to native format 2".
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
from dataclasses import dataclass, field
from pathlib import Path

CAD_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(CAD_ROOT / "backend"))
os.environ.setdefault("CAD_API_KEY", "origin-convert")  # the backend's auth module wants one at import; nothing here serves a request

from app.document.native_format import SCHEMA_VERSION, import_native  # noqa: E402

TARGET_VERSION = 2  # what this script writes; main() stops when the backend reads another
NATIVE_SUFFIXES = (".didsa", ".didsaprt", ".didsa.json")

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
            for axis_key in _AXIS_FIELDS.get(kind, ()):
                if isinstance(feature.get(axis_key), dict):
                    feature[axis_key] = _axis_dict(feature[axis_key])
        if "hidden_origin_items" not in part:
            planes = part.pop("hidden_reference_planes", None)
            all_hidden = part.pop("reference_planes_hidden", False) is True
            if planes is None and all_hidden:
                planes = list(_PLANE_IDS)
            hidden = [plane for plane in _PLANE_IDS if plane in (planes or [])]
            if hidden:
                part["hidden_origin_items"] = hidden
    return data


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


def place_sketch_origins(data: dict, kept: list[str], label: str) -> dict:
    """O2's pass (see the module docstring): the refresh's projected origin and world axis lines, spliced into `data` (a version 2 file). The sketches
    whose shape was kept (section 12) are added to `kept` as "`label`: sketch <id> (what was moved)"."""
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
            anchored = _keep_shape(sketch)
            if anchored is not None:
                anchor_id, moved = anchored
                renamed[sketch.id] = {sketch.origin_point_id: anchor_id}
                kept.append(f"{label}: sketch {sketch.id} ({moved})")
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


class ConvertError(Exception):
    """A file this script will not or cannot convert; the message is the reason shown to the owner."""


def _layout(text: str) -> dict:
    """`json.dumps` arguments that reproduce the file's own layout: compact, or its indent. Keys keep the file's order (new axis keys go in
    `_AXIS_KEYS` order); a key-sorted file is not detected or re-sorted."""
    lines = text.split("\n", 2)
    if len(lines) < 2 or not lines[1].strip():
        return {"separators": (",", ":"), "ensure_ascii": False}
    indent = len(lines[1]) - len(lines[1].lstrip(" "))
    return {"indent": indent, "ensure_ascii": False}


def _reason(error: Exception) -> str:
    detail = getattr(error, "detail", None)  # an HTTPException from the router's functions
    return f"{type(error).__name__}: {detail if detail else error}"


def convert_text(text: str, label: str, kept: list[str]) -> tuple[str | None, str]:
    """(the new text, what was done), or (None, why nothing was done) for a file that needs no change. Raises ConvertError, or whatever the
    backend raises for a document it cannot read; the caller reports either. `kept` collects the sketches whose shape was kept."""
    try:
        data = json.loads(text)
    except ValueError as error:
        raise ConvertError(f"not JSON: {error}") from error
    if not isinstance(data, dict) or "schema_version" not in data or not isinstance(data.get("document"), dict):
        raise ConvertError("not a native document (no schema_version and document)")
    version = data["schema_version"]
    if version == 1:
        data = to_version_2(data)
        steps = "version 1 -> 2"
    elif version == TARGET_VERSION:
        if all("world_axis_lines" in sketch for sketch in data.get("sketches") or [] if isinstance(sketch, dict)):
            return None, "already version 2"
        steps = "version 2, axis lines added"
    else:
        raise ConvertError(f"schema_version {version!r}: this converter knows 1 and {TARGET_VERSION} (a file from a newer app?)")
    import_native(json.loads(json.dumps(data)))  # the check: raises when the backend cannot read it
    before = len(kept)
    data = place_sketch_origins(data, kept, label)
    out = json.dumps(data, **_layout(text))
    if text.endswith("\n"):
        out += "\n"
    if "\r\n" in text:
        out = out.replace("\n", "\r\n") # (a file written on Windows keeps its line ends, all of them CRLF if it has any CRLF; a newline inside a JSON string is escaped, so only the layout changes)
    if version == TARGET_VERSION and out == text:
        return None, "already version 2"
    count = len(kept) - before
    return out, steps + (f", {count} sketch{'es' if count != 1 else ''} kept its shape" if count else "")


@dataclass
class Result:
    source: Path
    status: str  # "converted" | "unchanged" | "failed"
    detail: str
    destination: Path | None = None
    kept: list[str] = field(default_factory=list)


def find_files(paths: list[Path], skip: Path | None = None) -> list[Path]:
    """Every native file under `paths` (a file is taken as given, a folder is searched with dot-folders skipped), each once, sorted.
    Files under `skip` (the --out folder) are left out."""
    found: dict[Path, None] = {}
    for path in paths:
        if path.is_dir():
            for root, folders, names in os.walk(path):
                folders[:] = sorted(name for name in folders if not name.startswith("."))
                for name in sorted(names):
                    if name.lower().endswith(NATIVE_SUFFIXES):
                        found[(Path(root) / name).resolve()] = None
        else:
            found[path.resolve()] = None
    return sorted(p for p in found if skip is None or skip not in p.parents)


def layout_root(paths: list[Path]) -> Path:
    """The folder the output layout is relative to: the common parent of the paths given (a folder counts by its parent, so it keeps its own name)."""
    parents = [p.resolve().parent for p in paths]
    try:
        return Path(os.path.commonpath([str(p) for p in parents]))
    except ValueError as error:  # paths on different drives
        raise ConvertError(f"the paths have no common parent folder ({error})") from error


def run(paths: list[Path], out: Path | None, in_place: bool, dry_run: bool = False) -> list[Result]:
    out = out.resolve() if out is not None else None
    files = find_files(paths, skip=out)
    root = layout_root(paths) if out is not None else None
    results: list[Result] = []
    for source in files:
        kept: list[str] = []
        destination = None
        try:
            destination = out / source.relative_to(root) if out is not None and root is not None else None
            if not source.name.lower().endswith(NATIVE_SUFFIXES):
                raise ConvertError("not a native file name (.didsa, .DIDSAprt or .didsa.json)")
            text = source.read_bytes().decode("utf-8") # (bytes, not read_text: line ends are kept as they are)
            new_text, detail = convert_text(text, str(source), kept)
            if destination is not None and destination.exists():
                raise ConvertError(f"{destination} already exists; not overwritten")
            if destination is not None and destination == source:
                raise ConvertError("--out would write over the original; use --in-place or another folder")
            backup = source.with_name(source.name + ".v1")
            if in_place and new_text is not None and backup.exists():
                raise ConvertError(f"{backup} already exists; not overwritten, and {source.name} left as it was")
            if not dry_run:
                if destination is not None:
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    if new_text is None:
                        shutil.copy2(source, destination)
                    else:
                        destination.write_text(new_text, encoding="utf-8", newline="")
                elif new_text is not None:
                    temporary = source.with_name(source.name + ".converting")
                    made_backup = False
                    try:
                        temporary.write_text(new_text, encoding="utf-8", newline="")
                        made_backup = True  # (the run refused above when a backup was already there: one found now is this call's, whole or half-written)
                        shutil.copy2(source, backup)
                        os.replace(temporary, source)
                    except Exception:
                        temporary.unlink(missing_ok=True) # (nothing half-done is left: a rerun is not stopped by a stale backup or temporary)
                        if made_backup:
                            backup.unlink(missing_ok=True)
                        raise
            results.append(Result(source, "unchanged" if new_text is None else "converted", detail, destination, kept))
        except Exception as error:  # noqa: BLE001 - report every file that cannot be converted, and go on with the rest
            results.append(Result(source, "failed", error.args[0] if isinstance(error, ConvertError) else _reason(error), destination))
    return results


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("paths", nargs="+", type=Path, help="native files (*.didsa, *.DIDSAprt, *.didsa.json) or folders to search")
    where = parser.add_mutually_exclusive_group(required=True)
    where.add_argument("--out", type=Path, help="write the converted files (and copies of the unchanged ones) under this folder")
    where.add_argument("--in-place", action="store_true", help="replace each changed file, keeping a .v1 copy beside it")
    parser.add_argument("--kept", action="store_true", help="list the sketches where the keep-the-shape step was used")
    parser.add_argument("--dry-run", action="store_true", help="report what would happen and write nothing")
    args = parser.parse_args(argv)
    if SCHEMA_VERSION != TARGET_VERSION:
        print(f"this converter writes version {TARGET_VERSION} and this backend reads version {SCHEMA_VERSION}: use the converter that came with it", file=sys.stderr)
        return 2
    missing = [p for p in args.paths if not p.exists()]
    if missing:
        print("no such file or folder: " + ", ".join(str(p) for p in missing), file=sys.stderr)
        return 2
    try:
        results = run(args.paths, args.out, args.in_place, args.dry_run)
    except ConvertError as error:
        print(str(error), file=sys.stderr)
        return 2
    if not results:
        print("no native files found (*.didsa, *.DIDSAprt, *.didsa.json)", file=sys.stderr)
        return 1
    would = "would be " if args.dry_run else ""
    for result in results:
        print(f"{result.status:<9} {result.source}  ({result.detail})")
    if args.kept:
        for result in results:
            for line in result.kept:
                print("kept the shape of " + line)
    counts = {status: sum(r.status == status for r in results) for status in ("converted", "unchanged", "failed")}
    print(f"{counts['converted']} {would}converted, {counts['unchanged']} unchanged, {counts['failed']} failed")
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
