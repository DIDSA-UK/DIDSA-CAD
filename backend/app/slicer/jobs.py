"""The slicer's queue and files: one job runs at a time, up to ten wait, and everything is gone an hour after it was last used.

Jobs nobody is waiting for (`background`) have a queue of their own. One runs only while no other job waits, and is stopped, to start again
later, as soon as one does.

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
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from app.slicer import arrange, engine, files, gcode_check, models, orient, outline, settings
from app.slicer.errors import SlicerError
from app.slicer.profiles import Filament, Library, Printer, Quality

log = logging.getLogger(__name__)

KEEP_S = 3600.0
MAX_WAITING = 10
MAX_BEHIND = 8  # background jobs waiting
MAX_PARTS = arrange.MOST_ON_PLATE
MAX_ARRANGED = 200  # parts on all the plates together
MAX_GAP_MM = 100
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
    matrix: list | None = None  # where the solid it was made of stands, if [solid] is there

    @property
    def solid(self) -> Path:
        """The solid itself, for joining it to others. Not of a mesh that was sent."""
        return self.path.with_suffix(".brep")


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
    background: bool = False
    cancel: threading.Event = field(default_factory=threading.Event)
    give_way: threading.Event = field(default_factory=threading.Event)

    def stopped(self) -> bool:
        return self.cancel.is_set() or self.give_way.is_set()

    @property
    def gcode(self) -> Path:
        return self.folder / "part.gcode"


@dataclass(frozen=True)
class Order:
    """A request for a job that has passed every check that takes no time. Where the parts stand is checked in the job."""

    printer: Printer
    profiles: settings.Profiles
    parts: list
    background: bool = False


def chosen_profiles(library: Library, printer: Printer, filament: Filament, quality: Quality) -> settings.Profiles:
    return settings.Profiles(
        machine=library.machine(printer),
        process=library.process(printer, quality.key),
        filament=library.filament_profile(printer, filament),
        own_bed=library.own_bed(printer, filament),
    )


class Slicer:
    """[orca] is None on a server without it, which can still make models of files, but not slice them."""

    def __init__(self, orca: engine.Orca | None, clock: Callable[[], float] = time.monotonic):
        self.orca = orca
        self.library = Library(orca.profiles) if orca else None
        self.time_limit = _from_environment("SLICER_TIME_LIMIT_S", 300)
        self.memory_limit = int(_from_environment("SLICER_MEMORY_LIMIT_MB", 1536) * 1024 * 1024)
        self.disk_limit = int(_from_environment("SLICER_DISK_LIMIT_MB", 2048) * 1024 * 1024)
        self.quick_limit = _from_environment("SLICER_QUICK_LIMIT_S", 60)  # for all that is not slicing
        self.clock = clock
        self._beside = threading.Lock()
        self._lock = threading.Condition()
        self._root: Path | None = None
        self._models: dict[str, Model] = {}
        self._jobs: dict[str, Job] = {}
        self._waiting: deque[Job] = deque()
        self._behind: deque[Job] = deque()  # background jobs
        self._running: Job | None = None
        self._thread: threading.Thread | None = None
        self._closed = False
        self.files = files.Reader(self, _from_environment("SLICER_FILE_LIMIT_S", 300), KEEP_S)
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
        self.files.close()
        if self._root:
            shutil.rmtree(self._root, ignore_errors=True)
            _ours.discard(self._root)
        atexit.unregister(self.close)

    def _drop_model(self, model: Model) -> None:
        self._models.pop(model.id, None)
        model.path.unlink(missing_ok=True)
        model.solid.unlink(missing_ok=True)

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
            sizes = {m.id: m.path.stat().st_size + (m.solid.stat().st_size if m.matrix else 0) for m in self._models.values()}
            sizes |= {j.id: j.gcode.stat().st_size for j in self._finished() if j.gcode.exists()}
            total = sum(sizes.values())
            idle = [m for m in self._models.values() if not m.jobs] + [j for j in self._finished() if j.id in sizes]
            for item in sorted(idle, key=lambda i: i.used)[:-1]:
                if total <= self.disk_limit:
                    break
                total -= sizes[item.id]
                self._drop_model(item) if isinstance(item, Model) else self._drop_job(item)

    # --- work beside the queue ---

    @contextmanager
    def scratch(self) -> Iterator[Path]:
        """An empty folder, deleted afterwards."""
        folder = self.root / f"scratch-{uuid.uuid4().hex}"
        folder.mkdir()
        try:
            yield folder
        finally:
            shutil.rmtree(folder, ignore_errors=True)

    @contextmanager
    def beside(self) -> Iterator[tuple[float, Callable[[], None]]]:
        """For work that must not wait for a running slice: one at a time, so that at most one more program is using memory. Gives the time it must
        be done by, and a check to call now and then."""
        if not self._beside.acquire(timeout=self.quick_limit):
            raise SlicerError("queue_full", "The server is busy. Try again in a minute.")
        deadline = time.monotonic() + self.quick_limit

        def tick() -> None:
            if self._closed:
                raise engine.Cancelled
            if time.monotonic() > deadline:
                raise engine.timed_out()

        try:
            yield deadline, tick
        except engine.Cancelled:
            raise SlicerError("slicer_failed", "The server is being stopped.") from None
        finally:
            self._beside.release()

    def closing(self) -> bool:
        return self._closed

    @contextmanager
    def _in_use(self, found: list[Model]) -> Iterator[None]:
        """Keeps the models' files while they are read."""
        with self._lock:
            for i, model in enumerate(found):
                if model.id not in self._models:
                    raise _expired(f"items[{i}]" if len(found) > 1 else "model_id")
            for model in found:
                model.jobs += 1
        try:
            yield
        finally:
            with self._lock:
                for model in found:
                    model.jobs -= 1

    def _lay_out(self, printer: Printer, files: list[Path], options: list[str], folder: Path, deadline: float) -> list[engine.Laid]:
        """Orca's arranging or turning, with the printer's usual profiles, which it does not work without."""
        filaments = self.library.filaments(printer)
        qualities, default = self.library.qualities(printer)
        if not filaments:
            raise SlicerError("unknown_filament", "The slicer has no filament for this printer.", "printer")
        profiles = chosen_profiles(self.library, printer, filaments[0], next(q for q in qualities if q.id == default))
        ready = settings.build(profiles, settings.defaults(profiles), printer.limits)
        for kind in ("machine", "process", "filament"):
            (folder / f"{kind}.json").write_text(json.dumps(getattr(ready, kind)), encoding="utf-8")
        return engine.lay_out(self.orca, folder, files, options, deadline, self.memory_limit, self.closing)

    # --- models ---

    def upload_path(self) -> Path:
        return self.root / f"upload-{uuid.uuid4().hex}"

    def add_model(self, uploaded: Path) -> Model:
        return self.add_models([uploaded])[0]

    def add_models(self, files: list[Path], solids: list[tuple[Path, list]] | None = None) -> list[Model]:
        """Takes the files over. Either all of them become models or none. [solids]: what each was made of, and the 12 numbers of its place; one
        file may be several's."""
        root, added = self.root, []
        try:
            for i, file in enumerate(files):
                model_id = uuid.uuid4().hex
                path = root / f"model-{model_id}.stl"
                added.append(Model(model_id, path, None, 0.0, jobs=1))  # in use until all are in, so that clearing up leaves them
                added[-1].info = models.store_stl(file, path)
                if solids:
                    link_or_copy(solids[i][0], added[-1].solid)
                    added[-1].matrix = solids[i][1]
        except BaseException:
            for model in added:
                model.path.unlink(missing_ok=True)
                model.solid.unlink(missing_ok=True)
            raise
        with self._lock:
            for model in added:
                model.used = self.clock()
                self._models[model.id] = model
            self._start_thread()
        try:
            self.sweep()
        finally:
            with self._lock:
                for model in added:
                    model.jobs -= 1
        return added

    # --- jobs ---

    def prepare(self, request) -> Order:
        """Every check that can be made at once. Raises SlicerError."""
        if not isinstance(request, dict):
            raise SlicerError("bad_request", "The request is not in a form the slicer can read.")
        printer = self.library.printer(request.get("printer"))
        filament = self.library.filament(printer, request.get("filament"))
        quality = self.library.quality(printer, request.get("quality"))
        profiles = chosen_profiles(self.library, printer, filament, quality)
        chosen = settings.read(request.get("settings") or {}, settings.defaults(profiles), printer, profiles)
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

        for i, (model, _) in enumerate(parts):
            if not model.info.closed:
                raise SlicerError("mesh_open", "The model has holes in its surface, so the slicer cannot tell inside from outside.", f"items[{i}]")
        background = request.get("background", False)
        if not isinstance(background, bool):
            raise SlicerError("bad_request", "The request is not in a form the slicer can read.", "background")
        return Order(printer, ready, parts, background)

    def arrange(self, request) -> list[dict]:
        """Places for all the parts, on as many plates as they need. Those marked `keep` stay where they are, on the first."""
        if not isinstance(request, dict):
            raise SlicerError("bad_request", "The request is not in a form the slicer can read.")
        printer = self.library.printer(request.get("printer"))
        gap = request.get("gap_mm", arrange.ORCA_GAP_MM)
        if not models.usable(gap) or not 0 <= gap <= MAX_GAP_MM:
            raise SlicerError("out_of_range", f"The gap must be between 0 and {MAX_GAP_MM} mm.", "gap_mm")
        items = request.get("items")
        if not isinstance(items, list) or not items:
            raise SlicerError("bad_request", "There is nothing to arrange.", "items")
        if len(items) > MAX_ARRANGED:
            raise SlicerError("too_large", f"No more than {MAX_ARRANGED} parts can be arranged at once.", "items")
        parts, keep, fields = [], [], [f"items[{i}]" for i in range(len(items))]
        for item, where in zip(items, fields):
            if not isinstance(item, dict) or not isinstance(item.get("keep", False), bool):
                raise SlicerError("bad_request", "One of the parts is not in a form the slicer can read.", where)
            parts.append((self._model(item.get("model_id"), where), models.read_matrix(item.get("matrix"), f"{where}.matrix")))
            keep.append(item.get("keep", False))
        with self._in_use([model for model, _ in parts]), self.beside() as (deadline, tick):
            return self._arrange(printer, float(gap), parts, keep, fields, deadline, tick)

    def _arrange(self, printer: Printer, gap: float, parts: list, keep: list, fields: list, deadline: float, tick: Callable[[], None]) -> list[dict]:
        kept, others = [i for i in range(len(parts)) if keep[i]], [i for i in range(len(parts)) if not keep[i]]
        _check_places([parts[i] for i in kept], printer, [fields[i] for i in kept], tick)
        if len(kept) > MAX_PARTS:
            raise SlicerError("too_large", f"No more than {MAX_PARTS} parts can stay on one plate.", "items")
        outlines = _outlines(parts, fields, tick)
        for part, where in zip(outlines, fields):
            if not len(part.sides):
                raise SlicerError("bad_model", "This part has no thickness.", where)
        for i in others:
            if outlines[i].high_z - outlines[i].low_z > printer.height_mm + 0.01:
                raise SlicerError("too_tall", f"This part is taller than the {printer.height_mm:g} mm the printer can print.", fields[i])

        def moved(spots: list[arrange.Spot]) -> list[tuple[int, np.ndarray]]:
            out = [(0, matrix) for _, matrix in parts]
            for i, spot in zip(others, spots):
                turned = spot.turn @ parts[i][1]
                low = (outlines[i].sides.reshape(-1, 2) @ spot.turn[:2, :2].T).min(0) / outline.UM
                turned[:, 3] += [spot.x / outline.UM - low[0], spot.y / outline.UM - low[1], -outlines[i].low_z]
                out[i] = (spot.plate, turned)
            return out

        def check(places: list[tuple[int, np.ndarray]]) -> None:
            for plate in range(max(p for p, _ in places) + 1):
                here = [i for i, (p, _) in enumerate(places) if p == plate]
                _check_places([(parts[i][0], places[i][1]) for i in here], printer, [fields[i] for i in here], tick)

        places = None
        if others and not kept and gap >= arrange.ORCA_GAP_MM:
            with self.scratch() as folder:

                # Half the time at most, as in `orient`: our own packer can still answer when Orca is too slow with these parts.
                until = min(deadline, time.monotonic() + self.quick_limit / 2)

                def run(files: list[Path], options: list[str]) -> list[engine.Laid]:
                    return self._lay_out(printer, files, options, folder, until)

                try:
                    spots = arrange.with_orca(run, folder, [outlines[i] for i in others], printer, gap)
                    if spots:
                        places = moved(spots)
                        check(places)
                except SlicerError as exc:
                    log.info("slicer: Orca did not arrange these parts (%s)", exc.message)
                    places = None
        if places is None:
            names = [(parts[i][0].id, parts[i][1][:, :3].tobytes()) for i in others]
            spots = arrange.pack([outlines[i] for i in others], names, [outlines[i] for i in kept], printer, gap, tick, [fields[i] for i in others])
            places = moved(spots)
            check(places)
        return [{"plate": plate, "matrix": matrix.reshape(-1).tolist()} for plate, matrix in places]

    def orient(self, request) -> list[dict]:
        """Ways up worth trying, each standing in the middle of the plate."""
        if not isinstance(request, dict):
            raise SlicerError("bad_request", "The request is not in a form the slicer can read.")
        printer = self.library.printer(request.get("printer"))
        model = self._model(request.get("model_id"), "model_id")
        edge = outline.of_polygon(printer.outline)
        middle = (edge.low + edge.high) / 2 / outline.UM

        with self._in_use([model]), self.beside() as (deadline, tick):
            size = np.array(model.info.size_mm)
            best = None
            with self.scratch() as folder:
                file = folder / "part.stl"
                low = np.min([v.min((0, 1)) for v in models.moved(model.path, np.eye(3, 4))], axis=0)
                models.write_moved(model.path, np.column_stack([np.eye(3), -low - size / 2]), file)
                try:
                    # Half the time at most: the flat faces can still be answered when Orca cannot cope with the part.
                    until = min(deadline, time.monotonic() + self.quick_limit / 2)
                    turn = self._lay_out(printer, [file], ["--orient", "1", "--arrange", "0"], folder, until)[0].matrix[:, :3]
                    if np.allclose(turn @ turn.T, np.eye(3), atol=1e-6) and np.linalg.det(turn) > 0:
                        best = turn
                except SlicerError as exc:
                    log.info("slicer: Orca did not choose a way up (%s)", exc.message)

            placed: dict[bytes, np.ndarray] = {}

            def fits(turn: np.ndarray) -> bool:
                for degrees in (0, 90, 45):
                    tick()
                    matrix = np.column_stack([outline.turn_matrix(degrees) @ turn, np.zeros(3)])
                    pieces = [(v.min((0, 1)), v.max((0, 1))) for v in models.moved(model.path, matrix)]
                    low, high = np.min([p[0] for p in pieces], 0), np.max([p[1] for p in pieces], 0)
                    matrix[:, 3] = [*(middle - (low[:2] + high[:2]) / 2), -low[2]]
                    try:
                        models.check_place(model.path, matrix, printer, "model_id")
                    except SlicerError as exc:
                        if exc.code == "too_tall":
                            return False
                        continue
                    placed[turn.tobytes()] = matrix
                    return True
                return False

            ways = orient.choose(model.path, best, fits, tick)
        return [{"matrix": placed[way.turn.tobytes()].reshape(-1).tolist(), "note": way.note} for way in ways]

    def model_file(self, model_id: str) -> Path:
        """Being asked for counts as use, so clearing up leaves it for the next hour, unless the disk is full."""
        return self._model(model_id, "model_id").path

    def copy_solids(self, model_ids: list, folder: Path) -> list[dict]:
        """The solids of those models as files in [folder], and where each stands."""
        found = [self._model(model_id, f"models[{i}]") for i, model_id in enumerate(model_ids)]
        for i, model in enumerate(found):
            if not model.matrix:
                raise SlicerError("not_solid", "Only solids of a design or of a CAD file can be joined.", f"models[{i}]")
        with self._in_use(found):
            for i, model in enumerate(found):
                link_or_copy(model.solid, folder / f"{i}.brep")
        return [{"solid": f"{i}.brep", "matrix": model.matrix} for i, model in enumerate(found)]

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
            queue, most = (self._behind, MAX_BEHIND) if order.background else (self._waiting, MAX_WAITING)
            if len(queue) >= most:
                raise _queue_full()
            for i, (model, _) in enumerate(order.parts):
                if model.id not in self._models:
                    raise _expired(f"items[{i}]")
            job_id = uuid.uuid4().hex
            job = Job(job_id, root / f"job-{job_id}", order.printer, order.profiles, order.parts, used=self.clock(), background=order.background)
            for model, _ in job.parts:
                model.jobs += 1
            self._jobs[job_id] = job
            queue.append(job)
            self._make_way()
            self._start_thread()
            self._lock.notify_all()
            return job

    def _make_way(self) -> None:
        """Stops a running background job when another job waits."""
        if self._waiting and self._running and self._running.background:
            self._running.give_way.set()

    def hurry(self, job_id: str) -> None:
        """Somebody is waiting for this background job now: it becomes a job like any other."""
        with self._lock:
            job = self.job(job_id)
            if not job.background:
                return
            if job in self._behind:
                if len(self._waiting) >= MAX_WAITING:
                    raise _queue_full()
                self._behind.remove(job)
                self._waiting.append(job)
            job.background = False  # one that is just being stopped joins the others when it has (`_do`)
            self._make_way()
            self._lock.notify_all()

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
                (self._waiting if job in self._waiting else self._behind).remove(job)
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
                if not self._waiting and not self._behind and not self._closed:
                    self._lock.wait(60)
                if self._closed:
                    return
                queue = self._waiting or self._behind
                job = queue.popleft() if queue else None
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
            if not job.stopped():
                log.exception("slicer: a job failed")
            error = SlicerError("slicer_failed", f"Something went wrong on the server while slicing ({type(exc).__name__}).").body()
        with self._lock:
            self._running = None
            if job.cancel.is_set():
                state, error, result = "cancelled", None, None
            elif job.give_way.is_set() and state != "done":
                job.give_way.clear()
                job.state = "queued"
                shutil.rmtree(job.folder, ignore_errors=True)
                self._behind.appendleft(job) if job.background else self._waiting.append(job)
                return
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
            if job.stopped():
                raise engine.Cancelled
            if time.monotonic() > deadline:
                raise engine.timed_out()

        changes = _look_over(job, tick)
        work = job.folder / "work"
        work.mkdir(parents=True)
        for kind in ("machine", "process", "filament"):
            (work / f"{kind}.json").write_text(json.dumps(getattr(job.profiles, kind) | (changes if kind == "process" else {})), encoding="utf-8")
        files = []
        for i, (model, matrix) in enumerate(job.parts, 1):
            tick()
            files.append(work / f"part{i}.stl")
            models.write_moved(model.path, matrix, files[-1], tick)
        gcode, said = engine.run(self.orca, work, files, deadline, self.memory_limit, job.stopped)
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
                fastest=printer.custom.max_speed_mm_s if printer.custom else None,
                strict=printer.other_plate,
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


def link_or_copy(source: Path, target: Path) -> None:
    try:
        os.link(source, target)
    except OSError:  # a disk that has no links
        shutil.copyfile(source, target)


def _expired(where: str) -> SlicerError:
    return SlicerError("model_expired", "The server no longer has this model. Send it again.", where)


def _queue_full() -> SlicerError:
    return SlicerError("queue_full", "The server has a lot to slice already. Try again in a few minutes.")


def _look_over(job: Job, tick: Callable[[], None]) -> dict:
    """Refuses parts that do not fit where they stand, or overlap. Goes through every triangle. Gives what must change in the print settings."""
    fields = [f"items[{i}]" for i in range(len(job.parts))]
    placed = _check_places(job.parts, job.printer, fields, tick)
    room = _skirt_mm(job.profiles.process)
    everything = models.Placed(np.min([p.low for p in placed], 0), np.max([p.high for p in placed], 0))
    if room and not _has_room(job.printer, everything, room):
        # The line Orca draws round all the parts first would leave the plate or cross an area kept clear, though the parts themselves fit.
        return {"skirt_loops": "0"}
    return {}


def _outlines(parts: list, fields: list[str], tick: Callable[[], None] = lambda: None) -> list[outline.Outline]:
    """The outline of each (model, matrix). Copies that are only moved are worked out once."""
    known: dict = {}
    out = []
    for i, (model, matrix) in enumerate(parts):
        key = (model.id, matrix[:, :3].tobytes(), matrix[2, 3])
        shift = np.rint(matrix[:2, 3] * outline.UM).astype(np.int64)
        if key not in known:
            unmoved = matrix.copy()
            unmoved[:2, 3] = 0
            try:
                known[key] = outline.of_model(model.path, unmoved, tick)
            except FileNotFoundError:
                raise _expired(fields[i]) from None
        out.append(known[key].shifted(*shift))
    return out


def _refuse_overlaps(parts: list, placed: list[models.Placed], fields: list[str], tick: Callable[[], None] = lambda: None) -> None:
    """Orca prints parts that overlap without a word, when they are sent the way we send them."""
    low, high = np.array([p.low[:2] for p in placed]), np.array([p.high[:2] for p in placed])
    near = (np.minimum(high[:, None], high[None]) - np.maximum(low[:, None], low[None]) > outline.OVERLAP_UM / outline.UM - 0.002).all(2)
    pairs = np.argwhere(np.triu(near, 1))
    if not len(pairs):
        return
    wanted = sorted(set(pairs.reshape(-1).tolist()))
    outlines = dict(zip(wanted, _outlines([parts[i] for i in wanted], [fields[i] for i in wanted], tick)))
    for a, b in pairs.tolist():
        tick()
        if outline.overlap(outlines[a], outlines[b], tick):
            numbers = [int(fields[i][6:-1]) + 1 for i in (a, b)]
            raise SlicerError("overlap", f"Part {numbers[1]} overlaps part {numbers[0]}. Move them apart.", fields[b])


def _check_places(parts: list, printer: Printer, fields: list[str], tick: Callable[[], None]) -> list[models.Placed]:
    placed = []
    for (model, matrix), where in zip(parts, fields):
        tick()
        try:
            placed.append(models.check_place(model.path, matrix, printer, where, tick))
        except FileNotFoundError:
            raise _expired(where) from None
    if len(placed) > 1:
        _refuse_overlaps(parts, placed, fields, tick)
    return placed


_WIDEST_AUTO_BRIM_MM = 18  # 17.2 was the most Orca gave thin towers and walls, however tall


def _skirt_mm(process: dict) -> float:
    """At most how far outside the parts Orca's first outline is drawn, which goes round the bed grip and supports too. 0 for none."""
    loops = settings.number(process.get("skirt_loops"), 1) or 0
    if not loops:
        return 0.0
    room = (settings.number(process.get("skirt_distance"), 2) or 0) + loops * max(settings.number(process.get("initial_layer_line_width"), 0) or 0, 1) + 0.5
    if process["brim_type"] == "auto_brim":
        room += _WIDEST_AUTO_BRIM_MM  # Orca picks the width itself, whatever the profile says
    elif process["brim_type"] != "no_brim":
        room += settings.number(process.get("brim_width"), 0) or 0
    if process["brim_type"] != "no_brim":
        room += max(settings.number(process.get("brim_object_gap"), 0) or 0, 0)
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
