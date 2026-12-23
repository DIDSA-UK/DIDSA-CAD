"""The slicer's queue and files: one job runs at a time, up to ten wait, and everything is gone an hour after it was last used.

One background thread runs the jobs and clears up. It is started when first needed. All of it is lost at a restart, files included.
"""

import atexit
import json
import logging
import os
import shutil
import tempfile
import threading
import time
import uuid
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from app.slicer import engine, gcode_check, models, settings
from app.slicer.errors import SlicerError
from app.slicer.profiles import Filament, Library, Printer, Quality

log = logging.getLogger(__name__)

KEEP_S = 3600.0
MAX_WAITING = 10
MAX_PARTS = 50
MAX_MODEL_BYTES = 200 * 1024 * 1024
_FOLDER = "didsa-slicer-"
_ours: set[Path] = set()  # folders this process is using


def _from_environment(name: str, default: float) -> float:
    try:
        value = float(os.environ.get(name, ""))
    except ValueError:
        return default
    return value if value > 0 else default


@dataclass(eq=False)
class Model:
    id: str
    path: Path
    info: models.MeshInfo
    used: float
    jobs: int = 0  # how many unfinished jobs need the file


@dataclass(eq=False)
class Job:
    id: str
    folder: Path
    printer: Printer
    profiles: settings.Profiles
    parts: list  # [(Model, matrix)]
    state: str = "queued"
    error: dict | None = None
    result: dict | None = None
    used: float = 0.0
    cancel: threading.Event = field(default_factory=threading.Event)

    @property
    def gcode(self) -> Path:
        return self.folder / "part.gcode"


@dataclass(frozen=True)
class Order:
    """A request for a job that has passed every check before slicing."""

    printer: Printer
    profiles: settings.Profiles
    parts: list


def chosen_profiles(library: Library, printer: Printer, filament: Filament, quality: Quality) -> settings.Profiles:
    return settings.Profiles(
        machine=library.machine(printer),
        process=library.flatten(printer.maker_key, "process", quality.key),
        filament=library.flatten(filament.maker_key, "filament", filament.key),
    )


class Slicer:
    def __init__(self, orca: engine.Orca, clock: Callable[[], float] = time.monotonic):
        self.orca = orca
        self.library = Library(orca.profiles)
        self.time_limit = _from_environment("SLICER_TIME_LIMIT_S", 300)
        self.memory_limit = int(_from_environment("SLICER_MEMORY_LIMIT_MB", 1536) * 1024 * 1024)
        self.disk_limit = int(_from_environment("SLICER_DISK_LIMIT_MB", 2048) * 1024 * 1024)
        self.clock = clock
        self._lock = threading.Condition()
        self._root: Path | None = None
        self._models: dict[str, Model] = {}
        self._jobs: dict[str, Job] = {}
        self._waiting: deque[Job] = deque()
        self._running: Job | None = None
        self._thread: threading.Thread | None = None
        self._closed = False
        atexit.register(self.close)

    # --- folders and clearing up ---

    @property
    def root(self) -> Path:
        with self._lock:
            if self._root is None:
                _clear_left_behind()
                self._root = Path(tempfile.mkdtemp(prefix=f"{_FOLDER}{os.getpid()}-"))
                _ours.add(self._root)
            return self._root

    def close(self) -> None:
        """Stops the running job and deletes every file."""
        with self._lock:
            self._closed = True
            for job in self._jobs.values():
                job.cancel.set()
            self._lock.notify_all()
            thread = self._thread
        if thread and thread is not threading.current_thread():
            thread.join(10)
        if self._root:
            shutil.rmtree(self._root, ignore_errors=True)
            _ours.discard(self._root)
        atexit.unregister(self.close)

    def _drop_model(self, model: Model) -> None:
        self._models.pop(model.id, None)
        model.path.unlink(missing_ok=True)

    def _drop_job(self, job: Job) -> None:
        self._jobs.pop(job.id, None)
        shutil.rmtree(job.folder, ignore_errors=True)

    def _finished(self) -> list[Job]:
        return [j for j in self._jobs.values() if j.state not in ("queued", "running")]

    def sweep(self) -> None:
        with self._lock:
            old = self.clock() - KEEP_S
            for model in [m for m in self._models.values() if not m.jobs and m.used < old]:
                self._drop_model(model)
            for job in [j for j in self._finished() if j.used < old]:
                self._drop_job(job)
            # Too much on the disk: the longest unused go first. The app sends a model again when it is told it has gone.
            sizes = {m.id: m.path.stat().st_size for m in self._models.values()}
            sizes |= {j.id: j.gcode.stat().st_size for j in self._finished() if j.gcode.exists()}
            total = sum(sizes.values())
            idle = [m for m in self._models.values() if not m.jobs] + [j for j in self._finished() if j.id in sizes]
            for item in sorted(idle, key=lambda i: i.used)[:-1]:
                if total <= self.disk_limit:
                    break
                total -= sizes[item.id]
                self._drop_model(item) if isinstance(item, Model) else self._drop_job(item)

    # --- models ---

    def upload_path(self) -> Path:
        return self.root / f"upload-{uuid.uuid4().hex}"

    def add_model(self, uploaded: Path) -> Model:
        model_id = uuid.uuid4().hex
        path = self.root / f"model-{model_id}.stl"
        try:
            info = models.store_stl(uploaded, path)
        except BaseException:
            path.unlink(missing_ok=True)
            raise
        with self._lock:
            model = self._models[model_id] = Model(model_id, path, info, self.clock())
            self._start_thread()
        self.sweep()
        return model

    # --- jobs ---

    def prepare(self, request) -> Order:
        """Every check that can be made before slicing. Raises SlicerError."""
        if not isinstance(request, dict):
            raise SlicerError("bad_request", "The request is not in a form the slicer can read.")
        printer = self.library.printer(request.get("printer"))
        filament = self.library.filament(printer, request.get("filament"))
        quality = self.library.quality(printer, request.get("quality"))
        profiles = chosen_profiles(self.library, printer, filament, quality)
        chosen = settings.read(request.get("settings") or {}, settings.defaults(profiles), printer, profiles.machine)
        ready = settings.build(profiles, chosen, printer.limits)

        items = request.get("items")
        if not isinstance(items, list) or not items:
            raise SlicerError("bad_request", "There is nothing on the plate to slice.", "items")
        if len(items) > MAX_PARTS:
            raise SlicerError("too_large", f"No more than {MAX_PARTS} parts can be sliced at once.", "items")
        parts = []
        for i, item in enumerate(items):
            where = f"items[{i}]"
            if not isinstance(item, dict):
                raise SlicerError("bad_request", "One of the parts is not in a form the slicer can read.", where)
            parts.append((self._model(item.get("model_id"), where), models.read_matrix(item.get("matrix"), f"{where}.matrix")))
        if sum(m.info.triangles for m, _ in parts) * models.TRIANGLE.itemsize > MAX_MODEL_BYTES:
            raise SlicerError("too_large", "The parts have too much detail to slice together.", "items")

        room, placed = _skirt_mm(ready.process), []
        for i, (model, matrix) in enumerate(parts):
            if not model.info.closed:
                raise SlicerError("mesh_open", "The model has holes in its surface, so the slicer cannot tell inside from outside.", f"items[{i}]")
            try:
                placed.append(models.check_place(model.path, matrix, printer, f"items[{i}]"))
            except FileNotFoundError:
                raise _expired(f"items[{i}]") from None
        everything = models.Placed(np.min([p.low for p in placed], 0), np.max([p.high for p in placed], 0))
        if room and not _has_room(printer, everything, room):
            # The line Orca draws round all the parts first would leave the plate or cross an area kept clear, though the parts themselves fit.
            ready.process["skirt_loops"] = "0"
        return Order(printer, ready, parts)

    def _model(self, model_id, where: str) -> Model:
        with self._lock:
            model = self._models.get(model_id) if isinstance(model_id, str) else None
            if model is None or (not model.jobs and model.used < self.clock() - KEEP_S):
                raise _expired(where)
            model.used = self.clock()
            return model

    def submit(self, order: Order) -> Job:
        root = self.root
        with self._lock:
            if len(self._waiting) >= MAX_WAITING:
                raise SlicerError("queue_full", "The server has a lot to slice already. Try again in a few minutes.")
            for i, (model, _) in enumerate(order.parts):
                if model.id not in self._models:
                    raise _expired(f"items[{i}]")
            job_id = uuid.uuid4().hex
            job = Job(job_id, root / f"job-{job_id}", order.printer, order.profiles, order.parts, used=self.clock())
            for model, _ in job.parts:
                model.jobs += 1
            self._jobs[job_id] = job
            self._waiting.append(job)
            self._start_thread()
            self._lock.notify_all()
            return job

    def job(self, job_id: str) -> Job:
        with self._lock:
            job = self._jobs.get(job_id)
            if job is None or (job in self._finished() and job.used < self.clock() - KEEP_S):
                raise SlicerError("unknown_job", "The server no longer has this job. Slice it again.")
            job.used = self.clock()
            return job

    def delete(self, job_id: str) -> None:
        """Cancels a job that is waiting or running (it stays, as `cancelled`), and forgets a finished one."""
        with self._lock:
            job = self.job(job_id)
            if job.state == "queued":
                self._waiting.remove(job)
                self._end(job, "cancelled")
            elif job.state == "running":
                job.cancel.set()
                job.state = "cancelled"  # the thread stops the program within a tenth of a second and deletes the files
            else:
                self._drop_job(job)

    # --- the thread ---

    def _start_thread(self) -> None:
        if self._thread is None and not self._closed:
            self._thread = threading.Thread(target=self._work, name="slicer", daemon=True)
            self._thread.start()

    def _work(self) -> None:
        while True:
            with self._lock:
                if not self._waiting and not self._closed:
                    self._lock.wait(60)
                if self._closed:
                    return
                job = self._waiting.popleft() if self._waiting else None
                if job:
                    job.state, self._running = "running", job
            if job:
                self._do(job)
            try:
                self.sweep()
            except OSError:
                pass  # the disk will be looked at again in a minute

    def _do(self, job: Job) -> None:
        state, error, result = "failed", None, None
        try:
            result = self._slice(job)
            state = "done"
        except engine.Cancelled:
            state = "cancelled"
        except SlicerError as exc:
            error = exc.body()
        except Exception as exc:  # noqa: BLE001 - whatever went wrong, the next job must still run
            if not job.cancel.is_set():
                log.exception("slicer: a job failed")
            error = SlicerError("slicer_failed", f"Something went wrong on the server while slicing ({type(exc).__name__}).").body()
        with self._lock:
            self._running = None
            if job.cancel.is_set():
                state, error, result = "cancelled", None, None
            self._end(job, state, error, result)

    def _end(self, job: Job, state: str, error: dict | None = None, result: dict | None = None) -> None:
        if state != "done":
            shutil.rmtree(job.folder, ignore_errors=True)
        job.state, job.error, job.result, job.used = state, error, result, self.clock()
        for model, _ in job.parts:
            model.jobs -= 1
            model.used = max(model.used, self.clock())

    def _slice(self, job: Job) -> dict:
        deadline = time.monotonic() + self.time_limit

        def tick() -> None:
            if job.cancel.is_set():
                raise engine.Cancelled
            if time.monotonic() > deadline:
                raise engine.timed_out()

        work = job.folder / "work"
        work.mkdir(parents=True)
        for kind in ("machine", "process", "filament"):
            (work / f"{kind}.json").write_text(json.dumps(getattr(job.profiles, kind)), encoding="utf-8")
        files = []
        for i, (model, matrix) in enumerate(job.parts, 1):
            tick()
            files.append(work / f"part{i}.stl")
            models.write_moved(model.path, matrix, files[-1])
        gcode, said = engine.run(self.orca, work, files, deadline, self.memory_limit, job.cancel.is_set)
        for file in files:
            file.unlink()

        printer = job.printer
        with open(gcode, encoding="utf-8", errors="replace") as f:
            report = gcode_check.check(
                f,
                printer.outline,
                printer.height_mm,
                printer.limits.max_nozzle_c,
                printer.limits.max_bed_c,
                excluded=printer.excluded,
                klipper_like=printer.klipper_like,
                macros_expected=not printer.checked,
                tick=tick,
            )
        if report.problems:
            raise SlicerError("unsafe_gcode", gcode_check.explain(report.problems))
        totals = engine.read_totals(gcode)
        os.replace(gcode, job.gcode)
        shutil.rmtree(work, ignore_errors=True)
        return {
            **totals,
            "gcode_bytes": job.gcode.stat().st_size,
            "supports_needed": engine.supports_needed(said),
            "check": report.verdict,
        }


def _expired(where: str) -> SlicerError:
    return SlicerError("model_expired", "The server no longer has this model. Send it again.", where)


_WIDEST_AUTO_BRIM_MM = 18  # 17.2 was the most Orca gave thin towers and walls, however tall


def _skirt_mm(process: dict) -> float:
    """At most how far outside the parts Orca's first outline is drawn, which goes round the bed grip and supports too. 0 for none."""
    loops = settings.number(process.get("skirt_loops"), 1) or 0
    if not loops:
        return 0.0
    room = (settings.number(process.get("skirt_distance"), 2) or 0) + loops + 0.5
    if process["brim_type"] == "auto_brim":
        room += _WIDEST_AUTO_BRIM_MM  # Orca picks the width itself, whatever the profile says
    elif process["brim_type"] != "no_brim":
        room += settings.number(process.get("brim_width"), 0) or 0
    return room + (10 if process["enable_support"] == "1" else 0)


def _has_room(printer: Printer, placed: models.Placed, room: float) -> bool:
    (x0, y0), (x1, y1) = placed.low[:2] - room, placed.high[:2] + room
    corners = np.array([[x0, y0], [x1, y0], [x1, y1], [x0, y1]])
    halves = corners[[[0, 1, 2], [0, 2, 3]]]
    return bool(models.within(printer.outline, corners[:, 0], corners[:, 1]).all()) and not any(models.overlaps(a, halves) for a in printer.excluded)


def _clear_left_behind() -> None:
    """Folders of a backend that was killed before it could clear up."""
    for folder in Path(tempfile.gettempdir()).glob(f"{_FOLDER}*"):
        pid = folder.name[len(_FOLDER) :].split("-")[0]
        if not pid.isdigit() or folder in _ours:
            continue
        try:
            if int(pid) != os.getpid():
                os.kill(int(pid), 0)
                continue  # still running
        except ProcessLookupError:
            pass
        except OSError:
            continue  # somebody else's
        shutil.rmtree(folder, ignore_errors=True)
