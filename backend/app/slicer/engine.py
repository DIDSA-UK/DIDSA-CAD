"""Runs the OrcaSlicer program on files we wrote, and reads what it says. One call, one job, nothing kept."""

import json
import logging
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import zipfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from xml.etree import ElementTree

import numpy as np

from app.slicer.errors import SlicerError

SOURCE_URL = "https://github.com/OrcaSlicer/OrcaSlicer/tree/v{version}"
_POLL_S = 0.1
_BACKEND = Path(__file__).resolve().parents[2]
log = logging.getLogger(__name__)


class Cancelled(Exception):
    pass


@dataclass(frozen=True)
class Orca:
    folder: Path

    @property
    def program(self) -> Path:
        return self.folder / "bin" / "orca-slicer"

    @property
    def profiles(self) -> Path:
        return self.folder / "resources" / "profiles"

    @property
    def version(self) -> str:
        try:
            return (self.folder / "VERSION").read_text(encoding="utf-8").strip()
        except OSError:
            return "unknown"


def find() -> Orca | None:
    """Orca as `install_orca.sh` leaves it, in the folder ORCA_SLICER_DIR names."""
    folder = os.environ.get("ORCA_SLICER_DIR", "").strip()
    if not folder:
        return None
    orca = Orca(Path(folder).resolve())
    return orca if os.access(orca.program, os.X_OK) and orca.profiles.is_dir() else None


def _memory_used(group: int) -> int:
    """Bytes of memory the processes of one group really use. (An address-space limit would stop good jobs: Orca reserves far more than it uses.)"""
    total, page = 0, os.sysconf("SC_PAGE_SIZE")
    for entry in os.scandir("/proc") if os.path.isdir("/proc") else ():
        if entry.name.isdigit():
            try:
                stat = Path(entry.path, "stat").read_text()
                fields = stat[stat.rindex(")") + 2 :].split()
                if int(fields[2]) == group:
                    total += int(fields[21]) * page
            except (OSError, ValueError, IndexError):
                continue  # it has just ended
    return total


def _stop(process: subprocess.Popen) -> None:
    """The program and anything it started. Its session is its own, so nobody else is in the group."""
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    process.wait()


def supervise(command: list[str], home: Path, deadline: float, max_bytes: int, cancelled: Callable[[], bool], more: dict | None = None) -> int:
    """Runs a program in `home`, in a process group of its own, within the time and memory it is allowed. Answers its exit code."""
    environment = {"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C", **(more or {})}  # nothing else of ours: the key is in it
    try:
        process = subprocess.Popen(
            command, cwd=home, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True
        )
    except OSError as exc:
        raise SlicerError("slicer_failed", "The slicer could not be started on the server.") from exc
    try:
        wait = 0.01  # a short job is not kept waiting
        while True:
            if cancelled():
                raise Cancelled
            if time.monotonic() > deadline:
                raise timed_out()
            if _memory_used(process.pid) > max_bytes:
                raise SlicerError("too_large", "This needs more memory than the server allows. Try a simpler model, or thicker layers.")
            try:
                return process.wait(wait)
            except subprocess.TimeoutExpired:
                wait = min(wait * 2, _POLL_S)
    finally:
        _stop(process)


def supervise_our_own(module: str, folder: Path, home: Path, deadline: float, max_bytes: int, cancelled: Callable[[], bool]) -> int:
    """[supervise] for a program of this backend, which works in `folder`."""
    more = {"PYTHONPATH": str(_BACKEND), **{k: os.environ[k] for k in ("LD_LIBRARY_PATH", "CASROOT") if k in os.environ}}
    return supervise([sys.executable, "-m", module, str(folder)], home, deadline, max_bytes, cancelled, more)


def _command(orca: Orca, folder: Path, options: list[str], parts: list[Path]) -> tuple[list[str], Path, Path]:
    home, out = folder / "home", folder / "out"
    for own in (home, out):
        shutil.rmtree(own, ignore_errors=True)  # of a run before
        own.mkdir()
    command = [
        str(orca.program),
        "--load-settings", f"{folder / 'machine.json'};{folder / 'process.json'}",
        "--load-filaments", str(folder / "filament.json"),
        *options,
        "--outputdir", str(out),
        *map(str, parts),
    ]  # fmt: skip
    return command, home, out


def run(orca: Orca, folder: Path, parts: list[Path], deadline: float, max_bytes: int, cancelled: Callable[[], bool]) -> tuple[Path, dict]:
    """Slices `parts`, which are already in plate millimetres. `folder` holds machine.json, process.json and filament.json.
    Answers the G-code's path and Orca's own `result.json`.

    Orca 2.4.2 now and then crashes on a plate it slices well the next time (about 1 in 100 here, with seven parts). So when it gives no reason
    it is asked once more, in what is left of the time."""
    try:
        return _run(orca, folder, parts, deadline, max_bytes, cancelled)
    except _NoReason as exc:
        log.warning("slicer: Orca failed without a reason, once more (%s)", exc.message)
        try:
            return _run(orca, folder, parts, deadline, max_bytes, cancelled)
        except SlicerError as again:
            # That there was not enough time left for a second one is not what went wrong.
            raise exc if again.code in ("timed_out", "too_large") else again from None


class _NoReason(SlicerError):
    """Orca failed, and nothing it said is about the plate."""


def _run(orca: Orca, folder: Path, parts: list[Path], deadline: float, max_bytes: int, cancelled: Callable[[], bool]) -> tuple[Path, dict]:
    command, home, out = _command(orca, folder, ["--arrange", "0", "--slice", "0"], parts)
    code = supervise(command, home, deadline, max_bytes, cancelled)
    try:
        result = json.loads((out / "result.json").read_text(encoding="utf-8", errors="replace"))
    except (OSError, ValueError):
        result = {}
    gcode = out / "plate_1.gcode"
    if code != 0 or not isinstance(result, dict) or result.get("return_code") != 0 or not gcode.is_file():
        raise _failure(code, result if isinstance(result, dict) else {})
    return gcode, result


@dataclass(frozen=True)
class Laid:
    """Where Orca put a part: the plate from 0 (None when it found no room), and its place on Orca's one big table of plates."""

    plate: int | None
    matrix: np.ndarray  # 3x4


def lay_out(
    orca: Orca, folder: Path, parts: list[Path], options: list[str], deadline: float, max_bytes: int, cancelled: Callable[[], bool]
) -> list[Laid]:
    """Lets Orca arrange or turn `parts` without slicing them, and reads where they are from the project file it writes. Each part's box must have
    its middle at 0,0. The answer is in the order of `parts`, whose file names must differ."""
    command, home, out = _command(orca, folder, [*options, "--export-3mf", "laid.3mf"], parts)
    code = supervise(command, home, deadline, max_bytes, cancelled)
    try:
        found = _read_3mf(out / "laid.3mf")
        return [found[part.name] for part in parts]
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, ElementTree.ParseError) as exc:
        raise SlicerError("slicer_failed", f"The slicer could not work out where to put this (its error {code}).") from exc


def _read_3mf(path: Path) -> dict[str, Laid]:
    with zipfile.ZipFile(path) as z:
        model = ElementTree.fromstring(z.read("3D/3dmodel.model"))
        about = ElementTree.fromstring(z.read("Metadata/model_settings.config"))

    def matrix(element) -> np.ndarray:
        rows = np.array((element.get("transform") or "1 0 0 0 1 0 0 0 1 0 0 0").split(), float).reshape(4, 3)
        return np.vstack([rows.T, [0, 0, 0, 1]])

    core = "{http://schemas.microsoft.com/3dmanufacturing/core/2015/02}"
    inner = {o.get("id"): matrix(c) for o in model.iter(f"{core}object") for c in o.iter(f"{core}component")}
    placed = {item.get("objectid"): matrix(item) @ inner.get(item.get("objectid"), np.eye(4)) for item in model.iter(f"{core}item")}
    plates = {
        data.get("value"): number
        for number, plate in enumerate(about.iter("plate"))
        for data in plate.iter("metadata")
        if data.get("key") == "object_id"
    }
    names = {o.get("id"): next((m.get("value") for m in o.iter("metadata") if m.get("key") == "name"), "") for o in about.iter("object")}
    return {name: Laid(plates.get(key), placed[key][:3]) for key, name in names.items()}


def timed_out() -> SlicerError:
    return SlicerError("timed_out", "This took the server too long and was stopped. Try a simpler model, or thicker layers.")


def _warnings(result: dict) -> str:
    plates = result.get("sliced_plates")
    return "\n".join(str(p.get("warning_message") or "") for p in plates if isinstance(p, dict)) if isinstance(plates, list) else ""


def _failure(code: int, result: dict) -> SlicerError:
    reason = result.get("return_code")
    if reason in (-50, -102):
        return SlicerError("off_plate", "The part, or the outline, bed grip or supports around it, does not fit on the plate.", "items")
    if reason == -64:
        return SlicerError("slicer_failed", "Parts, or what is printed around them, get in each other's way. Move them further apart.", "items")
    if code == -signal.SIGKILL:  # not by us: the system does that when memory runs out, and must not be driven there twice
        return SlicerError("too_large", "The server ran out of memory. Try a simpler model, or thicker layers.")
    if code < 0:
        return _NoReason("slicer_failed", "The slicer crashed on this model. The server is fine, and you can try again with other settings.")
    heights = re.findall(r"empty layer between (\d+(?:\.\d+)?) and (\d+(?:\.\d+)?)", _warnings(result))
    if heights:
        return SlicerError("empty_layer", f"There is nothing to print between {heights[0][0]} and {heights[0][1]} mm. The model may be faulty there, too thin, or need supports.")
    # Its -100 is only "failed": with nothing about the plate beside it, it came from the same random fault. Its other numbers do mean something.
    kind = _NoReason if reason == -100 else SlicerError
    return kind("slicer_failed", f"The slicer could not slice this model (its error {reason if isinstance(reason, int) else code}).")


def supports_needed(result: dict) -> bool:
    """Orca warns of overhangs by itself: "... has floating cantilever. Please re-orient the object or enable support generation." """
    return "enable support generation" in _warnings(result)


# Bambu's printers get a note of their own: "; model printing time: 9m 12s; total estimated time: 15m 28s".
_TIME = re.compile(r"^; (?:estimated printing time \(normal mode\) = |.*total estimated time: )(.+)$", re.M)
_UNITS = {"d": 86400, "h": 3600, "m": 60, "s": 1}


def read_totals(gcode: Path) -> dict:
    """Time, weight, length and layers, from the notes at the two ends of the file."""
    with open(gcode, "rb") as f:
        text = f.read(20_000).decode("utf-8", "replace") + "\n"
        f.seek(max(gcode.stat().st_size - 200_000, 0))
        text += f.read().decode("utf-8", "replace")

    def value(pattern: str) -> float:
        found = re.search(rf"^; {pattern}\s*[=:]\s*([\d.]+)", text, re.M)
        if not found:
            raise SlicerError("slicer_failed", "The slicer's file does not say how long it takes or how much it uses.")
        return float(found[1])

    time_text = _TIME.search(text)
    if not time_text:
        raise SlicerError("slicer_failed", "The slicer's file does not say how long it takes.")
    return {
        "seconds": sum(int(n) * _UNITS[unit] for n, unit in re.findall(r"(\d+)([dhms])", time_text[1])),
        "grams": value(r"(?:total )?filament used \[g\]"),
        "filament_mm": value(r"filament used \[mm\]"),
        "layers": int(value("total layer number")),
    }
