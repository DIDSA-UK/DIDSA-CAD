#!/usr/bin/env python3
"""Golden vectors for the assembly tree (DIDSA-CAD `docs/assembly-tree/spec.md`).

    python tools/assembly_tree_vectors/generate.py            # (re)writes docs/assembly-tree/vectors.json and the backend copy
    python tools/assembly_tree_vectors/generate.py --check    # exits 1 if a committed file differs

Never edit vectors.json by hand: change the models or cases here (or the rules in reference.py) and regenerate.
`test_reference.py` fails when the committed file is not what this script writes.

The file is self-contained, so DIDSA-VR copies it as-is (`tests/fixtures/assembly_tree_vectors.json`):
- `trees`: named `GET /parts/{id}/assembly-tree` responses (every field of the spec's Response), built by
  `reference.build_tree` from the small models below. Ids are made up and only mean something inside the file.
- `cases`: `kind: "rows"` gives the inputs of the spec's "Visible rows" (`tree`, `open` keys, `grouping`,
  `unsaved_part_ids`, `features` per row key) and `expected` (the rows, top to bottom, every field);
  `kind: "reveal"` gives a `path` and `grouping` and `expected` (the keys to open, in order).
  `why` says what the case pins. Deterministic: no randomness, keys sorted.
- Version 2 adds (spec sections 11 to 13): `kind: "filter"` (the rows inputs plus `query`; `expected`: `{rows, unknown}`, every row
  with `match`), `"restore"` (`stored`, `grouping`, `limit`; `expected`: the kept keys), `"live_part"` (the rows inputs plus
  `live`; every row has `type`), `"live_part_filter"` and `"live_part_restore"`. The 36 version 1 cases come first.
- Version 4 adds (spec sections 3 and 13): `kind: "root_name"` (the `rows` inputs plus an optional `document_name`; `expected`: the rows) and an optional
  `document_name` on the other row-listing kinds (the root row's name), and an `origin_folder` row
  kind: the live row's first child holds the three default planes, and Planes holds only the plane features. `--changed` lists the
  version 3 cases whose expectation moved.
- Version 5 adds (spec section 15 and section 13's rollback bar): every tree node carries `folders`; `kind: "user_folders"` (the
  rows inputs plus optional `live`, `items` and `document_name`; every row has `type` when `live` is given), `"user_folders_filter"`
  (plus `query`), `"user_folders_restore"` (`stored`, `grouping`, `limit`, optional `live`) and `"user_folders_reveal"` (`path`,
  `grouping`); a `rollback_bar` row under the live part. `--changed` lists the version 4 cases whose expectation moved (the bar).
- Version 6 (spec sections 3, 7 and 13): a row's base name is its file name first, the Part's name after it in round brackets when
  it differs (`bracket (Mount plate)`, `bracket (Mount plate) <2>`; the root `Rover (Part 1)`), and every `part` row can open onto an
  Origin folder (its three default planes) before its features. No new kind: the new cases are `root_name` (plain rows), `filter`,
  `restore` and `live_part` cases over the `file_first` tree. `--changed` lists the version 5 cases whose expectation moved.
- Version 7 (spec sections 7, 8, 11, 12 and 13): the Origin folder holds seven rows, the origin point (`origin_point`, `K#point:origin`),
  the three axes (`origin_axis`, `K#axis:x` / `y` / `z`) and the three default planes, `count` 7; the live input `default_planes_hidden`
  is renamed `origin_items_hidden` (`{origin, x, y, z, xy, xz, yz}`, a missing key false). No new kind. `--changed` lists the version 6
  cases whose expectation moved.
- Version 3 adds (spec section 14): `kind: "level_folders"` (the rows inputs plus `items`, folder key -> mate / pattern items),
  `"level_folders_filter"` (plus `query`), `"level_folders_restore"`, `"mate_names"` (`mates`: one level's `/mates` entries;
  `expected`: the labels) and `"pattern_names"` (`patterns`: one level's `/component-patterns` entries). Earlier cases keep their
  inputs; those whose rows show an open assembly with mates or patterns now list that level's folders (`generate.py --changed`
  lists them against a version 2 file).
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import reference as ref  # noqa: E402


def _backend_schema_version() -> int:
    """The backend's native `SCHEMA_VERSION` (`backend/app/document/native_format.py`), read from its source so this generator needs no
    OCCT environment: the rollup vectors' native documents must carry it, or the backend refuses them."""
    source = (Path(__file__).resolve().parents[2] / "backend" / "app" / "document" / "native_format.py").read_text(encoding="utf-8")
    match = re.search(r"^SCHEMA_VERSION = (\d+)$", source, re.MULTILINE)
    if match is None:
        raise SystemExit("SCHEMA_VERSION not found in backend/app/document/native_format.py")
    return int(match.group(1))


_NATIVE_SCHEMA_VERSION = _backend_schema_version()

REPO = Path(__file__).resolve().parents[2]
OUT = REPO / "docs" / "assembly-tree" / "vectors.json"
# The backend's copy of a few models as native documents, with the trees the reference builds for them (no status): the
# endpoint must answer exactly these (backend/tests/test_assembly_tree.py). The CI image holds backend/ only, hence a copy.
BACKEND_OUT = REPO / "backend" / "tests" / "data" / "assembly_tree_rollup_vectors.json"
VERSION = 7  # vectors.json: 2 added the filter, restore and live-part cases (spec sections 11-13); 3 adds a folder per assembly level (spec section 14); 4 names the root row after the document and puts the default planes in an Origin folder first (spec sections 3 and 13); 5 adds user folders (spec section 15) and the rollback bar row (section 13); 6 names a row by its file first with the Part's name in round brackets, and opens every part row onto its Origin folder (spec sections 3, 7 and 13); 7 puts the origin point and the three axes in the Origin folder beside the default planes, and renames the live input `default_planes_hidden` to `origin_items_hidden` (spec sections 7, 8, 11, 12, 13)
BACKEND_VERSION = 2  # 2: every node carries `folders`, and one model has user folders (`tree_folders` in the native document)


def occ(id_, part, **fields):
    return {"id": id_, "part": part, **fields}


def part(name, occurrences=(), feature_count=1, **fields):
    return {"name": name, "occurrences": list(occurrences), "feature_count": feature_count, **fields}


FIXED = {"status": "fixed", "dof": 0}
FULL = {"status": "fully_constrained", "dof": 0}
UNDER = {"status": "under_constrained", "dof": 2}

# ---- the main model: a rover, three levels of sub-assembly and every kind of row --------------------------------------
# rover places: chassis (fixed), two wheels (one sub-assembly placed twice), a mast (4 levels deep down to mast/arm/head/lens),
# a camera whose Part name looks generated (named by its file), a missing battery, five unnamed screws and one renamed screw.
# Each wheel places a hub, a tyre and four bolts (a group). The head places a lens and a missing cable with a generated file name.
ROVER = {
    "parts": {
        "rover": part(
            "Rover",
            [
                occ("chassis", "chassis", fixed=True, constraint=FIXED),
                occ("wheel_l", "wheel", constraint=FULL),
                occ("wheel_r", "wheel", constraint=UNDER),
                occ("mast", "mast", constraint={"status": "over_constrained", "dof": 0, "broken_mates": 1}),
                occ("cam", "camera", constraint={"status": "over_constrained", "dof": 0, "near_mates": 2}, external_ref="parts/camera_v2.didsa"),
                occ("batt", None, external_ref="parts/battery.didsa"),
                occ("s1", "screw", constraint=FULL),
                occ("s2", "screw", constraint=FULL),
                occ("lid", "screw", name_override="Lid screw", constraint=FULL),
                occ("s3", "screw", constraint=UNDER, hidden=True),
                occ("s4", "screw", constraint=FULL),
                occ("s5", "screw", constraint=FULL, hidden=True),
            ],
            feature_count=2,
            mates={"count": 9, "suppressed": 1, "broken": 1, "near": 2, "held": 1, "lost": 1},
            patterns={"count": 1, "suppressed": 0},
        ),
        "chassis": part("Chassis", feature_count=5),
        "wheel": part(
            "Wheel",
            [
                occ("hub", "hub", fixed=True, constraint=FIXED),
                occ("tyre", "tyre", constraint=UNDER),
                occ("b1", "bolt", constraint=FULL),
                occ("b2", "bolt", constraint=FULL),
                occ("b3", "bolt", constraint=FULL),
                occ("b4", "bolt", constraint=UNDER),
            ],
            feature_count=0,
            mates={"count": 6, "suppressed": 0, "broken": 0, "near": 1, "held": 0, "lost": 0},
        ),
        "hub": part("Hub"),
        "tyre": part("Tyre"),
        "bolt": part("Bolt M4"),
        "mast": part("Mast", [occ("base", "mast_base", fixed=True, constraint=FIXED), occ("arm", "arm", constraint=FULL)], feature_count=0, mates={"count": 1}),
        "mast_base": part("Mast base"),
        "arm": part("Arm", [occ("seg", "segment", fixed=True, constraint=FIXED), occ("head", "head", constraint=FULL)], feature_count=0, mates={"count": 1}),
        "segment": part("Segment"),
        "head": part(
            "Head",
            [occ("lens", "lens", constraint=FULL), occ("cable", None, external_ref="parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa")],
            feature_count=1,
            mates={"count": 1},
        ),
        "lens": part("Lens", feature_count=3),
        "camera": part("part-0123456789abcdef0123"),
        "screw": part("Screw M3"),
    }
}

# ---- names: every fallback of the spec's "Display names" ------------------------------------------------------------------
NAMES = {
    "parts": {
        "root": part(
            "Names",
            [
                occ("n1", "bracket", name_override="Left bracket"),
                occ("n2", "bracket"),
                occ("n3", "bracket"),
                occ("n4", "uuid_named", external_ref="parts/spacer.didsa"),
                occ("n5", "uuid_named", external_ref="parts/spacer.didsa"),
                occ("n6", "anon", external_ref="parts/9c1f6d2e8b7a4f3e9d2c1b0a9f8e7d6c.didsa"),
                occ("n7", None, external_ref="lib/v1.2/clip.step.didsa"),
                occ("n8", None, external_ref="lib/v1.2/clip.step.didsa"),
                occ("n9", None, external_ref=None, ref_part_id=None),
                occ("n10", "plate_a"),
                occ("n11", "plate_b"),
                occ("n12", "pin", name_override="   "),
                occ("n13", "dotfile", external_ref="parts/.washer"),
            ],
            feature_count=0,
        ),
        "bracket": part("Bracket"),
        "uuid_named": part("3f2a9c1d-7e6b-4a5c-9d8e-1f2a3b4c5d6e"),
        "anon": part(""),
        "plate_a": part("Plate"),
        "plate_b": part("Plate"),
        "pin": part("Pin"),
        "dotfile": part("occ_0123456789abcdef"),
    }
}

# ---- one Part (its name generated) placed through different files: the first placement's file names them all -------------
REFS = {
    "parts": {
        "root": part(
            "Refs",
            [
                occ("r1", "arm", external_ref="parts/left_arm.didsa"),
                occ("r2", "arm", external_ref="parts/arm_copy.didsa"),
                occ("r3", "arm", external_ref="parts/left_arm.didsa"),
                occ("r4", "arm", external_ref="parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa"),
                occ("r5", "arm", external_ref="parts/spare_arm.didsa", name_override="Spare"),
            ],
            feature_count=0,
        ),
        "arm": part("4b1d0c2e-5f6a-4b7c-8d9e-0f1a2b3c4d5e"),
    }
}

# ---- states: one row per state slot, and the precedence between them ------------------------------------------------------
STATES = {
    "parts": {
        "root": part(
            "States",
            [
                occ("missing", None, external_ref="parts/gone.didsa", fixed=True),
                occ("broken", "p_broken", constraint={"status": "over_constrained", "dof": 0, "broken_mates": 1, "near_mates": 1}),
                occ("broken_under", "p_broken_under", constraint={"status": "under_constrained", "dof": 1, "broken_mates": 2}),
                occ("over", "p_over", constraint={"status": "over_constrained", "dof": 0}),
                occ("near", "p_near", constraint={"status": "over_constrained", "dof": 0, "near_mates": 1}),
                occ("unsaved_under", "p_unsaved", constraint={"status": "under_constrained", "dof": 3}),
                occ("unsaved_broken", "p_unsaved", name_override="Unsaved but broken", constraint={"status": "fully_constrained", "dof": 0, "broken_mates": 1}),
                occ("under", "p_under", constraint={"status": "under_constrained", "dof": 6}),
                occ("fixed", "p_fixed", fixed=True, constraint=FIXED),
                occ("fixed_flag", "p_fixed_flag", fixed=True),
                occ("full", "p_full", constraint=FULL),
                occ("free", "p_free"),
            ],
            feature_count=0,
            mates={"count": 4, "suppressed": 0, "broken": 2, "near": 1, "held": 0, "lost": 0},
        ),
        **{
            pid: part(name)
            for pid, name in (
                ("p_broken", "Broken"),
                ("p_broken_under", "Broken under"),
                ("p_over", "Over"),
                ("p_near", "Near"),
                ("p_unsaved", "Unsaved"),
                ("p_under", "Under"),
                ("p_fixed", "Fixed"),
                ("p_fixed_flag", "Fixed flag"),
                ("p_full", "Full"),
                ("p_free", "Free"),
            )
        },
    }
}

# ---- cycle: a Part placed inside itself (directly, and through another Part) ---------------------------------------------
CYCLE = {
    "parts": {
        "top": part("Top", [occ("a", "loop_a"), occ("self", "top")], feature_count=0),
        "loop_a": part("Loop A", [occ("b", "loop_b")], feature_count=0),
        "loop_b": part("Loop B", [occ("back", "loop_a"), occ("leaf", "leaf")], feature_count=2),
        "leaf": part("Leaf"),
    }
}

# ---- caps: a chain deeper than the depth cap, a level wider than the node cap ---------------------------------------------
DEEP = {
    "parts": {
        "d0": part("Depth 0", [occ("l1", "d1")], feature_count=0),
        "d1": part("Depth 1", [occ("l2", "d2")], feature_count=0),
        "d2": part("Depth 2", [occ("l3", "d3")], feature_count=0),
        "d3": part("Depth 3", [occ("l4", "d4"), occ("lost", None, external_ref="parts/lost.didsa")], feature_count=0),
        "d4": part("Depth 4"),
    }
}
WIDE = {"parts": {"w": part("Wide", [occ(f"c{i}", "cube") for i in range(1, 7)], feature_count=0), "cube": part("Cube")}}

# ---- a suppressed sub-assembly with problems inside: they do not reach the rows above ------------------------------------
SUPPRESSED = {
    "parts": {
        "top": part("Top", [occ("sub", "sub", suppressed=True), occ("ok", "frame", constraint=FULL)], feature_count=0, mates={"count": 1}),
        "sub": part("Sub", [occ("gone", None, external_ref="parts/gone.didsa"), occ("frame", "frame", constraint={"status": "over_constrained", "dof": 0})], feature_count=0),
        "frame": part("Frame"),
    }
}

# ---- unsaved Parts below collapsed rows (nothing worse there, so the bubble says unsaved) --------------------------------
UNSAVED = {
    "parts": {
        "root": part("Unsaved", [occ("frame", "frame_asm", constraint=FULL), occ("spare", "frame_asm", suppressed=True)], feature_count=0, mates={"count": 1}),
        "frame_asm": part("Frame", [occ("b1", "bolt_u", constraint=FULL), occ("b2", "bolt_u", constraint=FULL), occ("plate", "plate_u", fixed=True, constraint=FIXED)], feature_count=0, mates={"count": 2}),
        "bolt_u": part("Bolt"),
        "plate_u": part("Plate"),
    }
}

# ---- a Part opened on its own: the same tree with the part at the root, features under it --------------------------------
SINGLE = {"parts": {"solo": part("Bracket", feature_count=3)}}

# ---- missing files placed four times (grouped by file) and a group with a missing member ----------------------------------
REPEATS = {
    "parts": {
        "root": part(
            "Repeats",
            [
                occ("m1", None, external_ref="parts/nut.didsa"),
                occ("w1", "washer", constraint=FULL),
                occ("m2", None, external_ref="parts/nut.didsa"),
                occ("m3", None, external_ref="parts/nut.didsa"),
                occ("w2", "washer", constraint=UNDER),
                occ("m4", None, external_ref="parts/nut.didsa"),
                occ("w3", "washer", suppressed=True, constraint={"status": "over_constrained", "dof": 0}),
                occ("w4", "washer", constraint=FULL),
                occ("k1", "kit", constraint=FULL),
                occ("k2", "kit", constraint=FULL),
                occ("k3", "kit", constraint=FULL),
                occ("k4", "kit", constraint=FULL),
            ],
            feature_count=0,
        ),
        "washer": part("Washer"),
        "kit": part("Kit", [occ("pin", "pin", constraint=FULL), occ("tag", None, external_ref="parts/tag.didsa")], feature_count=0),
        "pin": part("Pin"),
    }
}

# ---- version 2: three identical bolts, not enough to group (a group key stored earlier no longer names a row) -----------------
THREE_BOLTS = {"parts": {"wheel": part("Wheel", [occ("b1", "bolt", constraint=FULL), occ("b2", "bolt", constraint=FULL), occ("b3", "bolt", constraint=FULL)], feature_count=0), "bolt": part("Bolt M4")}}

# ---- version 3: a folder per assembly level (spec section 14) --------------------------------------------------------------
# crane places a base, one Boom sub-assembly twice (mates, no patterns), and a tower (patterns, no mates) that places mid, which
# places top: three levels down, top has mates in every state (two broken, one of them lost; one held; one suppressed) and two
# patterns (one suppressed). The root has mates (a Width, a Symmetric, a held one) and a pattern. Top's held mate is also broken in its
# listing: it counts in the folder's `broken` but reads amber (held) as an item.
LEVELS_PARTS = {
    "crane": part(
        "Crane",
        [occ("base", "base_p", fixed=True, constraint=FIXED), occ("boom_l", "boom", constraint=FULL), occ("boom_r", "boom", constraint=UNDER), occ("tower", "tower", constraint=FULL)],
        feature_count=1,
        mates={"count": 3, "suppressed": 0, "broken": 0, "near": 0, "held": 1, "lost": 0},
        patterns={"count": 1, "suppressed": 0},
    ),
    "boom": part(
        "Boom",
        [occ("arm", "boom_arm", fixed=True, constraint=FIXED), occ("pin", "pin", constraint={"status": "over_constrained", "dof": 0, "near_mates": 2})],
        feature_count=0,
        mates={"count": 2, "suppressed": 0, "broken": 0, "near": 2, "held": 1, "lost": 0},
    ),
    "tower": part("Tower", [occ("mid", "mid", constraint=FULL), occ("ladder", "ladder", constraint=FULL)], feature_count=0, patterns={"count": 1, "suppressed": 0}),
    "mid": part("Mid", [occ("top", "top", constraint=FULL)], feature_count=0, mates={"count": 1}),
    "top": part(
        "Top",
        [occ("hook", "hook", constraint={"status": "under_constrained", "dof": 1, "broken_mates": 1}), occ("pulley", "pulley", constraint={"status": "fully_constrained", "dof": 0, "broken_mates": 1})],
        feature_count=2,
        mates={"count": 5, "suppressed": 1, "broken": 3, "near": 0, "held": 1, "lost": 1},
        patterns={"count": 2, "suppressed": 1},
    ),
    **{pid: part(name) for pid, name in (("base_p", "Base"), ("boom_arm", "Boom arm"), ("pin", "Pin"), ("ladder", "Ladder"), ("hook", "Hook"), ("pulley", "Pulley"))},
}
LEVELS = {"parts": LEVELS_PARTS}
# The same crane after top's mates were deleted (its patterns stay): a stored `tower/mid/top#mates` names no row any more.
LEVELS_MATES_DELETED = {"parts": {**LEVELS_PARTS, "top": {**LEVELS_PARTS["top"], "mates": {"count": 0}}}}


def ref_(occurrence_id, midplane=False):
    """One side of a `/mates` entry; `midplane=True` makes it a mid-plane reference (a Width or Symmetric mate's)."""
    plane = {"face_ref": None, "fixed_plane": "XY", "plane_feature_id": None}
    return {
        "occurrence_id": occurrence_id,
        "subshape_ref": None,
        "plane_ref": None if midplane else plane,
        "point_ref": None,
        "midplane": {"a": plane, "b": plane, "b_occurrence_id": None} if midplane else None,
    }


def mate(id_, type_, refs=None, status="ok", suppressed=False, held=False, lost=False):
    """A `/mates` listing entry with the fields section 14 reads (and what a client's own parser needs)."""
    return {
        "id": id_,
        "type": type_,
        "references": refs if refs is not None else [ref_("a"), ref_("b")],
        "suppressed": suppressed,
        "status": status,
        "held": held,
        "lost_references": ["references[0].plane_ref.face_ref"] if lost else [],
    }


def pattern(id_, type_, suppressed=False):
    """A `/component-patterns` entry with the fields section 14 reads (and what a client's own parser needs)."""
    return {"id": id_, "source_occurrence_ids": ["a"], "pattern_type": type_, "direction": [1.0, 0.0, 0.0], "count": 3, "suppressed": suppressed}


def mate_items(listing):
    """What a client passes in for one Mates folder (section 14): `{id, label, status, suppressed, held, lost}` per mate."""
    labels = ref.mate_names(listing)
    return [{"id": m["id"], "label": label, "status": m["status"], "suppressed": m["suppressed"], "held": m["held"], "lost": bool(m["lost_references"])} for m, label in zip(listing, labels)]


def pattern_items(listing):
    return [{"id": p["id"], "label": label, "suppressed": p["suppressed"]} for p, label in zip(listing, ref.pattern_names(listing))]


# Each level's listing, as `GET /parts/{owner}/mates` and `/component-patterns` would give it.
ROOT_MATES = [mate("r1", "coincident", [ref_("base"), ref_("tower", midplane=True)]), mate("r2", "distance", [ref_("base", midplane=True), ref_("boom_l")]), mate("r3", "coincident", held=True)]
BOOM_MATES = [mate("b1", "parallel", status="near"), mate("b2", "coincident", status="near", held=True)]
TOP_MATES = [
    mate("m1", "coincident"),
    mate("m2", "coincident", status="broken", lost=True),
    mate("m3", "distance", status="broken", held=True),
    mate("m4", "concentric", suppressed=True),
    mate("m5", "angle", status="broken"),
]
TOP_PATTERNS = [pattern("p1", "linear"), pattern("p2", "circular", suppressed=True)]
ROOT_PATTERNS = [pattern("q1", "linear")]
ITEMS_ALL = {
    "#mates": mate_items(ROOT_MATES),
    "#patterns": pattern_items(ROOT_PATTERNS),
    "boom_l#mates": mate_items(BOOM_MATES),
    "boom_r#mates": mate_items(BOOM_MATES),
    "tower/mid/top#mates": mate_items(TOP_MATES),
    "tower/mid/top#patterns": pattern_items(TOP_PATTERNS),
}
ITEMS_TOP = {k: v for k, v in ITEMS_ALL.items() if k.startswith("tower/mid/top#")}

PART_ONE = {"parts": {"p1": part("Part 1", [occ("peg", "peg", constraint=FULL)], feature_count=2), "peg": part("Peg")}}
SPACED_ROOT = {"parts": {"m": part(" Mast ", feature_count=1)}}
GENERATED_ROOT = {"parts": {"g": part("part-3f2a9c1d0e5b7a64", feature_count=1)}}

# ---- version 5: user folders (spec section 15) ----------------------------------------------------------------------------
# A shelf: a frame, eight bolts (four of them in Fasteners, four loose: two groups), two hidden panels (in Panels, listed out of
# order), a Drawer sub-assembly placed twice, a missing lamp and a suppressed fan (in Electrics), and an empty Spares folder that
# also names an id the Part does not place (left out of the answer). Drawer keeps its handle and a Slide sub-assembly in Hardware;
# Slide keeps its two rails in Rails, one with a broken mate: three levels down.
FOLDER_PARTS = {
    "shelf": part(
        "Shelf",
        [
            occ("frame", "frame", fixed=True, constraint=FIXED),
            occ("b1", "bolt", constraint=FULL),
            occ("b2", "bolt", constraint=FULL),
            occ("panel_l", "panel", hidden=True, constraint=FULL),
            occ("b3", "bolt", constraint=FULL),
            occ("b4", "bolt", constraint=FULL),
            occ("drawer_l", "drawer", constraint=FULL),
            occ("b5", "bolt", constraint=FULL),
            occ("drawer_r", "drawer", constraint=UNDER),
            occ("b6", "bolt", constraint=FULL),
            occ("b7", "bolt", constraint=FULL),
            occ("b8", "bolt", constraint=FULL),
            occ("lamp", None, external_ref="parts/lamp.didsa", ref_part_id="lamp"),
            occ("fan", "fan", suppressed=True),
            occ("panel_r", "panel", hidden=True, constraint=FULL),
        ],
        feature_count=1,
        mates={"count": 2},
        folders=[
            {"id": "f_fast", "name": "Fasteners", "occurrence_ids": ["b1", "b2", "b5", "b7"]},
            {"id": "f_panels", "name": "Panels", "occurrence_ids": ["panel_r", "panel_l"]},
            {"id": "f_elec", "name": "Electrics", "occurrence_ids": ["lamp", "fan"]},
            {"id": "f_spare", "name": "Spares", "occurrence_ids": ["gone_occ"]},
        ],
    ),
    "drawer": part(
        "Drawer",
        [occ("box", "box", fixed=True, constraint=FIXED), occ("handle", "handle", constraint=FULL), occ("slide", "slide", constraint=FULL)],
        feature_count=0,
        mates={"count": 1},
        folders=[{"id": "f_hw", "name": "Hardware", "occurrence_ids": ["handle", "slide"]}],
    ),
    "slide": part(
        "Slide",
        [occ("carriage", "carriage", constraint=FULL), occ("rail_a", "rail", constraint=FULL), occ("rail_b", "rail", constraint={"status": "under_constrained", "dof": 1, "broken_mates": 1})],
        feature_count=0,
        mates={"count": 1, "broken": 1},
        folders=[{"id": "f_rails", "name": "Rails", "occurrence_ids": ["rail_a", "rail_b"]}],
    ),
    **{pid: part(name) for pid, name in (("frame", "Frame"), ("bolt", "Bolt M4"), ("panel", "Panel"), ("fan", "Fan"), ("box", "Box"), ("handle", "Handle"), ("carriage", "Carriage"), ("rail", "Rail"))},
}
FOLDERS = {"parts": FOLDER_PARTS}
# The same shelf walked with a node cap of 15: drawer_r (a featureless Drawer) lists no children but keeps its Hardware folder (empty
# now), so it can still open; at the root the walk stops after drawer_r, so b7,
# the lamp, the fan and panel_r are not listed and their folders show only the members that are.
FOLDERS_CAPPED = FOLDERS

# ---- version 6: file-first names (spec section 3) and an Origin folder under every part row (spec sections 7 and 13) -------------
# The root places a Part saved as bracket.didsa and named "Mount plate" twice and once renamed (plain Rename on a Part placed more than
# once names the placement); a Part whose name is its file's in another case; one whose file name looks generated; four washers (a group);
# one Part through a generated file name and then a usable one (the first usable file names the group); a new component with no
# features (its name the file's, as a new Part's is); and a sub-assembly whose file and Part names differ, placing the bracket again.
FILE_FIRST = {
    "parts": {
        "ff": part(
            "Part 1",
            [
                occ("m1", "bracket", constraint=FULL, external_ref="parts/bracket.didsa"),
                occ("m2", "bracket", constraint=FULL, external_ref="parts/bracket.didsa"),
                occ("m3", "bracket", name_override="Left plate", constraint=FULL, external_ref="parts/bracket.didsa"),
                occ("c1", "cover", constraint=FULL, external_ref="parts/Cover.didsa"),
                occ("g1", "gusset", constraint=FULL, external_ref="parts/3f2a9c1d-7e6b-4a5c-9d8e-1f2a3b4c5d6e.didsa"),
                occ("w1", "washer", constraint=FULL, external_ref="parts/washer.didsa"),
                occ("w2", "washer", constraint=FULL, external_ref="parts/washer.didsa"),
                occ("w3", "washer", constraint=FULL, external_ref="parts/washer.didsa"),
                occ("w4", "washer", constraint=FULL, external_ref="parts/washer.didsa"),
                occ("x1", "shim", constraint=FULL, external_ref="parts/0f8e2a1c-9b7d-4e3f-8a6b-5c4d3e2f1a0b.didsa"),
                occ("x2", "shim", constraint=FULL, external_ref="parts/shim_b.didsa"),
                occ("n1", "new_part", constraint=UNDER, external_ref="parts/Part 2.didsa"),
                occ("sub", "frame", constraint=FIXED, fixed=True, external_ref="assemblies/frame_asm.didsa"),
                occ("gone", None, external_ref="parts/spacer.didsa"),
            ],
            feature_count=1,
            mates={"count": 2},
        ),
        "bracket": part("Mount plate", feature_count=2),
        "cover": part("cover"),
        "gusset": part("Gusset"),
        "washer": part(" Spacer washer "),
        "shim": part("Shim"),
        "new_part": part("Part 2", feature_count=0),
        "frame": part("Frame", [occ("fp", "bracket", constraint=FULL, external_ref="../parts/bracket.didsa")], feature_count=0, mates={"count": 0}),
    }
}

TREES = {
    "rover": ref.build_tree(ROVER, "rover", status=True),
    "rover_no_status": ref.build_tree(ROVER, "rover", status=False),
    "names": ref.build_tree(NAMES, "root", status=True),
    "refs": ref.build_tree(REFS, "root", status=False),
    "states": ref.build_tree(STATES, "root", status=True),
    "states_no_status": ref.build_tree(STATES, "root", status=False),
    "cycle": ref.build_tree(CYCLE, "top", status=False),
    "deep_capped": ref.build_tree(DEEP, "d0", status=False, max_depth=3),
    "wide_capped": ref.build_tree(WIDE, "w", status=False, max_nodes=3),
    "unsaved": ref.build_tree(UNSAVED, "root", status=True),
    "suppressed": ref.build_tree(SUPPRESSED, "top", status=True),
    "single_part": ref.build_tree(SINGLE, "solo", status=True),
    "repeats": ref.build_tree(REPEATS, "root", status=True),
    "wheel_three_bolts": ref.build_tree(THREE_BOLTS, "wheel", status=True),
    "levels": ref.build_tree(LEVELS, "crane", status=True),
    "levels_mates_deleted": ref.build_tree(LEVELS_MATES_DELETED, "crane", status=True),
    # version 4 (the root row's name, spec section 3): a root Part still called Part 1, one with a generated name, and the rover's
    # mast as a tree root (Edit Alone's tree: rooted at the target's Part)
    "part_one": ref.build_tree(PART_ONE, "p1", status=True),
    "spaced_root": ref.build_tree(SPACED_ROOT, "m", status=True),
    "generated_root": ref.build_tree(GENERATED_ROOT, "g", status=True),
    "mast_rooted": ref.build_tree(ROVER, "mast", status=True),
    # version 5 (user folders, spec section 15)
    "folders": ref.build_tree(FOLDERS, "shelf", status=True),
    "folders_capped": ref.build_tree(FOLDERS_CAPPED, "shelf", status=True, max_nodes=15),
    # version 6 (file-first names, an Origin folder under every part row)
    "file_first": ref.build_tree(FILE_FIRST, "ff", status=True),
}

FEATURES_LENS = {"mast/arm/head/lens": [{"id": "f1", "label": "Sketch 1"}, {"id": "f2", "label": "Revolve 1"}, {"id": "f3", "label": "Fillet 1"}]}
FEATURES_ROOT = {"": [{"id": "f1", "label": "Sketch 1"}, {"id": "f2", "label": "Extrude 1"}, {"id": "f3", "label": "Fillet 1"}]}


def rows_case(name, why, tree, open_keys=(), grouping=True, unsaved=(), features=None, document_name=None):
    """`document_name` (version 4, spec section 3) is an optional input of every case that lists rows; the cases that leave it out
    (the older ones) have none, as a client that does not know the document's name passes none."""
    return {
        **({"document_name": document_name} if document_name is not None else {}),
        "kind": "rows",
        "name": name,
        "why": why,
        "tree": tree,
        "open": list(open_keys),
        "grouping": grouping,
        "unsaved_part_ids": list(unsaved),
        "features": features or {},
    }


def reveal_case(name, why, tree, path, grouping=True):
    return {"kind": "reveal", "name": name, "why": why, "tree": tree, "path": list(path), "grouping": grouping}


CASES = [
    # --- visible rows and keys
    rows_case("rover_collapsed", "The default: the root open, everything below collapsed; group rows, folders, bubbles on collapsed rows.", "rover"),
    rows_case(
        "rover_both_wheels_open",
        "One sub-assembly placed twice: the same child ids get distinct keys under each placement (wheel_l/hub, wheel_r/hub); an open row's bubble is its own mates only.",
        "rover",
        ["wheel_l", "wheel_r"],
    ),
    rows_case(
        "rover_wheel_group_open",
        "A group open under one placement only: its key includes the parent's path; members are numbered bolt (Bolt M4) <1>..<4> (version 6: the file name first).",
        "rover",
        ["wheel_l", "wheel_l/#group:b1"],
    ),
    rows_case(
        "rover_four_deep_with_features",
        "Four levels open down to a part, with its features listed under it (keys <path>#feature:<id>); the missing cable has a generated file name: Component 2.",
        "rover",
        ["mast", "mast/arm", "mast/arm/head", "mast/arm/head/lens"],
        features=FEATURES_LENS,
    ),
    rows_case("rover_open_part_without_features_yet", "An open part whose features the client has not fetched: no feature rows under it yet, still open (version 6: its Origin folder is listed, collapsed).", "rover", ["chassis"]),
    rows_case("rover_screws_group_open", "The root-level group open: key #group:s1; the renamed screw stays a row of its own where it was.", "rover", ["#group:s1"]),
    rows_case("rover_grouping_off", "Grouping switched off: the repeats are listed one by one with their numbers.", "rover", ["wheel_l"], grouping=False),
    rows_case("rover_folders_open", "The root's Mates and Patterns folders open (their contents are the client's: not rows here); an open key on a row that cannot open (a missing file) is ignored.", "rover", ["#mates", "#patterns", "batt"]),
    rows_case("rover_unsaved", "Unsaved is client state: an unsaved Part's rows say unsaved over a lesser state; a worse problem below still wins the bubble.", "rover", ["mast", "mast/arm"], unsaved=["head", "bolt"]),
    rows_case("unsaved_bubble", "A collapsed row counts the unsaved rows below it (one per placement); a suppressed placement adds nothing above but keeps its own bubble.", "unsaved", unsaved=["bolt_u"]),
    rows_case("unsaved_open", "...open: the rows themselves say unsaved; an unsaved sub-assembly Part marks its own row too.", "unsaved", ["frame"], unsaved=["bolt_u", "frame_asm"]),
    rows_case("rover_unsaved_root", "The root's own Part unsaved: the root row says so.", "rover", unsaved=["rover"]),
    rows_case("rover_no_status", "Without ?status=true: no constraint states, only missing / cycle / unsaved / fixed flags; bubbles count missing files and cycles only.", "rover_no_status", ["mast", "mast/arm"]),
    rows_case("rover_no_status_grouping_off", "Without status, grouping off.", "rover_no_status", grouping=False),
    # --- names
    rows_case("names", "Every name fallback: override, file name (version 6: before the Part's name, which follows in round brackets when it differs), Part name, Component N; generated names skipped; numbering per Part (or per file when missing).", "names"),
    rows_case("names_grouping_off", "Names do not depend on grouping when nothing reaches four.", "names", grouping=False),
    rows_case(
        "names_one_part_through_different_files",
        "A Part with a generated name placed through different files: the first placement's file name names every placement of it "
        "(a generated file name included); a renamed placement keeps its own name.",
        "refs",
        grouping=False,
    ),
    rows_case("names_one_part_through_different_files_grouped", "...and the group takes the same name.", "refs", ["#group:r1"]),
    # --- states
    rows_case("states", "One row per state slot, and the precedence between them.", "states", unsaved=["p_unsaved"]),
    rows_case("states_no_status", "The same rows without status: the fixed flag is the only constraint information left.", "states_no_status", unsaved=["p_unsaved"]),
    # --- repeats
    rows_case("repeats", "Missing files group by file; a group sits where its first member was and shows its worst unsuppressed member's state; suppressed members add nothing to its bubble.", "repeats"),
    rows_case("repeats_open", "The groups open, and one sub-assembly member open inside its group.", "repeats", ["#group:m1", "#group:w1", "#group:k1", "k2"]),
    rows_case("repeats_grouping_off", "Grouping off: four and more are listed one by one.", "repeats", grouping=False),
    # --- guards
    rows_case("cycle", "A Part placed inside itself is a cycle row: no children, red, counted on the rows above.", "cycle", ["a", "a/b"]),
    rows_case("cycle_collapsed", "The cycle counted on the collapsed row above it.", "cycle"),
    rows_case("deep_capped", "Stopped at the depth cap: the last node is truncated (no children listed, not expandable when it has no features).", "deep_capped", ["l1", "l1/l2"]),
    rows_case("wide_capped", "Stopped at the node cap: only the first nodes are listed.", "wide_capped"),
    rows_case("suppressed", "A suppressed sub-assembly is listed (dimmed) and keeps its own bubble, but adds nothing to the rows above.", "suppressed"),
    rows_case("suppressed_open", "...open, its rows show their own states.", "suppressed", ["sub"]),
    rows_case("single_part", "A Part opened on its own: the root row and its features.", "single_part", features=FEATURES_ROOT),
    # --- reveal
    reveal_case("reveal_four_deep", "Reveal a row four levels down: open each ancestor.", "rover", ["mast", "arm", "head", "lens"]),
    reveal_case("reveal_top_level", "A top-level row needs nothing opened.", "rover", ["chassis"]),
    reveal_case("reveal_in_group", "A row inside a group: open its ancestors and the group.", "rover", ["wheel_r", "b3"]),
    reveal_case("reveal_in_group_off", "...with grouping off, only the ancestors.", "rover", ["wheel_r", "b3"], grouping=False),
    reveal_case("reveal_root_group", "A top-level member of a group: just the group.", "rover", ["s4"]),
    reveal_case("reveal_inside_group_member", "Below a member of a group: the group and the member.", "repeats", ["k3", "pin"]),
]


# ---- version 2: filter (section 11), restore (section 12), the live part (section 13) ----------------------------------
def filter_case(name, why, tree, query, open_keys=(), grouping=True, unsaved=(), features=None, live=None):
    return {
        "kind": "live_part_filter" if live is not None else "filter",
        "name": name,
        "why": why,
        "tree": tree,
        "query": query,
        "open": list(open_keys),
        "grouping": grouping,
        "unsaved_part_ids": list(unsaved),
        "features": features or {},
        **({"live": live} if live is not None else {}),
    }


def restore_case(name, why, tree, stored, grouping=True, limit=ref.MAX_STORED_KEYS, live=None):
    return {
        "kind": "live_part_restore" if live is not None else "restore",
        "name": name,
        "why": why,
        "tree": tree,
        "stored": list(stored),
        "grouping": grouping,
        "limit": limit,
        **({"live": live} if live is not None else {}),
    }


def live_case(name, why, tree, live, open_keys=(), grouping=True, unsaved=(), features=None):
    return {**rows_case(name, why, tree, open_keys, grouping, unsaved, features), "kind": "live_part", "live": live}


def lf(id_, label, type_, **flags):
    return {"id": id_, "label": label, "type": type_, **flags}


ORIGIN_SHOWN = {"origin": False, "x": False, "y": False, "z": False, "xy": False, "xz": False, "yz": False}
# A part opened on its own: build order sketch, extrude, plane, sketch, fillet; one body.
LIVE_ALONE = {
    "key": "",
    "features": [
        lf("f1", "Sketch 1", "sketch"),
        lf("f2", "Extrude 1", "extrude"),
        lf("f3", "Plane 1", "create_plane"),
        lf("f4", "Sketch 2", "sketch", hidden=True),
        lf("f5", "Fillet 1", "fillet"),
    ],
    "bodies": [{"id": "b1", "label": "Body 1", "hidden": False}, {"id": "b2", "label": "Bracket tab", "hidden": True}],
    "surfaces": [],
    "curves": [{"id": "c1", "label": "Curve 1", "hidden": False}],
    "origin_items_hidden": {**ORIGIN_SHOWN, "xz": True},
}
LIVE_EMPTY = {"key": "", "features": [lf("f1", "Sketch 1", "sketch"), lf("f2", "Extrude 1", "extrude")], "bodies": [], "surfaces": [], "curves": [], "origin_items_hidden": ORIGIN_SHOWN}
# Every feature state, and two or three on one feature (the most severe wins).
LIVE_STATES = {
    "key": "",
    "features": [
        lf("s_lost", "Lost", "extrude", lost_reference="The sketch edge was deleted"),
        lf("s_moved", "Moved", "fillet", moved_reference=True),
        lf("s_pending", "Pending", "revolve", pending_detail=True),
        lf("s_rolled", "Rolled back", "sketch", rolled_back=True),
        lf("s_hidden", "Hidden", "sketch", hidden=True),
        lf("s_none", "Plain", "extrude"),
        lf("s_lost_moved_hidden", "Lost and moved and hidden", "fillet", lost_reference="The face moved away", moved_reference=True, hidden=True),
        lf("s_moved_pending", "Moved and pending", "chamfer", moved_reference=True, pending_detail=True),
        lf("s_pending_rolled", "Pending and rolled back", "extrude", pending_detail=True, rolled_back=True),
        lf("s_rolled_hidden", "Rolled back and hidden", "sketch", rolled_back=True, hidden=True),
    ],
    "bodies": [],
    "surfaces": [],
    "curves": [],
    "origin_items_hidden": ORIGIN_SHOWN,
}
# The live part three levels down in the rover (mast / arm / head places a lens and a missing cable).
LIVE_HEAD = {
    "key": "mast/arm/head",
    "features": [
        lf("h1", "Sketch 1", "sketch"),
        lf("h2", "Extrude 1", "extrude", lost_reference="The sketch was deleted"),
        lf("h3", "Fillet 1", "fillet", moved_reference=True),
    ],
    "bodies": [{"id": "hb1", "label": "Head body", "hidden": False}],
    "surfaces": [{"id": "hs1", "label": "Skin", "hidden": True}],
    "curves": [],
    "origin_items_hidden": ORIGIN_SHOWN,
}
LIVE_LENS = {"key": "mast/arm/head/lens", "features": [lf("l1", "Sketch 1", "sketch"), lf("l2", "Revolve 1", "revolve")], "bodies": [{"id": "lb1", "label": "Lens body", "hidden": False}], "surfaces": [], "curves": [], "origin_items_hidden": ORIGIN_SHOWN}
# A hand-written file can carry a plane feature whose id is xy: plane features are keyed #plane:feature:<id>, so no clash.
LIVE_XY = {"key": "", "features": [lf("xy", "Plane XY copy", "create_plane"), lf("f2", "Sketch 1", "sketch")], "bodies": [], "surfaces": [], "curves": [], "origin_items_hidden": ORIGIN_SHOWN}
FEATURES_FETCHED = {"mast/arm/head/lens": FEATURES_LENS["mast/arm/head/lens"], "chassis": [{"id": "g1", "label": "Sketch 1"}, {"id": "g2", "label": "Boss 1"}]}

CASES += [
    # --- filter: name terms
    filter_case("filter_empty_query", "An empty query is no filter: section 7's rows for the open keys, every match false.", "rover", "", ["wheel_l"]),
    filter_case("filter_spaces_only", "Only spaces is also no filter.", "rover", "   ", ["mast"]),
    filter_case("filter_deep_collapsed", "A name term deep in a collapsed branch: every ancestor is listed and open, the rest of each level is not; the open keys play no part.", "rover", "lens"),
    filter_case("filter_ignores_open_keys", "The same query with other rows open gives the same rows.", "rover", "lens", ["wheel_l", "chassis"]),
    filter_case("filter_case_insensitive", "Case does not matter.", "rover", "LEN"),
    filter_case("filter_in_group", "A match inside a group lists the group row (open) and only the matching members, under the open wheel.", "rover", "bolt m4 <3>"),
    filter_case("filter_two_terms", "Two name terms must both be in the label (AND); the order of the words does not matter.", "rover", "<2> screw"),
    filter_case("filter_instance_number", "`<2>` finds the second instance of every repeated Part, inside groups and out.", "rover", "<2>"),
    filter_case("filter_term_no_match", "Nothing matches: the root alone.", "rover", "zzz"),
    filter_case("filter_grouping_off", "Grouping off: no group rows; the members are listed by their ancestors.", "rover", "bolt <1>", grouping=False),
    filter_case("filter_group_and_own_label", "A group's own label never matches (`x4`), and neither does the root's (`rover`).", "rover", "x4 rover"),
    # --- filter: tokens
    filter_case("filter_missing", "`:missing`: the missing battery, and the missing cable below mast / arm / head.", "rover", ":missing"),
    filter_case("filter_errors", "`:errors`: missing, cycle, broken, over-constrained rows (the bubble's error set). A fixed, near or unsaved row is not one.", "rover", ":errors"),
    filter_case("filter_errors_no_status", "`:errors` without status finds only what section 5 lists for that case: the missing files.", "rover_no_status", ":errors"),
    filter_case("filter_warnings", "`:warnings`: state near.", "rover", ":warnings"),
    filter_case("filter_unsaved", "`:unsaved`: state unsaved (the client's set).", "rover", ":unsaved", unsaved=["bolt"]),
    filter_case("filter_fixed", "`:fixed`: the fixed flag, whatever the state (the mast's base is fixed and constrained both ways).", "rover", ":fixed"),
    filter_case("filter_fixed_flag_without_status", "`:fixed` without status still works: it is the flag.", "rover_no_status", ":fixed"),
    filter_case("filter_hidden", "`:hidden`: rows with the eye-off.", "rover", ":hidden"),
    filter_case("filter_suppressed", "`:suppressed`: a suppressed sub-assembly; its children are not suppressed themselves, so they do not match.", "suppressed", ":suppressed"),
    filter_case("filter_parts", "`:parts`: kind part (not assemblies, not missing).", "rover", ":parts"),
    filter_case("filter_assemblies", "`:assemblies`: kind assembly.", "rover", ":assemblies"),
    filter_case("filter_token_and_name", "A token and a name term: both must hold.", "rover", ":hidden screw"),
    filter_case("filter_two_tokens", "Two tokens: both must hold (AND).", "rover", ":parts :hidden"),
    filter_case("filter_token_case", "Tokens are case-insensitive too.", "rover", ":MISSING"),
    filter_case("filter_unknown_token", "An unknown token is left out of the matching and listed, lower case, once, in query order.", "rover", ":Foo lens :bar :foo"),
    filter_case("filter_only_unknown_token", "Only an unknown token: a filter with no criteria matches nothing, and says what it did not understand.", "rover", ":foo"),
    filter_case("filter_lone_colon", "A lone `:` is an unknown token.", "rover", ":"),
    # --- filter: features, fetched and not
    filter_case("filter_fetched_and_unfetched_features", "Feature rows match only where features were fetched: the lens's and the chassis's Sketch 1 are found; the mast base (one feature, not fetched) is not.", "rover", "sketch", features=FEATURES_FETCHED),
    filter_case("filter_features_token", "`:features`: every fetched feature row.", "rover", ":features", features=FEATURES_FETCHED),
    filter_case("filter_sketches_without_live_part", "`:sketches` needs a feature `type`: rows from section 7's `features` have none, so nothing matches.", "rover", ":sketches", features=FEATURES_FETCHED),
    filter_case("filter_root_features", "A part opened on its own: the root's features match by name.", "single_part", "fillet", features=FEATURES_ROOT),
    # --- restore
    restore_case(
        "restore_keeps_what_still_exists",
        "Kept: rows that can open. Dropped: a row that was deleted, a missing file, a feature key, a folder that does not exist; the order is the visible-row order of the tree with everything open, not the stored order.",
        "rover",
        ["#patterns", "wheel_l/#group:b1", "gone/row", "batt", "mast/arm/head/lens#feature:f1", "mast", "chassis", "#mates", "wheel_l", "#group:s1", "mast/arm/head#bodies"],
    ),
    restore_case("restore_group_key_with_grouping_off", "A group key is kept while grouping is off (it only names a row when grouping is on): switching grouping off and on loses nothing.", "rover", ["wheel_l", "wheel_l/#group:b1", "#group:s1"], grouping=False),
    restore_case("restore_group_that_no_longer_forms", "A group key whose group no longer has four members is dropped; the first member's own key stays (a part with features opens).", "wheel_three_bolts", ["#group:b1", "b1"]),
    restore_case("restore_row_that_can_no_longer_open", "A row that cannot open any more (the depth cap stops l1 / l2 / l3, which has no features) is dropped; its ancestors stay.", "deep_capped", ["l1", "l1/l2", "l1/l2/l3"]),
    restore_case("restore_root_is_not_stored", "The root's key is never an open key.", "rover", ["", "mast"]),
    restore_case("restore_limit", "At most `limit` keys (2,000 in the app): the first ones in visible-row order are kept, the rest dropped.", "rover", ["mast", "wheel_l", "wheel_r", "#mates", "#patterns", "chassis"], limit=3),
    # --- the live part
    live_case("live_part_alone_collapsed", "A part opened on its own: Origin first (always listed), then Bodies, Planes (the plane feature only) and Curves; Surfaces is empty and not listed; folders start collapsed; then the features in build order.", "single_part", LIVE_ALONE),
    live_case("live_part_alone_folders_open", "The folders open: Origin with the three default planes, then bodies, then the plane feature in Planes, then curves; the plane feature also stays in the build order, under its own key.", "single_part", LIVE_ALONE, ["#origin", "#bodies", "#planes", "#curves"]),
    live_case("live_part_alone_empty_folders", "Nothing to put in Bodies, Planes (no plane features), Surfaces or Curves: only Origin is listed (open: the three default planes), then the features.", "single_part", LIVE_EMPTY, ["#origin", "#planes"]),
    live_case("live_part_every_feature_state", "Every feature state, and several states on one feature: the most severe state wins (lost > moved > pending > rolled back > hidden), `hidden` stays true on the row.", "single_part", LIVE_STATES),
    live_case("live_part_plane_feature_named_xy", "A plane feature whose id is `xy` (only a hand-written file can have one): the default plane keeps `#plane:xy`; every plane feature in the Planes folder is `#plane:feature:<id>` (here `#plane:feature:xy`), its build-order row `#feature:xy`; the default plane is in Origin.", "single_part", LIVE_XY, ["#origin", "#planes"]),
    live_case("live_part_three_levels_down_collapsed", "The live row is not open: nothing under it is listed, exactly as for any row.", "rover", LIVE_HEAD),
    live_case("live_part_three_levels_down", "The live part is mast / arm / head, open: the Origin folder, its child occurrences (lens, the missing cable), then its other folders, then its features at the same depth; a Part in the same tree stays read-only (the lens's features are section 7's, `type` null).", "rover", LIVE_HEAD, ["mast", "mast/arm", "mast/arm/head", "mast/arm/head/lens"], features=FEATURES_LENS),
    live_case("live_part_three_levels_down_folders_open", "...with Origin, Bodies and Surfaces open (the head has no plane features: no Planes folder).", "rover", LIVE_HEAD, ["mast", "mast/arm", "mast/arm/head", "mast/arm/head#origin", "mast/arm/head#bodies", "mast/arm/head#surfaces"]),
    live_case("live_part_leaf_four_deep", "A live part with no child occurrences, four levels down: Origin, the folders and the features at depth 5.", "rover", LIVE_LENS, ["mast", "mast/arm", "mast/arm/head", "mast/arm/head/lens"]),
    live_case("live_part_at_root_of_assembly", "The root is live and an assembly: Origin first, then its occurrences, its Mates and Patterns folders, then the live folders and features.", "rover", {**LIVE_ALONE, "features": LIVE_ALONE["features"][:2]}, ["chassis"]),
    live_case("live_part_key_names_no_row", "The live key names no row of this tree: the inputs are ignored (a `type` null on every row).", "rover", {**LIVE_ALONE, "key": "gone/part"}, ["wheel_l"]),
    live_case("live_part_on_missing_row", "A missing row cannot be live and cannot open: nothing is added.", "rover", {**LIVE_ALONE, "key": "batt"}, ["batt"]),
    # --- the live part and the filter
    filter_case("live_filter_lost_reference_in_collapsed_live_part", "`:errors` also matches a lost reference: the collapsed live part is listed open as an ancestor, with the one feature under it (the folders hold no match); the broken mast and missing files match as before.", "rover", ":errors", live=LIVE_HEAD),
    filter_case("live_filter_warnings_moved_reference", "`:warnings` also matches a moved reference.", "rover", ":warnings", live=LIVE_HEAD),
    filter_case("live_filter_match_inside_bodies", "A match inside Bodies lists the folder (open) and the body, and the live part above it.", "rover", "head body", live=LIVE_HEAD),
    filter_case("live_filter_default_plane", "A default plane can match by label (listed under Origin, open, which never matches itself).", "single_part", "xz", live=LIVE_ALONE),
    filter_case("live_filter_plane_feature_twice", "A plane feature is two rows (build order and the Planes folder): both match, each listed under its parent; the default planes (Origin) do not match `plane 1`.", "single_part", "plane 1", live=LIVE_ALONE),
    filter_case("live_filter_folder_label_never_matches", "The word `bodies` is a folder's label: folders never match, so the rows are the root alone.", "single_part", "bodies", live=LIVE_ALONE),
    filter_case("live_filter_sketches", "`:sketches`: feature rows of type sketch.", "single_part", ":sketches", live=LIVE_ALONE),
    filter_case("live_filter_features", "`:features`: every feature row, the plane feature in both places (Planes holds only it; the default planes are not features).", "single_part", ":features", live=LIVE_ALONE),
    filter_case("live_filter_hidden", "`:hidden`: hidden features, bodies and default planes (the flag, whatever the state); the hidden default plane is listed under Origin.", "single_part", ":hidden", live=LIVE_ALONE),
    filter_case("live_filter_hidden_beneath_a_worse_state", "A hidden feature whose state is worse still matches `:hidden`, and also `:errors`.", "single_part", ":hidden :errors", live=LIVE_STATES),
    filter_case("live_filter_every_state_errors", "`:errors` finds lost references only (not moved ones).", "single_part", ":errors", live=LIVE_STATES),
    filter_case("live_filter_term_and_token", "A name term and a token on live rows.", "single_part", "sketch :hidden", live=LIVE_ALONE),
    filter_case("live_filter_open_keys_ignored", "The open keys play no part under a filter, for live rows too.", "single_part", "curve", ["#planes", "#bodies"], live=LIVE_ALONE),
    filter_case("live_filter_empty_query", "An empty query is the live rows for the open keys, every match false.", "single_part", "", ["#origin", "#planes"], live=LIVE_ALONE),
    # --- the live part and restore
    restore_case(
        "live_restore_folder_key_and_feature_key",
        "Folder keys of the live part are open keys (kept when the folder shows); feature, body, plane keys never are; Origin always shows, so its key is kept; Planes has no plane features, so the old `#planes` key is dropped; Surfaces has one item, so its key is kept; Curves is empty and not a row, so its key is dropped.",
        "rover",
        ["mast/arm/head#feature:h1", "mast/arm/head#planes", "mast/arm/head#origin", "mast/arm/head#bodies", "mast/arm/head#surfaces", "mast/arm/head#body:hb1", "mast/arm/head#plane:xy", "mast/arm/head", "mast/arm/head#curves"],
        live=LIVE_HEAD,
    ),
    restore_case("live_restore_without_the_live_part", "The same folder keys without a live part name no rows: dropped.", "rover", ["mast/arm/head#planes", "mast/arm/head"]),
]


# ---- version 3: a folder per assembly level (spec section 14) ------------------------------------------------------------
def level_case(name, why, tree, open_keys=(), items=None, grouping=True, unsaved=(), features=None, query=None):
    base = rows_case(name, why, tree, open_keys, grouping, unsaved, features)
    if query is None:
        return {**base, "kind": "level_folders", "items": items or {}}
    return {**base, "kind": "level_folders_filter", "items": items or {}, "query": query}


def level_restore_case(name, why, tree, stored, grouping=True, limit=ref.MAX_STORED_KEYS):
    return {**restore_case(name, why, tree, stored, grouping, limit), "kind": "level_folders_restore"}


LIVE_TOP = {
    "key": "tower/mid/top",
    "features": [lf("t1", "Sketch 1", "sketch"), lf("t2", "Extrude 1", "extrude")],
    "bodies": [{"id": "tb1", "label": "Top body", "hidden": False}],
    "surfaces": [],
    "curves": [],
    "origin_items_hidden": ORIGIN_SHOWN,
}
TOP_OPEN = ["tower", "tower/mid", "tower/mid/top"]
NAMES_LISTING = [
    mate("n1", "coincident"),
    mate("n2", "coincident", [ref_("a"), ref_("b", midplane=True)]),
    mate("n3", "distance"),
    mate("n4", "distance", [ref_("a", midplane=True), ref_("b")]),
    mate("n5", "coincident"),
    mate("n6", "parallel", [ref_("a", midplane=True), ref_("b", midplane=True)]),
    mate("n7", "coincident", [ref_("a", midplane=True), ref_("b")]),
    mate("n8", "gear"),
    mate("n9", "rack_pinion"),
    mate("n10", "limit_angle"),
    mate("n11", "limit_distance"),
    mate("n12", "screw"),
    mate("n13", "concentric"),
    mate("n14", "angle"),
    mate("n15", "cam"),
]

CASES += [
    # --- rows
    level_case("levels_collapsed", "The default: only the root's folders show (after its children); a collapsed sub-assembly keeps its rolled-up problems bubble.", "levels"),
    level_case(
        "levels_sub_assembly_placed_twice",
        "One sub-assembly placed twice, both open: a Mates folder under each placement (two folder keys, boom_l#mates and boom_r#mates), "
        "after its children; no Patterns folder (the level has none); each open row's own mates bubble has moved to its folder.",
        "levels",
        ["boom_l", "boom_r"],
    ),
    level_case("levels_folder_open_with_items", "An open level folder lists its fetched items at depth + 1, keyed <folder>#item:<id>; items carry no bubble and cannot open; held beats near on one item.", "levels", ["boom_l", "boom_l#mates"], ITEMS_ALL),
    level_case("levels_unfetched_open_folder", "An open folder whose items are not fetched lists nothing under it (a client may show progress).", "levels", ["boom_l", "boom_l#mates"]),
    level_case(
        "levels_three_down_every_item_state",
        "Three levels down: top's children, then its Mates and Patterns folders, then its fetched features. Every item state: lost (also broken), "
        "held (also broken: amber, though the folder's broken count includes it), broken, suppressed, none; a suppressed pattern. A level with patterns and no mates (tower) has only Patterns; open and unfetched, it lists nothing.",
        "levels",
        TOP_OPEN + ["tower#patterns", "tower/mid/top#mates", "tower/mid/top#patterns"],
        ITEMS_ALL,
        features={"tower/mid/top": [{"id": "t1", "label": "Sketch 1"}, {"id": "t2", "label": "Extrude 1"}]},
    ),
    level_case("levels_root_folders_with_items", "The root's folders, open with items: a Width and a Symmetric mate, a held one; a pattern.", "levels", ["#mates", "#patterns"], ITEMS_ALL),
    level_case("levels_grouping_off", "Grouping makes no difference to the folders.", "levels", ["boom_r", "boom_r#mates"], ITEMS_ALL, grouping=False),
    # --- the live part on an assembly row with mates
    live_case(
        "live_part_assembly_with_mates",
        "A live assembly row with mates: Origin first, then its children, its Mates and Patterns folders, then the live part's other folders and features; the row's own bubble is on its Mates folder.",
        "levels",
        LIVE_TOP,
        TOP_OPEN,
    ),
    # --- filter
    level_case("levels_filter_empty_query", "An empty query is the rows for the open keys (folders and items as usual), every match false.", "levels", ["boom_l", "boom_l#mates"], ITEMS_ALL, query=""),
    level_case(
        "levels_filter_mates_token",
        "`:mates`: every fetched mate item; each folder holding a match is listed open with its ancestors. boom_r's items were not fetched: nothing of it is listed. Patterns never match `:mates`.",
        "levels",
        items={k: v for k, v in ITEMS_ALL.items() if k != "boom_r#mates"},
        query=":mates",
    ),
    level_case("levels_filter_mates_unfetched", "`:mates` with nothing fetched: only fetched items can match, so the root alone.", "levels", query=":mates"),
    level_case(
        "levels_filter_errors_three_down",
        "`:errors` inside a collapsed branch: the broken hook and pulley, and the lost and broken mates three levels down (the folder and every ancestor listed, open); the held mate that is also broken is amber, not listed.",
        "levels",
        items=ITEMS_TOP,
        query=":errors",
    ),
    level_case(
        "levels_filter_row_without_its_folder",
        "A filter lists the open top row (its child matches) but not its Mates folder (no item matches): the row keeps its level's bubble, so a broken mate never vanishes.",
        "levels",
        items=ITEMS_TOP,
        query="hook",
    ),
    level_case("levels_filter_warnings", "`:warnings`: near and held items (and the near pin rows); a held mate whose listing says broken is amber.", "levels", items=ITEMS_ALL, query=":warnings"),
    level_case(
        "levels_filter_held_and_broken",
        "One item both held and broken (top's Distance 1): its state is held, so `:warnings distance` finds it and `:errors` (levels_filter_errors_three_down) does not.",
        "levels",
        items=ITEMS_TOP,
        query=":warnings distance",
    ),
    level_case("levels_filter_suppressed", "`:suppressed`: a suppressed mate and a suppressed pattern.", "levels", items=ITEMS_ALL, query=":suppressed"),
    level_case("levels_filter_item_label", "Items match by label: `width` finds the Width mate only; a folder's own label never matches (`mates`).", "levels", items=ITEMS_ALL, query="width"),
    level_case("levels_filter_folder_label", "`mates` and `patterns` are folders' labels: folders never match themselves.", "levels", items=ITEMS_ALL, query="patterns"),
    level_case("levels_filter_term_and_token", "A name term and a token on items: `coincident :errors`.", "levels", items=ITEMS_ALL, query="coincident :errors"),
    # --- restore
    level_restore_case(
        "levels_restore_nested_folders",
        "Folder keys of any level are open keys (kept when the folder shows); an item key never is; a folder the level does not have (tower#mates) is dropped.",
        "levels",
        ["tower/mid/top#mates", "tower/mid/top#mates#item:m1", "boom_r#mates", "tower#patterns", "tower#mates", "tower/mid", "#mates", "boom_l#mates", "tower/mid/top#patterns"],
    ),
    level_restore_case(
        "levels_restore_level_lost_its_mates",
        "The same keys after top's mates were deleted: tower/mid/top#mates names no row and is dropped; its Patterns folder stays.",
        "levels_mates_deleted",
        ["tower/mid/top#mates", "tower/mid/top#mates#item:m1", "boom_r#mates", "tower#patterns", "tower#mates", "tower/mid", "#mates", "boom_l#mates", "tower/mid/top#patterns"],
    ),
    # --- names
    {
        "kind": "mate_names",
        "name": "mate_names",
        "why": "Type N, counted per type in listing order; a mid-plane reference makes a Width mate, counted apart; exactly two references with only the first a mid-plane is Symmetric; an unknown type is written as it is.",
        "mates": NAMES_LISTING,
    },
    {
        "kind": "pattern_names",
        "name": "pattern_names",
        "why": "Linear N, Circular N, counted per type in listing order; an unknown type as it is.",
        "patterns": [pattern("p1", "linear"), pattern("p2", "circular"), pattern("p3", "linear"), pattern("p4", "grid")],
    },
]

# ---- version 4: the root row's name (spec section 3) and the Origin folder first (spec section 13) -------------------------------
def named(case, document_name):
    """A case with the `document_name` input (spec section 3): the file the document was opened from or saved as, no extension.
    A plain `rows` case becomes kind `root_name` (the rows inputs plus `document_name`), so a client of version 1 to 3 that runs
    every `rows` case as before is not handed an input it does not know; the other row-listing kinds take it as an optional input."""
    return {**case, **({} if document_name is None else {"document_name": document_name}), **({"kind": "root_name"} if case["kind"] == "rows" else {})}


LIVE_ORIGIN_ROOT = {"key": "", "features": [lf("o1", "Sketch 1", "sketch"), lf("o2", "Extrude 1", "extrude")], "bodies": [{"id": "ob1", "label": "Body 1", "hidden": False}], "surfaces": [], "curves": [], "origin_items_hidden": {**ORIGIN_SHOWN, "xy": True}}
LIVE_ORIGIN_ROOT_PLANES = {**LIVE_ORIGIN_ROOT, "features": LIVE_ORIGIN_ROOT["features"] + [lf("o3", "Plane 1", "create_plane"), lf("o4", "Plane 2", "create_plane", hidden=True)]}

CASES += [
    # --- the root row's name
    named(rows_case("root_name_document_and_part", "A document started as Part 1 and saved as Rover: the root row reads `Rover (Part 1)` (version 6; version 4 and 5 had `Rover <Part 1>`: the angle brackets are now the instance numbers' alone).", "part_one"), "Rover"),
    named(rows_case("root_name_same_name", "The document name and the Part's name are the same (trimmed, ignoring case): one name, the document's as given (trimmed).", "rover", ["wheel_l"]), "  ROVER "),
    named(rows_case("root_name_generated_part_name", "The Part's name looks generated (rule 2): the document name alone.", "generated_root"), "Rover"),
    named(rows_case("root_name_no_document_name", "No document name (a client that has none, `document_name` absent): `part_name`, as before version 4.", "part_one"), None),
    named(rows_case("root_name_part_name_trimmed", "The Part's name has spaces around it: it is trimmed in the label (spec section 3 rule 3), `Rover (Mast)`.", "spaced_root"), "Rover"),
    named(rows_case("root_name_blank_document_name", "A document name of only spaces is no document name.", "part_one"), "   "),
    named(rows_case("root_name_rooted_elsewhere", "A tree rooted at another Part (Edit Alone's target, here the rover's mast): the client passes no document name, so the root row keeps `part_name`.", "mast_rooted", ["arm"]), None),
    named(rows_case("root_name_with_open_rows", "The document name changes the root row's label only: the rows below are as without it.", "rover", ["mast", "mast/arm"]), "Field rover"),
    named(filter_case("root_name_filter_never_matches", "The root row never matches: the document's name finds nothing, though it is in the root row's label.", "part_one", "rover"), "Rover"),
    named({**live_case("root_name_live_root", "A live root: its label is the document's, and the Origin folder is still its first child.", "part_one", LIVE_ORIGIN_ROOT, ["#origin"])}, "Rover"),
    # --- the Origin folder first
    live_case("live_origin_first_with_children_and_mates", "The root is live and an assembly: the Origin folder first (three default planes, keys unchanged), then its occurrences, its Mates and Patterns folders, then Bodies and the features. Planes is not listed (no plane features).", "levels", LIVE_ORIGIN_ROOT, ["#origin", "boom_l"]),
    live_case("live_origin_no_plane_features", "No plane features: no Planes folder; Origin holds the three default planes (the hidden one reads hidden).", "single_part", LIVE_ORIGIN_ROOT, ["#origin", "#bodies"]),
    live_case("live_origin_and_planes_open", "Plane features: the Planes folder (Bodies, Planes, in that order) holds only them, under `#plane:feature:<id>`; the default planes are in Origin above.", "single_part", LIVE_ORIGIN_ROOT_PLANES, ["#origin", "#planes", "#bodies"]),
    live_case("live_origin_collapsed_three_levels_down", "Three levels down, the live row open and its folders collapsed: Origin is the first row under the live row, above its child occurrences (lens, the missing cable).", "rover", LIVE_HEAD, ["mast", "mast/arm", "mast/arm/head"]),
    filter_case("live_filter_hidden_default_plane", "`:hidden` on a hidden default plane: Origin is listed open above it with the live row, and nothing else of the live part (no Planes folder).", "single_part", ":hidden", live=LIVE_ORIGIN_ROOT),
    filter_case("live_filter_origin_label_never_matches", "Origin is a folder and never matches itself; version 7: `origin` finds the Origin point row by its label (listed under Origin, open).", "single_part", "origin", live=LIVE_ORIGIN_ROOT),
    filter_case("live_filter_plane_feature_in_planes", "A plane feature matches in the Planes folder and in the build order; a default plane (here `xy`) in Origin: `plane` finds the three default planes and both plane features.", "single_part", "plane", live=LIVE_ORIGIN_ROOT_PLANES),
    restore_case("live_restore_old_planes_key_default_planes_only", "A stored `#planes` key from before version 4, when Planes held only the default planes: the folder is not listed now (no plane features), so the key opens nothing and is dropped; `#origin` is kept.", "single_part", ["#planes", "#origin", "#bodies"], live=LIVE_ORIGIN_ROOT),
    restore_case("live_restore_planes_key_with_plane_features", "The same stored keys when the part has plane features: Planes shows, so its key is kept (it now opens only the plane features).", "single_part", ["#planes", "#origin", "#bodies"], live=LIVE_ORIGIN_ROOT_PLANES),
    restore_case("live_restore_origin_key_below_the_root", "Origin's key below the root (`mast/arm/head#origin`) is an open key when the part is live; without a live part it names no row.", "rover", ["mast/arm/head#origin", "mast/arm/head#planes"], live=LIVE_HEAD),
]


# ---- version 5: user folders (spec section 15) and the rollback bar row (spec section 13) -----------------------------------
def folder_case(name, why, tree, open_keys=(), grouping=True, unsaved=(), features=None, live=None, items=None, query=None):
    base = {**rows_case(name, why, tree, open_keys, grouping, unsaved, features), "kind": "user_folders", **({"live": live} if live is not None else {}), **({"items": items} if items is not None else {})}
    return base if query is None else {**base, "kind": "user_folders_filter", "query": query}


def folder_restore_case(name, why, tree, stored, grouping=True, limit=ref.MAX_STORED_KEYS, live=None):
    return {**restore_case(name, why, tree, stored, grouping, limit, live), "kind": "user_folders_restore"}


def folder_reveal_case(name, why, tree, path, grouping=True):
    return {**reveal_case(name, why, tree, path, grouping), "kind": "user_folders_reveal"}


LIVE_SHELF = {"key": "", "features": [lf("s1", "Sketch 1", "sketch"), lf("s2", "Extrude 1", "extrude")], "bodies": [{"id": "sb1", "label": "Body 1", "hidden": False}], "surfaces": [], "curves": [], "origin_items_hidden": ORIGIN_SHOWN}
# The rollback bar: build order sketch, extrude, plane, sketch, fillet.
BAR_FEATURES = [lf("r1", "Sketch 1", "sketch"), lf("r2", "Extrude 1", "extrude"), lf("r3", "Plane 1", "create_plane"), lf("r4", "Sketch 2", "sketch"), lf("r5", "Fillet 1", "fillet")]
LIVE_BAR_NONE = {"key": "", "features": BAR_FEATURES, "bodies": [], "surfaces": [], "curves": [], "origin_items_hidden": ORIGIN_SHOWN}
LIVE_BAR_MIDDLE = {**LIVE_BAR_NONE, "features": BAR_FEATURES[:2] + [{**f, "rolled_back": True} for f in BAR_FEATURES[2:]]}
LIVE_BAR_ALL = {**LIVE_BAR_NONE, "features": [{**f, "rolled_back": True} for f in BAR_FEATURES]}
LIVE_NO_FEATURES = {**LIVE_BAR_NONE, "features": []}
LIVE_BAR_HEAD = {**LIVE_HEAD, "features": LIVE_HEAD["features"][:1] + [{**f, "rolled_back": True} for f in LIVE_HEAD["features"][1:]]}

CASES += [
    # --- rows
    folder_case(
        "folders_collapsed",
        "A level's user folders: each placed where its first member is in sibling order (Fasteners at b1, Panels at panel_l, Electrics at "
        "the lamp), the loose bolts grouped among themselves (bolt (Bolt M4) x4 at b3); the empty Spares after the children, before Mates. "
        "Names count every sibling (bolt (Bolt M4) <1>...<8>). Panels: both members hidden, so hidden. Electrics: its unsuppressed member is "
        "missing, so its state; its collapsed bubble counts the missing lamp. Spares names an id the Part does not place: left out.",
        "folders",
    ),
    folder_case(
        "folders_open_two_groups",
        "Fasteners open: its four bolts form a group of their own (`#group:b1`, inside the folder at depth 2), and the four loose bolts "
        "another (`#group:b3`): a group never spans a folder's edge. Both groups open; members keep their level-wide numbers.",
        "folders",
        ["#folder:f_fast", "#group:b1", "#group:b3"],
    ),
    folder_case("folders_grouping_off", "Grouping off: no group rows, the folders stay; Fasteners lists its four bolts one by one.", "folders", ["#folder:f_fast"], grouping=False),
    folder_case(
        "folders_sub_assembly_placed_twice",
        "Drawer placed twice: its Hardware folder shows under both placements, two keys (`drawer_l#folder:f_hw`, `drawer_r#folder:f_hw`) "
        "over one Part's folder. Collapsed, Hardware's bubble is its members' (the Slide's broken mate below); open (under drawer_l), the "
        "Slide's own Rails folder, then the Drawer's Mates folder after its children.",
        "folders",
        ["drawer_l", "drawer_r", "drawer_l#folder:f_hw", "drawer_l/slide"],
    ),
    folder_case("folders_three_levels_open", "Down to the rails: drawer_l, Hardware, the Slide, Rails; a member's key stays its full path (`drawer_l/slide/rail_b`).", "folders", ["drawer_l", "drawer_l#folder:f_hw", "drawer_l/slide", "drawer_l/slide#folder:f_rails"]),
    folder_case("folders_empty_cannot_open", "An empty folder cannot open: its open key is ignored (`open` false, `count` 0, no bubble); Electrics open lists the missing lamp and the suppressed fan.", "folders", ["#folder:f_spare", "#folder:f_elec"]),
    folder_case(
        "folders_node_capped_level",
        "A level the node cap cut (drawer_r: `truncated`, no children listed, no features) can open because it has folders (section 7 "
        "rule 6), and lists them, each empty (no member listed), after its children and before its Mates folder. At the root, a folder shows only its listed members "
        "(Fasteners 3, Panels 1); Electrics has none listed, so it is empty and comes last with Spares.",
        "folders_capped",
        ["drawer_r"],
    ),
    folder_case("folders_unsaved_members", "Unsaved is a member state like any: Panels reads unsaved (its worst member), and its collapsed bubble counts the two unsaved panels.", "folders", unsaved=["panel"]),
    folder_case(
        "folders_root_under_live_part",
        "The root is live: Origin is still its first child, then the children with the root's folders among them, the empty Spares, "
        "Mates, then the live part's Bodies, its features and the rollback bar. A folder row has a null `type`.",
        "folders",
        ["#origin", "#folder:f_panels"],
        live=LIVE_SHELF,
    ),
    # --- filter
    folder_case("folders_filter_by_name", "A user folder matches by its name: `hardware` lists both placements' Hardware folders (collapsed: nothing below them matches) under their drawers.", "folders", query="hardware"),
    folder_case(
        "folders_filter_member_three_levels_down",
        "`rail` three levels down: each drawer, its Hardware folder, the Slide, its Rails folder (all listed open) and the two rails, under both placements.",
        "folders",
        query="rail",
    ),
    folder_case("folders_filter_member_in_group_in_folder", "`<5>`: the bolt sits in a group inside Fasteners: the folder and the group are listed, open, with only that bolt.", "folders", query="<5>"),
    folder_case("folders_filter_name_and_token", "A query with a known token never matches a folder (tokens test a row's own fields): `panels :hidden` finds no folder and no panel (their label is Panel).", "folders", query="panels :hidden"),
    folder_case("folders_filter_token_inside", "`:missing`: the missing lamp is listed under Electrics (open); the folder itself does not match.", "folders", query=":missing"),
    folder_case("folders_filter_folder_and_member", "`fast` is in the Fasteners folder's name and in no member's label: the folder alone matches, listed collapsed (nothing below it is listed).", "folders", query="fast"),
    # --- restore
    folder_restore_case(
        "folders_restore",
        "Folder keys are open keys: kept when the folder shows and can open (a placement's too); dropped for a folder that is gone and for an "
        "empty folder (it cannot open). A group inside a folder keeps its level's key. Visible-row order.",
        "folders",
        ["drawer_l/slide#folder:f_rails", "#folder:gone", "#folder:f_spare", "#group:b3", "drawer_r#folder:f_hw", "#group:b1", "#folder:f_fast", "drawer_l/slide", "drawer_l", "drawer_l#folder:f_hw"],
    ),
    # --- reveal
    folder_reveal_case("folders_reveal_in_group_in_folder", "A bolt in a group inside a folder: the folder, then the group.", "folders", ["b5"]),
    folder_reveal_case("folders_reveal_three_levels_down", "Per level: the folder (if any), the group (if any), then the ancestor: drawer_l, its Hardware, the Slide, its Rails.", "folders", ["drawer_l", "slide", "rail_b"]),
    folder_reveal_case("folders_reveal_grouping_off", "Grouping off: the folder only.", "folders", ["b5"], grouping=False),
    folder_reveal_case("folders_reveal_loose", "A loose child (not in a folder, not in a group) at the root: nothing to open.", "folders", ["frame"]),
    # --- the rollback bar (section 13)
    live_case("rollback_bar_at_the_end", "Nothing rolled back: the bar (`#rollback`, kind `rollback_bar`, no state, cannot open) after the last feature.", "single_part", LIVE_BAR_NONE),
    live_case("rollback_bar_before_first_rolled_back", "The bar sits directly before the first rolled-back feature; the rolled-back plane is still in Planes, where the bar is never listed.", "single_part", LIVE_BAR_MIDDLE, ["#planes"]),
    live_case("rollback_bar_all_rolled_back", "Every feature rolled back: the bar before the first.", "single_part", LIVE_BAR_ALL),
    live_case("rollback_bar_no_features", "No features: no bar (only Origin).", "single_part", LIVE_NO_FEATURES),
    live_case("rollback_bar_three_levels_down", "Under a live part three levels down: the bar at the live part's feature depth, before its first rolled-back feature.", "rover", LIVE_BAR_HEAD, ["mast", "mast/arm", "mast/arm/head"]),
    filter_case("rollback_bar_filter_on", "While a filter is on the bar is not listed (it never matches, and is not a match's ancestor).", "single_part", "sketch", live=LIVE_BAR_MIDDLE),
    filter_case("rollback_bar_filter_empty_query", "An empty query is no filter: the bar is listed.", "single_part", "", live=LIVE_BAR_MIDDLE),
    restore_case("rollback_bar_never_an_open_key", "The bar's key is never an open key.", "single_part", ["#rollback", "#origin"], live=LIVE_BAR_MIDDLE),
]


# ---- version 6: file-first names (spec section 3), an Origin folder under every part row (spec sections 7 and 13) ---------------
FEATURES_BRACKET = {"m1": [{"id": "fb1", "label": "Sketch 1"}, {"id": "fb2", "label": "Extrude 1"}]}
LIVE_M1 = {"key": "m1", "features": [lf("fb1", "Sketch 1", "sketch"), lf("fb2", "Extrude 1", "extrude")], "bodies": [], "surfaces": [], "curves": [], "origin_items_hidden": {**ORIGIN_SHOWN, "xy": True}}

CASES += [
    # --- names
    named(rows_case(
        "file_first_names",
        "Version 6: the file name first, the Part's name in round brackets when it differs (trimmed, ignoring case): `bracket (Mount plate) <1>`/`<2>`; "
        "the renamed placement shows its override alone and is not numbered; `Cover` (the Part's name is the file's but for case); a generated "
        "file name falls back to the Part's name (`Gusset`); four washers group as `washer (Spacer washer) x4` (the Part's name trimmed); one Part "
        "through a generated file and a usable one is named after the first usable file (`shim_b (Shim) <1>`, `<2>`); a new component named as its "
        "file (`Part 2`); a sub-assembly `frame_asm (Frame)`; a missing file by its file name.",
        "file_first",
    ), None),
    named(rows_case("file_first_names_grouping_off", "Grouping off: the four washers are `washer (Spacer washer) <1>` to `<4>`: the number comes after the bracket.", "file_first", grouping=False), None),
    named(rows_case("file_first_group_open", "The washers' group open: its members are numbered after the bracket.", "file_first", ["#group:w1"]), None),
    named(rows_case("root_name_round_brackets", "Version 6: the root row is `<document_name> (<part_name>)`, `Rover (Part 1)`, the same form as the rows below it.", "file_first"), "Rover"),
    # --- the Origin folder under every part row
    named(rows_case(
        "origin_under_a_part_row",
        "Version 6: an open part row lists its Origin folder first (`m1#origin`, collapsed, count 3), then its features as fetched; an open part "
        "row whose features are not fetched yet lists Origin alone. Assembly rows (`sub`) get none unless live.",
        "file_first",
        ["m1", "m2", "sub"],
        features=FEATURES_BRACKET,
    ), None),
    named(rows_case(
        "origin_open_on_a_new_component",
        "A new component with no features (`feature_count` 0) can open (it could not before version 6): open, it lists Origin; Origin open, the three "
        "default planes (`n1#plane:xy` / `xz` / `yz`), none hidden (only the live part's can be).",
        "file_first",
        ["n1", "n1#origin"],
    ), None),
    named(rows_case("origin_two_levels_down", "A part placed inside a sub-assembly: its Origin key is `<its key>#origin` (`sub/fp#origin`).", "file_first", ["sub", "sub/fp", "sub/fp#origin"]), None),
    live_case(
        "origin_live_and_not_live",
        "The bracket live at `m1` and also placed at `m2`: the live row's Origin carries `origin_items_hidden` and every row a `type`; the other "
        "placement's Origin and planes are the same rows (types null), never hidden, and its features are section 7's (none fetched here).",
        "file_first",
        LIVE_M1,
        ["m1", "m1#origin", "m2", "m2#origin"],
    ),
    filter_case(
        "origin_filter_default_plane_everywhere",
        "A default plane under any part row matches by its label, as under the live part: `xy` lists every part row (a group's members too), each open "
        "with its Origin open and only the XY plane; assembly rows only as ancestors. The missing file has no Origin.",
        "file_first",
        "xy",
    ),
    filter_case("origin_filter_folder_never_matches", "Origin is a folder under any part row and never matches itself; version 7: `origin` finds the Origin point row of every part row (each listed with its Origin open and the point alone).", "file_first", "origin"),
    restore_case(
        "origin_restore_part_rows",
        "A part row's Origin key is an open key (kept); an assembly's (`sub#origin`, not live) and a missing file's are dropped; a part row with no "
        "features (`n1`) is kept now that it can open.",
        "file_first",
        ["sub#origin", "m2#origin", "gone#origin", "n1", "n1#origin", "gone"],
    ),
]


# ---- version 7: the Origin folder holds the origin point, the three axes and the three default planes (spec sections 7, 8, 13) ---
LIVE_M1_ORIGIN = {**LIVE_M1, "origin_items_hidden": {"origin": True, "y": True, "yz": True}}  # a missing key is false
LIVE_ROOT_AXES = {**LIVE_ORIGIN_ROOT, "origin_items_hidden": {"x": False, "z": True}}

CASES += [
    live_case(
        "origin_items_live_some_hidden",
        "Version 7: the live part's Origin open lists seven rows in this order: `origin_point` \"Origin point\" (`m1#point:origin`), `origin_axis` "
        "\"X axis\" / \"Y axis\" / \"Z axis\" (`m1#axis:x` / `y` / `z`), then the three default planes; `count` 7. `origin_items_hidden` hides the "
        "point, the Y axis and the YZ plane (state `hidden`); a key it does not carry is false. The bracket's other placement (`m2`) lists the same "
        "seven rows, never hidden, types null.",
        "file_first",
        LIVE_M1_ORIGIN,
        ["m1", "m1#origin", "m2", "m2#origin"],
    ),
    named(rows_case(
        "origin_items_not_live",
        "Version 7: with no live part an open part row's Origin lists the point, the three axes and the three planes, none hidden, no `type` "
        "(`sub/fp#point:origin`, `sub/fp#axis:x`...: the keys follow the part row's key).",
        "file_first",
        ["sub", "sub/fp", "sub/fp#origin"],
    ), None),
    live_case(
        "origin_items_live_root_axis_hidden",
        "A live root with the Z axis hidden: `#axis:z` reads hidden; its Origin still comes first, above the occurrences.",
        "levels",
        LIVE_ROOT_AXES,
        ["#origin"],
    ),
    filter_case(
        "origin_filter_axis_everywhere",
        "`axis` lists the three axes of every part row (a group's members too), each part row open with its Origin open; assembly rows only "
        "as ancestors; the missing file has no Origin.",
        "file_first",
        "axis",
    ),
    filter_case(
        "origin_filter_z_axis_live",
        "`z axis` on a live part: only the Z axis row matches (both terms; the planes hold a `z` but not `axis`, and `x axis` would match all "
        "three axes: \"axis\" holds an `x`), under Origin, open; it is hidden here.",
        "single_part",
        "z axis",
        live=LIVE_ROOT_AXES,
    ),
    filter_case(
        "origin_filter_hidden_origin_items",
        "`:hidden` over the live part's Origin: the hidden point, Y axis and YZ plane match; the other placement's rows are never hidden.",
        "file_first",
        ":hidden",
        live=LIVE_M1_ORIGIN,
    ),
    restore_case(
        "origin_restore_drops_item_keys",
        "The origin point's and the axes' keys (`m1#point:origin`, `m1#axis:x`, `#axis:z`) are never open keys, like a default plane's: dropped; "
        "the Origin folder's key is kept.",
        "file_first",
        ["m1#point:origin", "m1#axis:x", "#axis:z", "m1#origin", "m1#plane:xy"],
        live=LIVE_M1_ORIGIN,
    ),
]


def expected(case: dict) -> object:
    if case["kind"] == "mate_names":
        return ref.mate_names(case["mates"])
    if case["kind"] == "pattern_names":
        return ref.pattern_names(case["patterns"])
    tree = TREES[case["tree"]]
    live = case.get("live")
    if case["kind"] in ("reveal", "user_folders_reveal"):
        return ref.reveal(tree, case["path"], case["grouping"])
    if case["kind"] in ("restore", "live_part_restore", "level_folders_restore", "user_folders_restore"):
        return ref.restore(tree, case["stored"], live, case["limit"])
    if case["kind"] in ("filter", "live_part_filter", "level_folders_filter", "user_folders_filter"):
        return ref.filter_rows(tree, case["query"], set(case["open"]), case["grouping"], set(case["unsaved_part_ids"]), case["features"], live, case.get("items"), case.get("document_name"))
    return ref.visible_rows(tree, set(case["open"]), case["grouping"], set(case["unsaved_part_ids"]), case["features"], live, case.get("items"), case.get("document_name"))


def native_document(model: dict, root_id: str) -> dict:
    """`model` as a `POST /document/import/native` payload: featureless Parts (so `feature_count` is 0), no mates."""
    parts = []
    for part_id, p in model["parts"].items():
        occurrences = [
            {
                "id": o["id"],
                "external_ref": o.get("external_ref", f"parts/{o['part']}.didsa" if o["part"] else None),
                "resolved_part_id": o["part"],
                "ref_part_id": o.get("ref_part_id", o["part"]),
                "name_override": o.get("name_override"),
                "transform": {"translation": [0.0, 0.0, 0.0], "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": 0.0},
                "suppressed": o.get("suppressed", False),
                "hidden": o.get("hidden", False),
                "fixed": o.get("fixed", False),
                "color": o.get("color"),
            }
            for o in p["occurrences"]
        ]
        entry = {"id": part_id, "name": p["name"], "features": [], "occurrences": occurrences, "mates": [], "component_patterns": []}
        if p.get("folders"):
            entry["tree_folders"] = [dict(f) for f in p["folders"]]  # spec section 15, stored as given (the answer filters)
        parts.append(entry)
    return {"schema_version": _NATIVE_SCHEMA_VERSION, "document": {"id": "rollup", "root_part_id": root_id, "parts": parts}, "sketches": []}


def featureless(model: dict) -> dict:
    return {"parts": {pid: {**p, "feature_count": 0} for pid, p in model["parts"].items()}}


def mateless(model: dict) -> dict:
    """`model` without mates or patterns, so a native document (which writes none) reproduces it."""
    return {"parts": {pid: {k: v for k, v in p.items() if k not in ("mates", "patterns")} for pid, p in model["parts"].items()}}


# (name, model, root, caps): models with no mates or patterns, so a native document reproduces them exactly.
BACKEND_MODELS = [
    ("names", NAMES, "root", {}),
    ("refs", REFS, "root", {}),
    ("repeats", REPEATS, "root", {}),
    ("cycle", CYCLE, "top", {}),
    ("deep_capped", DEEP, "d0", {"max_depth": 3}),
    ("wide_capped", WIDE, "w", {"max_nodes": 3}),
    ("folders", mateless(FOLDERS), "shelf", {}),  # version 2: user folders (spec section 15)
]


def build_backend() -> dict:
    return {
        "version": BACKEND_VERSION,
        "about": "Generated by tools/assembly_tree_vectors/generate.py; never edit by hand. Each case: import `document`, GET "
        "/parts/{root}/assembly-tree with `params`, expect `expected` (the reference's tree, no status).",
        "cases": [
            {
                "name": name,
                "root": root,
                "params": caps,
                "document": native_document(model, root),
                "expected": ref.build_tree(featureless(model), root, status=False, **caps),
            }
            for name, model, root, caps in BACKEND_MODELS
        ],
    }


V5_FIRST = next(i for i, c in enumerate(CASES) if c["name"] == "folders_collapsed")  # the version 5 cases start here
BAR_NOTE = " Version 5: the rollback bar row (`rollback_bar`) is listed among the live part's features (spec section 13)."


def _noted(case: dict, index: int, exp: object) -> dict:
    """An earlier case whose rows now list the rollback bar says so in its `why` (manager review of D1, item 4)."""
    rows = exp["rows"] if isinstance(exp, dict) else exp
    has_bar = isinstance(rows, list) and any(isinstance(r, dict) and r.get("kind") == "rollback_bar" for r in rows)
    return {**case, "why": case["why"] + BAR_NOTE} if index < V5_FIRST and has_bar else case


def build() -> dict:
    return {
        "version": VERSION,
        "about": (
            "Assembly tree golden vectors. The rules: DIDSA-CAD docs/assembly-tree/spec.md. Generated by DIDSA-CAD "
            "tools/assembly_tree_vectors/generate.py from its reference implementation; never edit by hand. `trees` are "
            "GET /parts/{id}/assembly-tree responses (ids are made up); `cases` pin the spec's rules over them, one `kind` each."
        ),
        "states": ref.STATES,
        "trees": TREES,
        "cases": [{**_noted(case, i, exp), "expected": exp} for i, case in enumerate(CASES) for exp in (expected(case),)],
    }


def dumps(doc: dict) -> str:
    return json.dumps(doc, indent=1, sort_keys=True, ensure_ascii=False) + "\n"


def outputs() -> dict[Path, str]:
    return {OUT: dumps(build()), BACKEND_OUT: dumps(build_backend())}


def changed_cases(old_path: Path) -> list[str]:
    """Names of the cases of an older vectors file whose `expected` differs from what this generator writes (same name)."""
    old = {c["name"]: c for c in json.loads(old_path.read_text())["cases"]}
    new = {c["name"]: c for c in build()["cases"]}
    return [name for name in old if name in new and old[name]["expected"] != new[name]["expected"]]


USAGE = """usage: generate.py              (re)write the vector files
       generate.py --check      exit 1 if a committed file differs
       generate.py --changed <older vectors.json>   list the cases whose expectation changed"""


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    # Only these three forms: anything else (--help, a mistyped --chek, --changed with no file) prints the usage and writes nothing.
    if args[:1] == ["--changed"] and len(args) == 2 and not args[1].startswith("-"):
        for name in changed_cases(Path(args[1])):
            print(name)
        return 0
    if args not in ([], ["--check"]):
        print(USAGE, file=sys.stderr)
        return 2
    files = outputs()
    if args == ["--check"]:
        stale = [str(p.relative_to(REPO)) for p, text in files.items() if not p.exists() or p.read_text() != text]
        if stale:
            print(f"stale: {', '.join(stale)}: run python tools/assembly_tree_vectors/generate.py")
            return 1
        print(f"up to date ({len(CASES)} cases; {len(BACKEND_MODELS)} backend roll-up cases)")
        return 0
    for path, text in files.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    print(f"wrote {len(CASES)} cases to {OUT.relative_to(REPO)} and {len(BACKEND_MODELS)} to {BACKEND_OUT.relative_to(REPO)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
