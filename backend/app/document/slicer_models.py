"""`POST /document/parts/{id}/slicer-models`: solids of the open design, each handed to the slicer as a model of its own
(docs/slicer-worker-briefs.md, "Added by D1").

The document is only read, and only held (`session_hooks.document_lock`) while its solids are written to files. `solid_mesher`, another program,
does the slow part, so CAD work goes on beside it. Included by `router.py`, so it has the document session."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import asdict
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request
from fastapi.concurrency import run_in_threadpool
from OCC.Core.BinTools import BinTools_FormatVersion_CURRENT, bintools

from app.document.appearance import base_segment
from app.document.assembly import apply_transform_to_direction
from app.document.import_geometry import shape_has_solid
from app.document.models import RigidTransform
from app.document.occurrence_paths import resolve_path
from app.document.store import get_document
from app.session_context import get_current_session_id
from app.session_hooks import document_lock
from app.slicer import engine, jobs
from app.slicer.errors import SlicerError
from app.slicer.router import get_slicer, read_json

MOST_BODIES = 200
_BACKEND = Path(__file__).resolve().parents[2]

slicer_models_router = APIRouter()


def _matrix(transform: RigidTransform) -> list[float]:
    columns = [apply_transform_to_direction(transform, axis) for axis in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))]
    return [n for row in range(3) for n in (*(column[row] for column in columns), transform.translation[row])]


def _asked(request) -> list[tuple[tuple[str, ...], str]] | None:
    """The bodies the client names, or None for all."""
    if not isinstance(request, dict):
        raise SlicerError("bad_request", "The request is not in a form the server can read.")
    bodies = request.get("bodies")
    if bodies is None:
        return None
    if not isinstance(bodies, list) or not bodies:
        raise SlicerError("bad_request", "Choose at least one body.", "bodies")
    out = []
    for i, body in enumerate(bodies):
        path = body.get("occurrence_path", []) if isinstance(body, dict) else None
        if not isinstance(path, list) or not all(isinstance(s, str) for s in path) or not isinstance(body.get("body_id"), str):
            raise SlicerError("bad_request", "One of the bodies is not in a form the server can read.", f"bodies[{i}]")
        out.append((tuple(path), body["body_id"]))
    return out


def _names(part, found: dict[tuple, tuple]) -> dict[tuple, str]:
    """What the user calls each body: its component, and a number when that has several."""
    document, counts, names = get_document(), {}, {}
    for path, _ in found:
        counts[path] = counts.get(path, 0) + 1
    seen: dict[tuple, int] = {}
    for path, body_id in found:
        seen[path] = seen.get(path, 0) + 1
        name = part.name
        if path:
            place = resolve_path(document, part, "/".join(path))
            occurrence = next((o for o in place.owner.occurrences if o.id == base_segment(path[-1])), None) if place.owner else None
            name = (occurrence.name_override if occurrence else None) or (place.part.name if place.part else name)
        names[path, body_id] = f"{name} {seen[path]}" if counts[path] > 1 else name
    return names


def _write_solids(part_id: str, asked: list | None, folder: Path, meshes: bool) -> list[dict]:
    """Writes each solid once, however often it is placed, and `job.json`. Answers what is known of each body."""
    from app.document.router import _assembly_export_bodies_or_400  # it includes this module's router

    sources: dict[str, tuple[list[str], str]] = {}
    try:
        # Each body as it is in its own part, beside where the assembly puts it: a pattern of fifty is then meshed once.
        part, bodies = _assembly_export_bodies_or_400(part_id, sources, place=lambda shape, transform: (shape, transform))
    except HTTPException as exc:
        if exc.status_code == 400 and isinstance(exc.detail, str):
            raise SlicerError("not_solid", "There is nothing solid here to print.", "bodies") from None
        raise
    found = {(tuple(path), body_id): bodies[key] for key, (path, body_id) in sources.items()}
    names = _names(part, found)
    if asked is None:
        asked = [key for key, (shape, _) in found.items() if shape_has_solid(shape)]
        if not asked:
            raise SlicerError("not_solid", "There is nothing solid here to print.", "bodies")
    if len(asked) > MOST_BODIES:
        raise SlicerError("too_large", f"No more than {MOST_BODIES} bodies can be sent at once. Choose fewer.", "bodies")
    files: dict[int, int] = {}
    parts = []
    for i, key in enumerate(asked):
        if key not in found:
            raise SlicerError("unknown_body", "This body is no longer in the design.", f"bodies[{i}]")
        shape, transform = found[key]
        if not shape_has_solid(shape):
            raise SlicerError("not_solid", f"{names[key]} is a surface, not a solid, so it cannot be printed.", f"bodies[{i}]")
        if id(shape) not in files:
            files[id(shape)] = len(files)
            # Without the triangles the 3D view uses, which are far coarser.
            if not bintools.Write(shape, str(folder / f"{files[id(shape)]}.brep"), False, False, BinTools_FormatVersion_CURRENT):
                raise SlicerError("slicer_failed", "The server could not store the design to print it.")
        parts.append({"solid": files[id(shape)], "matrix": _matrix(transform)})
    job = {"solids": [f"{n}.brep" for n in range(len(files))], "parts": parts, "most_bytes": jobs.MAX_MODEL_BYTES, "meshes": meshes}
    (folder / "job.json").write_text(json.dumps(job))
    return [{"occurrence_path": list(key[0]), "body_id": key[1], "name": names[key], "matrix": p["matrix"], "solid": p["solid"]} for key, p in zip(asked, parts)]


def _to_models(slicer: jobs.Slicer, folder: Path, about: list[dict], meshes: bool) -> list[dict]:
    home = folder / "home"
    home.mkdir()
    more = {"PYTHONPATH": str(_BACKEND), **{k: os.environ[k] for k in ("LD_LIBRARY_PATH", "CASROOT") if k in os.environ}}
    with slicer.beside() as (deadline, _):
        command = [sys.executable, "-m", "app.document.solid_mesher", str(folder)]
        engine.supervise(command, home, deadline, slicer.memory_limit, slicer.closing, more)
        try:
            done = json.loads((folder / "done.json").read_text())
        except (OSError, ValueError):
            done = {"error": "failed"}
        if done.get("error") == "too_large":
            raise SlicerError("too_large", "These bodies have too much detail to send together. Choose fewer.", "bodies")
        if "error" in done:
            raise SlicerError("slicer_failed", "The server could not turn this design into a model to print.")
        models = slicer.add_models([folder / f"part{i}.stl" for i in range(len(about))]) if meshes else [None] * len(about)
    return [
        {
            **{k: v for k, v in one.items() if k != "solid"},
            "fingerprint": done["fingerprints"][one["solid"]],
            **({"model_id": model.id, **asdict(model.info)} if model else {}),
        }
        for one, model in zip(about, models)
    ]


@slicer_models_router.post("/parts/{part_id}/slicer-models")
async def send_to_slicer(part_id: str, request: Request) -> list[dict]:
    try:
        slicer = await run_in_threadpool(get_slicer)
        wanted = await read_json(request)
        asked = _asked(wanted)
        meshes = wanted.get("fingerprints_only") is not True  # an app that only looks for newer versions needs no models
        with slicer.scratch() as folder:
            async with document_lock(get_current_session_id()):
                about = await run_in_threadpool(_write_solids, part_id, asked, folder, meshes)
            return await run_in_threadpool(_to_models, slicer, folder, about, meshes)
    except SlicerError as exc:
        raise exc.http() from None
