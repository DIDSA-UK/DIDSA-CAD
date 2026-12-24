"""STEP, IGES and `.didsa` files, each solid of them made a model for the slicer (docs/slicer-worker-briefs.md, "Added by S1").

Reading one may take minutes on a small server, longer than some connections last, so it is a job to ask about, like slicing. The file is not to
be trusted: `app.document.file_solids` reads it in a program of its own, one at a time, within a limit of time, memory and size, and it may be
stopped at any moment. It has nothing to do with a document or a session.

Joining solids into one object ("Added by S2") is a job of the same kind: `app.document.solid_joiner` does it.
"""

import json
import logging
import os
import shutil
import signal
import threading
import time
import uuid
from dataclasses import asdict, dataclass, field
from pathlib import Path

from app.slicer import engine
from app.slicer.errors import SlicerError

log = logging.getLogger(__name__)

KINDS = ("step", "iges", "didsa")
MAX_FILE_BYTES = 100 * 1024 * 1024
MAX_FILES = 4  # being sent, waiting or being read, for all apps together
MAX_SOLIDS = 200
_SENDING_S = 1800.0  # one that takes longer to arrive has been given up

_JOIN = "join"  # not a kind of file
_NOT_JOINED = {
    "too_large": ("too_large", "Joined into one object, these parts have too much detail for this server. Choose fewer, or send them as separate parts."),
    "timed_out": ("timed_out", "Joining these parts took the server too long and was stopped. Choose fewer, or send them as separate parts."),
    "not_joined": ("not_joined", "The server could not join these parts into one object without mistakes, so it made none. Send them as separate parts, or side by side."),
    "damaged": ("not_joined", "The server could not join these parts into one object. Send them as separate parts, or side by side."),
}

_TOO_LARGE = ("too_large", "This file has too much in it, or too much detail, for this server. Save it in smaller pieces, or as an STL file.")
_TIMED_OUT = ("timed_out", "Reading this file took the server too long and was stopped. Save it in smaller pieces, or as an STL file.")
_WHY = {
    "too_large": _TOO_LARGE,
    "too_many": ("too_large", f"This file has more than {MAX_SOLIDS} solids in it. Save it in smaller pieces."),
    "damaged": ("bad_model", "The file is damaged, cut short, or not what its name says."),
    "other_version": ("bad_model", "The file was saved by another version of DIDSA CAD than this server knows. Update the app and the server, and save it again."),
}


@dataclass(eq=False)
class Reading:
    id: str
    kind: str
    folder: Path
    used: float
    state: str = "sending"
    error: dict | None = None
    result: dict | None = None
    cancel: threading.Event = field(default_factory=threading.Event)
    thread: threading.Thread | None = None

    @property
    def file(self) -> Path:
        return self.folder / "given"

    @property
    def finished(self) -> bool:
        return self.state in ("done", "failed", "cancelled")


class Reader:
    """[slicer] is the `jobs.Slicer` that keeps the models. It need not have Orca."""

    def __init__(self, slicer, time_limit: float, keep_s: float):
        self._slicer, self.time_limit, self._keep_s = slicer, time_limit, keep_s
        self._lock = threading.Lock()
        self._turn = threading.Lock()  # held by the one that is being read
        self._all: dict[str, Reading] = {}

    def begin(self, kind: str) -> Reading:
        """Room for one more file, to be written to its `file` and then handed to [start], or to [give_up]."""
        if kind not in KINDS:
            raise SlicerError("bad_request", "The server cannot read this kind of file.", "kind")
        return self._begin(kind)

    def join(self, model_ids) -> Reading:
        """Starts joining the solids of those models, each where it stands. Asked about as a file is, and its one solid is the whole."""
        if not isinstance(model_ids, list) or not 2 <= len(model_ids) <= MAX_SOLIDS:
            raise SlicerError("bad_request", f"From 2 to {MAX_SOLIDS} parts can be joined into one object.", "models")
        one = self._begin(_JOIN)
        try:
            (one.folder / "parts.json").write_text(json.dumps(self._slicer.copy_solids(model_ids, one.folder)))
            self.start(one)
        finally:
            self.give_up(one)
        return one

    def _begin(self, kind: str) -> Reading:
        root, now = self._slicer.root, self._slicer.clock()
        with self._lock:
            for one in list(self._all.values()):
                if (one.finished and one.used < now - self._keep_s) or (one.state == "sending" and one.used < now - _SENDING_S):
                    self._forget(one)
            if sum(not one.finished for one in self._all.values()) >= MAX_FILES:
                raise SlicerError("queue_full", "The server is busy with other files. Try again in a few minutes.")
            file_id = uuid.uuid4().hex
            one = self._all[file_id] = Reading(file_id, kind, root / f"file-{file_id}", now)
            one.folder.mkdir()
            return one

    def start(self, one: Reading) -> None:
        with self._lock:
            if one.id not in self._all or self._slicer.closing():
                raise _unknown()
            one.state = "queued"
            one.thread = threading.Thread(target=self._run, args=(one,), name="slicer-file", daemon=True)
            one.thread.start()

    def give_up(self, one: Reading) -> None:
        """Nothing when it has been started."""
        with self._lock:
            if one.state == "sending":
                self._forget(one)

    def drop(self, file_id: str) -> None:
        """Stops it if it is waiting or being read. A finished one is forgotten."""
        with self._lock:
            one = self._find(file_id)
            one.cancel.set()
            if one.finished:
                self._forget(one)

    def _forget(self, one: Reading) -> None:
        self._all.pop(one.id, None)
        shutil.rmtree(one.folder, ignore_errors=True)

    def _find(self, file_id: str) -> Reading:
        one = self._all.get(file_id)
        if one is None:
            raise _unknown()
        return one

    def about(self, file_id: str) -> dict:
        with self._lock:
            one = self._find(file_id)
            one.used = self._slicer.clock()
            return {"state": one.state, "error": one.error, "result": one.result}

    def close(self) -> None:
        """After the slicer said that it is closing: waits until no program is left running."""
        with self._lock:
            threads = [one.thread for one in self._all.values() if one.thread]
        for thread in threads:
            thread.join(10)

    # --- reading ---

    def _run(self, one: Reading) -> None:
        def stopped() -> bool:
            return one.cancel.is_set() or self._slicer.closing()

        state, error, result = "failed", None, None
        try:
            while not self._turn.acquire(timeout=0.2):
                if stopped():
                    raise engine.Cancelled
            try:
                if stopped():
                    raise engine.Cancelled
                one.state = "running"
                result = self._read(one, stopped)
                state = "done"
            finally:
                self._turn.release()
        except engine.Cancelled:
            state = "cancelled"
        except SlicerError as exc:
            error = exc.body()
        except Exception:  # noqa: BLE001 - whatever it is, the app must hear that it is over
            log.exception("slicer: a file could not be read")
            error = SlicerError("slicer_failed", "The server could not " + ("join these parts." if one.kind == _JOIN else "read this file.")).body()
        shutil.rmtree(one.folder, ignore_errors=True)
        with self._lock:
            one.used = self._slicer.clock()
            one.error, one.result, one.state = error, result, state

    def _read(self, one: Reading, stopped) -> dict:
        if one.kind == _JOIN:
            parts = json.loads((one.folder / "parts.json").read_text())
            done = self._program("app.document.solid_joiner", one, stopped, {"parts": parts}, _NOT_JOINED)
            (model,) = self._slicer.add_models([one.folder / "part0.stl"])
            return {"solids": [{"name": "", "hidden": False, "model_id": model.id, **asdict(model.info)}], "missing": [], "left_out": 0, "pieces": done["pieces"]}
        words = {**_WHY, "timed_out": _TIMED_OUT}
        done = self._program("app.document.file_solids", one, stopped, {"kind": one.kind, "most_solids": MAX_SOLIDS}, words)
        solids, missing = done["solids"], done["missing"]
        if not solids:
            if missing:
                raise SlicerError("files_missing", f"This assembly needs files that did not come with it: {_listed(missing)}.")
            raise SlicerError("not_solid", "This file has no solid to print." + (" It has only surfaces, or shapes with faults." if done["left_out"] else ""))
        kept = [(one.folder / f"solid{solid.pop('solid')}.brep", solid.pop("matrix")) for solid in solids]
        found = self._slicer.add_models([one.folder / f"part{i}.stl" for i in range(len(solids))], kept)
        return {
            "solids": [{**solid, "model_id": model.id, **asdict(model.info)} for solid, model in zip(solids, found)],
            "missing": missing,
            "left_out": done["left_out"],
        }

    def _program(self, module: str, one: Reading, stopped, job: dict, why: dict) -> dict:
        """Runs one of our programs on the folder, and gives what it says. [why] has the words for what may go wrong."""
        from app.slicer.jobs import MAX_MODEL_BYTES  # it makes this class

        home = one.folder / "home"
        home.mkdir()
        (one.folder / "job.json").write_text(json.dumps({**job, "most_bytes": MAX_MODEL_BYTES, "seconds": self.time_limit}))
        try:
            code = engine.supervise_our_own(module, one.folder, home, time.monotonic() + self.time_limit, _memory(self._slicer.memory_limit), stopped)
        except SlicerError as exc:  # with words about files instead of slicing
            raise SlicerError(*why.get(exc.code, (exc.code, exc.message))) from None
        try:
            done = json.loads((one.folder / "done.json").read_text())
        except (OSError, ValueError):
            log.warning("slicer: %s ended with %s", module, code)
            # Killed, and not by us: the system does that when the memory runs out.
            done = {"error": "too_large" if code == -signal.SIGKILL else "damaged"}
        if "error" in done:
            raise SlicerError(*why.get(done["error"], why["damaged"]))
        return done


def _memory(limit: int) -> int:
    """No more than half of what the computer has: a slice and everybody's designs may be in it too."""
    try:
        return min(limit, os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") // 2)
    except (OSError, ValueError):
        return limit


def _listed(names: list[str], most: int = 10) -> str:
    return ", ".join(names[:most]) + (f" and {len(names) - most} more" if len(names) > most else "")


def _unknown() -> SlicerError:
    return SlicerError("unknown_job", "The server no longer has this file. Open it again.")
