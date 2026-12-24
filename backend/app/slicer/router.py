"""`/slicer`: slicing on the server (the API is agreed in docs/slicer-worker-briefs.md). Not tied to a document or a session."""

import json
import threading
from dataclasses import asdict

from fastapi import APIRouter, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse

from app.slicer import engine, jobs, more_settings, profiles, settings
from app.slicer.errors import SlicerError
from app.slicer.files import MAX_FILE_BYTES

_MAX_REQUEST_BYTES = 1024 * 1024
_lock = threading.Lock()
_slicer: jobs.Slicer | None = None

router = APIRouter(prefix="/slicer", tags=["slicer"])


def get_slicer() -> jobs.Slicer:
    """The one slicer of this server, made when first needed. SlicerError when Orca is not installed."""
    if engine.find() is None:
        raise SlicerError("not_installed", "This server was set up without a slicer.")
    return get_models()


def get_models() -> jobs.Slicer:
    """[get_slicer] for reading files and keeping models, which needs no Orca: a phone's server has none, and its app slices by itself."""
    global _slicer
    orca = engine.find()
    with _lock:
        if _slicer is None or _slicer.orca != orca:
            _slicer = jobs.Slicer(orca)
        return _slicer


def reset() -> None:
    """Stops everything and forgets it (tests)."""
    global _slicer
    with _lock:
        old, _slicer = _slicer, None
    if old:
        old.close()


@router.get("/info")
def info() -> dict:
    orca = engine.find()
    version = orca.version if orca else None
    return {
        "available": orca is not None,
        "engine": "OrcaSlicer",
        "version": version,
        "licence": "AGPL-3.0",
        "source_url": engine.SOURCE_URL.format(version=version) if version else "https://github.com/OrcaSlicer/OrcaSlicer",
    }


@router.get("/printers")
def printers() -> list[dict]:
    try:
        found = get_slicer().library.printers().values()
    except SlicerError as exc:
        raise exc.http() from None
    return [{"id": p.id, "maker": p.maker, "name": p.name, "nozzle_mm": p.nozzle_mm, "checked": p.checked} for p in found]


def _printer(library: profiles.Library, given) -> dict:
    p = library.printer(given)
    qualities, default = library.qualities(p)
    machine = library.machine(p)
    return {
        "id": p.id,
        "maker": p.maker,
        "name": p.name,
        "nozzle_mm": p.nozzle_mm,
        "outline": p.outline,
        "excluded": p.excluded,
        "height_mm": p.height_mm,
        "max_nozzle_c": p.limits.max_nozzle_c,
        "max_bed_c": p.limits.max_bed_c,
        "limits_confirmed": p.limits.confirmed,
        "max_speed_mm_s": settings.number(machine.get("machine_max_speed_x")) or 500,
        "max_acceleration_mm_s2": more_settings.highest_acceleration(machine),
        "qualities": [{"id": q.id, "name": q.name, "layer_height_mm": q.layer_height_mm} for q in qualities],
        "default_quality": default,
    }


def _filaments(library: profiles.Library, given) -> list[dict]:
    found = library.filaments(library.printer(given))
    return [{"id": f.id, "name": f.name, "type": f.type, "nozzle_low_c": f.nozzle_low_c, "nozzle_high_c": f.nozzle_high_c} for f in found]


def _defaults(library: profiles.Library, printer, filament, quality) -> dict:
    p = library.printer(printer)
    chosen = jobs.chosen_profiles(library, p, library.filament(p, filament), library.quality(p, quality))
    usual = settings.defaults(chosen)
    fastest = settings.fastest_mm_s(chosen.machine, usual)
    return {
        "settings": usual.agreed(),
        "more": more_settings.offered(chosen, more_settings.room_of(p, chosen.machine, fastest)),
        "wall_line_mm": settings.wall_line_mm(chosen.process, p.nozzle_mm),
        "filament_g_cm3": settings.number(chosen.filament.get("filament_density")) or 1.24,
        "max_flow_mm3_s": settings.number(chosen.filament.get("filament_max_volumetric_speed")) or None,  # Orca slows down to it by itself
        "max_speed_mm_s": fastest,
    }


def _from_library(work) -> dict | list:
    try:
        return work(get_slicer().library)
    except SlicerError as exc:
        raise exc.http() from None


@router.get("/printers/{printer_id}")
def printer(printer_id: str) -> dict:
    return _from_library(lambda library: _printer(library, printer_id))


@router.get("/printers/{printer_id}/filaments")
def filaments(printer_id: str) -> list[dict]:
    return _from_library(lambda library: _filaments(library, printer_id))


@router.get("/printers/{printer_id}/code")
def code(printer_id: str) -> dict:
    """The maker's own start and end code as it is in Orca, to be shown to somebody who bases a printer on this one."""

    def read(library: profiles.Library) -> dict:
        machine = library.machine(library.printer(printer_id))
        return {end: profiles.first_text(machine.get(f"machine_{end}_gcode")) for end in ("start", "end")}

    return _from_library(read)


@router.get("/defaults")
def defaults(printer: str = "", filament: str = "", quality: str = "") -> dict:
    return _from_library(lambda library: _defaults(library, printer, filament, quality))


async def _read_body(request: Request, most: int, write) -> None:
    """Hands the body on piece by piece and stops as soon as it is too long."""
    size = 0
    async for piece in request.stream():
        size += len(piece)
        if size > most:
            raise SlicerError("too_large", f"That is more than the {most // (1024 * 1024)} MB the slicer takes.")
        write(piece)


@router.post("/models")
async def add_model(request: Request) -> dict:
    path = None
    try:
        slicer = await run_in_threadpool(get_slicer)
        path = await run_in_threadpool(slicer.upload_path)
        with open(path, "wb") as f:
            await _read_body(request, jobs.MAX_MODEL_BYTES, f.write)
        model = await run_in_threadpool(slicer.add_model, path)
    except SlicerError as exc:
        raise exc.http() from None
    finally:
        if path:
            path.unlink(missing_ok=True)  # also when the sender went away half way
    return {"model_id": model.id, **asdict(model.info)}


@router.get("/models/{model_id}")
def get_model(model_id: str) -> FileResponse:
    """The model as binary STL: how the app gets the shape of a body that `slicer-models` made (docs/slicer-worker-briefs.md, "Added by D3")."""
    try:
        path = get_models().model_file(model_id)
    except SlicerError as exc:
        raise exc.http() from None
    return FileResponse(path, media_type="model/stl", filename="part.stl")


@router.post("/files")
async def add_file(request: Request, kind: str = "") -> dict:
    """A STEP, IGES or `.didsa` file, to have a model made of each of its solids (docs/slicer-worker-briefs.md, "Added by S1")."""
    one = None
    try:
        files = (await run_in_threadpool(get_models)).files
        one = await run_in_threadpool(files.begin, kind)
        with open(one.file, "wb") as f:
            await _read_body(request, MAX_FILE_BYTES, f.write)
        files.start(one)
    except SlicerError as exc:
        raise exc.http() from None
    finally:
        if one:
            files.give_up(one)  # if it was refused, or the sender went away half way
    return {"file_id": one.id}


@router.post("/join")
async def join(request: Request) -> dict:
    """`{models: [...]}`, models that this server made of solids: one model of them all, joined where they touch ("Added by S2"). It is asked about at
    `/files/{file_id}`."""
    try:
        asked = _asked(await read_json(request)).get("models")
        files = (await run_in_threadpool(get_models)).files
        return {"file_id": (await run_in_threadpool(files.join, asked)).id}
    except SlicerError as exc:
        raise exc.http() from None


@router.get("/files/{file_id}")
def file(file_id: str) -> dict:
    try:
        return get_models().files.about(file_id)
    except SlicerError as exc:
        raise exc.http() from None


@router.delete("/files/{file_id}", status_code=204)
def delete_file(file_id: str) -> Response:
    try:
        get_models().files.drop(file_id)
    except SlicerError as exc:
        raise exc.http() from None
    return Response(status_code=204)


async def read_json(request: Request):
    """Read by hand, not by a model class, so that every mistake is answered in the slicer's own error shape."""
    body = bytearray()
    await _read_body(request, _MAX_REQUEST_BYTES, body.extend)
    try:
        return json.loads(bytes(body))
    except (ValueError, RecursionError):
        raise SlicerError("bad_request", "The request is not in a form the slicer can read.") from None


async def _answer(request: Request, work):
    """What `work(slicer, the request's JSON)` gives, done in a thread."""
    try:
        slicer = await run_in_threadpool(get_slicer)
        return await run_in_threadpool(work, slicer, await read_json(request))
    except SlicerError as exc:
        raise exc.http() from None


def _asked(order) -> dict:
    if not isinstance(order, dict):
        raise SlicerError("bad_request", "The request is not in a form the slicer can read.")
    return order


# The same three for a printer or filament of the user's own, which is sent whole.


@router.post("/printer")
async def printer_of_ones_own(request: Request) -> dict:
    return await _answer(request, lambda slicer, asked: _printer(slicer.library, _asked(asked).get("printer")))


@router.post("/filaments")
async def filaments_of_ones_own(request: Request) -> list[dict]:
    return await _answer(request, lambda slicer, asked: _filaments(slicer.library, _asked(asked).get("printer")))


@router.post("/defaults")
async def defaults_of_ones_own(request: Request) -> dict:
    return await _answer(request, lambda slicer, asked: _defaults(slicer.library, *(_asked(asked).get(k) for k in ("printer", "filament", "quality"))))


@router.post("/jobs")
async def add_job(request: Request) -> dict:
    return {"job_id": (await _answer(request, lambda slicer, order: slicer.submit(slicer.prepare(order)))).id}


@router.post("/arrange")
async def arrange(request: Request) -> dict:
    return {"items": await _answer(request, jobs.Slicer.arrange)}


@router.post("/orient")
async def orient(request: Request) -> dict:
    return {"candidates": await _answer(request, jobs.Slicer.orient)}


@router.get("/jobs/{job_id}")
def job(job_id: str) -> dict:
    try:
        found = get_slicer().job(job_id)
    except SlicerError as exc:
        raise exc.http() from None
    return {"state": found.state, "error": found.error, "result": found.result}


@router.post("/jobs/{job_id}/hurry", status_code=204)
def hurry_job(job_id: str) -> Response:
    try:
        get_slicer().hurry(job_id)
    except SlicerError as exc:
        raise exc.http() from None
    return Response(status_code=204)


@router.get("/jobs/{job_id}/gcode")
def gcode(job_id: str) -> FileResponse:
    try:
        found = get_slicer().job(job_id)
        if found.state != "done":
            raise SlicerError("not_ready", "This job has no file to give: it is not finished, or it did not work.")
    except SlicerError as exc:
        raise exc.http() from None
    return FileResponse(found.gcode, media_type="text/x-gcode", filename="part.gcode")


@router.delete("/jobs/{job_id}", status_code=204)
def delete_job(job_id: str) -> Response:
    try:
        get_slicer().delete(job_id)
    except SlicerError as exc:
        raise exc.http() from None
    return Response(status_code=204)
