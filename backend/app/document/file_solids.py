"""Reads a STEP, IGES or `.didsa` file for the slicer: a program of its own (`python -m app.document.file_solids FOLDER`).

The file comes from outside. Here it can crash, hang or fill the memory without the server noticing, and a `.didsa` file can be opened as usual
without coming near a design that is open: this program has document sessions of its own, which end with it. `app.slicer.files` starts it, and
stops it when it takes too long or too much memory. FOLDER holds:

- `given`, the file, and `job.json`: `{"kind": "step" | "iges" | "didsa", "most_bytes": n, "most_solids": n, "seconds": n}`
- afterwards, `part0.stl`, ..., the solids as `solid0.brep`, ... and `done.json`: `{"solids": [{"name", "hidden", "solid", "matrix"}],
  "missing": [...], "left_out": n}` or `{"error": a code}`. `solid` is the number of its file, which several may share. `missing` are files that
  an assembly places and that are not in it.
"""

import json
import os
import re
import secrets
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from OCC.Core.BinTools import BinTools_FormatVersion_CURRENT, bintools
from OCC.Core.BRep import BRep_Tool
from OCC.Core.BRepTools import breptools
from OCC.Core.TopAbs import TopAbs_FACE, TopAbs_SHELL, TopAbs_SOLID
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopoDS import TopoDS_Shape

from app.document import solid_mesher

_WHERE_IT_IS = [1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0, 0]
_SMALLEST_MM, _FURTHEST_MM = 0.01, 1e6  # as `app.slicer.models` has them


class Unusable(Exception):
    """The code is one of `app.slicer.files._WHY`."""


@dataclass
class Placed:
    """A solid, and where it stands. The same shape object in many places is meshed once."""

    shape: TopoDS_Shape
    matrix: list
    name: str = ""
    hidden: bool = False


@dataclass
class Found:
    solids: list[Placed]
    left_out: int = 0  # surfaces, which have no inside to print: how many products or bodies have some
    missing: tuple = ()


def _solids(shape: TopoDS_Shape) -> list[TopoDS_Shape]:
    return solid_mesher._all(solid_mesher.only_solids(shape), TopAbs_SOLID)


def _has_surfaces(shape: TopoDS_Shape) -> bool:
    """Whether some of it belongs to no solid."""
    shells = TopExp_Explorer(shape, TopAbs_SHELL, TopAbs_SOLID)
    while shells.More():
        if not BRep_Tool.IsClosed(shells.Current()):
            return True
        shells.Next()
    return TopExp_Explorer(shape, TopAbs_FACE, TopAbs_SHELL).More()


def _add(found: Found, one: Placed, most: int) -> None:
    if len(found.solids) >= most:
        raise Unusable("too_many")
    found.solids.append(one)


# --- STEP and IGES ---


def _given_name(name: str) -> str:
    """OpenCASCADE's own words for a product that nobody named are no name."""
    return "" if name.startswith(("Open CASCADE", "=>[")) else name


def read_step(data: bytes, most: int) -> Found:
    from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_Transform
    from OCC.Core.gp import gp_Trsf

    from app.document import import_geometry, step_assembly

    if not re.search(rb"END-ISO-10303-21\s*;", data):
        raise Unusable("damaged")  # the reader would give what there is of a file that is cut short
    found = Found([])
    own: dict[int, tuple[list[TopoDS_Shape], bool]] = {}

    def solids_of(node) -> tuple[list[TopoDS_Shape], bool]:
        """And whether something of it is left out."""
        if id(node) not in own:
            shape = import_geometry._repair_flipped_torus_patches(node.shape)
            solids = _solids(shape)
            if not solids:  # faces that close may only need sewing, and then nothing is left out
                shape = import_geometry._heal_to_solid(shape)
                solids = _solids(shape)
            own[id(node)] = solids, not solids or _has_surfaces(shape)
        return own[id(node)]

    def walk(node, at: gp_Trsf, name: str) -> None:
        name = _given_name(node.name) or name
        if node.shape is not None:
            solids, some_left = solids_of(node)
            found.left_out += some_left
            for solid in solids:
                if step_assembly._is_rigid(at):
                    _add(found, Placed(solid, [at.Value(row, column) for row in (1, 2, 3) for column in (1, 2, 3, 4)], name), most)
                else:  # mirrored or scaled: a shape of its own
                    _add(found, Placed(BRepBuilderAPI_Transform(solid, at, True).Shape(), _WHERE_IT_IS, name), most)
        for child, placed in node.children:
            walk(child, at.Multiplied(placed), name)

    try:
        for root in step_assembly._read_step_structure(data).roots:
            walk(root, gp_Trsf(), "")
    except step_assembly.AssemblyImportError as exc:
        if exc.code == "invalid_import_data":
            raise Unusable("damaged") from None
        if exc.code == "import_too_large":
            raise Unusable("too_many") from None
    if not found.solids:
        # Loose faces that only close into a solid when all of them are sewn together.
        for solid in _solids(import_geometry._shape_from_step(data)):
            _add(found, Placed(solid, _WHERE_IT_IS), most)
        if found.solids:
            found.left_out = 0
    return found


def read_iges(data: bytes, most: int) -> Found:
    from app.document import import_geometry

    # Old programs write a Ctrl-Z or empty bytes after the last line.
    if not re.search(rb"T\s*\d+\Z", data[-65536:].rstrip(b"\0\x1a \t\r\n")):
        raise Unusable("damaged")
    shape = import_geometry._shape_from_iges_uncached(data)
    found = Found([])
    for solid in _solids(shape):
        _add(found, Placed(solid, _WHERE_IT_IS), most)
    found.left_out = int(_has_surfaces(shape))
    return found


# --- .didsa ---


def read_didsa(data: bytes, most: int) -> Found:
    # The router wants the server's key before it can be loaded. Nothing is served here, so any will do; the real one is never passed on.
    os.environ["CAD_API_KEY"] = secrets.token_hex()
    from fastapi import HTTPException

    from app.document import slicer_models
    from app.document.appearance import base_segment
    from app.document.graph import base_feature_id
    from app.document.import_geometry import shape_has_solid
    from app.document.native_format import SCHEMA_VERSION, NativeFormatError, import_native
    from app.document.router import _assembly_export_bodies_or_400
    from app.document.store import replace_document
    from app.sketch.store import replace_all_sketches

    try:
        given = json.loads(data)
    except (ValueError, RecursionError):
        raise Unusable("damaged") from None
    if not isinstance(given, dict) or not isinstance(given.get("document"), dict):
        raise Unusable("damaged")
    if given.get("schema_version") != SCHEMA_VERSION:
        raise Unusable("other_version")
    try:
        document, sketches = import_native(given)
    except NativeFormatError:
        raise Unusable("damaged") from None
    if not document.parts:
        raise Unusable("empty")
    replace_document(document)
    replace_all_sketches(sketches)

    placed_somewhere = {o.part_id for part in document.parts.values() for o in part.occurrences}
    root = document.parts.get(document.root_part_id) or next((p for p in document.parts.values() if p.id not in placed_somewhere), next(iter(document.parts.values())))
    found = Found([])
    missing: dict[str, None] = {}
    seen, look = set(), [root]
    while look:
        part = look.pop()
        if part.id in seen:
            continue
        seen.add(part.id)
        for o in part.occurrences:
            if o.suppressed:
                continue
            if o.part_id is not None:
                look.append(document.parts[o.part_id])
            elif o.external_ref or o.name_override:
                missing[re.split(r"[/\\]", o.external_ref)[-1] if o.external_ref else o.name_override] = None
    found.missing = tuple(missing)

    sources: dict[str, tuple[list[str], str]] = {}
    try:
        _, bodies = _assembly_export_bodies_or_400(root.id, sources, place=lambda shape, transform: (shape, transform))
    except HTTPException as exc:
        if exc.status_code == 400:  # nothing in it at all
            return found
        raise
    keys = {(tuple(path), body_id): bodies[key] for key, (path, body_id) in sources.items()}
    names = slicer_models._names(root, keys)

    def hidden(path: tuple, body_id: str) -> bool:
        part, out = root, False
        for step in path:
            occurrence = next(o for o in part.occurrences if o.id == base_segment(step))
            part, out = document.parts[occurrence.part_id], out or occurrence.hidden
        return out or base_feature_id(body_id) in part.hidden_feature_ids

    own: dict[int, TopoDS_Shape] = {}
    for key, (shape, transform) in keys.items():
        if id(shape) not in own:
            own[id(shape)] = solid_mesher.only_solids(shape) if shape_has_solid(shape) else None
        if own[id(shape)] is None:
            found.left_out += 1
        else:
            _add(found, Placed(own[id(shape)], slicer_models._matrix(transform), names[key], hidden(*key)), most)
    return found


# --- all of them ---


def _tidy_names(names: list[str]) -> list[str]:
    """Fit to be shown on one line, and no two the same. One without a name stays so: the app has the file's."""
    names = ["".join(c for c in " ".join(name.split()) if c.isprintable())[:80].strip() for name in names]
    often, seen = Counter(names), Counter()
    out = []
    for name in names:
        seen[name] += 1
        out.append(f"{name} {seen[name]}" if name and often[name] > 1 else name)
    return out


def _usable(corners: np.ndarray, matrix: list) -> bool:
    """Whether the server will take it: one that it refuses would be the end of the whole file."""
    if not len(corners) or not np.isfinite(corners).all():
        return False
    m, low, high = np.array(matrix, float).reshape(3, 4), corners.min((0, 1)), corners.max((0, 1))
    box = np.array([[x, y, z] for x in (low[0], high[0]) for y in (low[1], high[1]) for z in (low[2], high[2])]) @ m[:, :3].T + m[:, 3]
    return (high - low).max() >= _SMALLEST_MM and np.abs(box).max() < _FURTHEST_MM


def work(folder: Path) -> dict:
    job = json.loads((folder / "job.json").read_text())
    data = (folder / "given").read_bytes()
    found = {"step": read_step, "iges": read_iges, "didsa": read_didsa}[job["kind"]](data, job["most_solids"])
    del data
    by_shape: dict[int, list[Placed]] = {}
    for one in found.solids:
        by_shape.setdefault(id(one.shape), []).append(one)
    size, number, written, files = 0, 0, {}, {}
    for file, places in enumerate(by_shape.values()):
        try:
            corners = solid_mesher.mesh(places[0].shape, folder / "own.stl", job["most_bytes"])
        except solid_mesher.TooMuch:
            raise
        except Exception:  # noqa: BLE001 - one faulty solid is left out, and that is told
            corners = np.zeros((0, 3, 3))
        breptools.Clean(places[0].shape)  # its triangles, for the memory
        if len(corners) and not bintools.Write(places[0].shape, str(folder / f"solid{file}.brep"), False, False, BinTools_FormatVersion_CURRENT):
            raise OSError("the disk is full")
        for one in places:
            if not _usable(corners, one.matrix):
                found.left_out += 1
                continue
            size += solid_mesher.bytes_of(len(corners))
            if size > job["most_bytes"]:
                raise solid_mesher.TooMuch
            solid_mesher.write_placed(corners, one.matrix, folder / f"part{number}.stl")
            written[id(one)], files[id(one)] = number, file
            number += 1
    solids = sorted((written[id(one)], one) for one in found.solids if id(one) in written)
    names = _tidy_names([one.name for _, one in solids])
    return {
        "solids": [{"name": name, "hidden": one.hidden, "solid": files[id(one)], "matrix": list(one.matrix)} for name, (_, one) in zip(names, solids)],
        "missing": list(found.missing),
        "left_out": found.left_out,
    }


def behave(folder: Path) -> None:
    """The server and everybody's work on it come first: this program gets what processor time is left, is the first to go when memory runs out,
    and ends by itself should the server not be there to stop it."""
    import resource

    job = json.loads((folder / "job.json").read_text())
    most = 2 * max([job["most_bytes"], *(file.stat().st_size for file in folder.iterdir() if file.is_file())])
    seconds = int(job["seconds"] * (os.cpu_count() or 1)) + 1
    for limit, value in ((resource.RLIMIT_FSIZE, most), (resource.RLIMIT_CPU, seconds), (resource.RLIMIT_CORE, 0)):
        try:
            resource.setrlimit(limit, (value, value))
        except (OSError, ValueError):
            pass
    try:
        os.nice(10)
        Path("/proc/self/oom_score_adj").write_text("1000")
    except OSError:
        pass  # not everywhere


if __name__ == "__main__":
    here = Path(sys.argv[1])
    try:
        behave(here)
        answer = work(here)
    except solid_mesher.TooMuch:
        answer = {"error": "too_large"}
    except Unusable as exc:
        answer = {"error": str(exc)}
    except MemoryError:
        answer = {"error": "too_large"}
    except Exception:  # noqa: BLE001 - whatever the file made OpenCASCADE raise
        answer = {"error": "damaged"}
    (here / "done.json").write_text(json.dumps(answer))
