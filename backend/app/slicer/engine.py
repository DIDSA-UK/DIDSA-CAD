"""Runs the OrcaSlicer program on files we wrote, and reads what it says. One call, one job, nothing kept."""

import json
import os
import re
import signal
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from app.slicer.errors import SlicerError

SOURCE_URL = "https://github.com/OrcaSlicer/OrcaSlicer/tree/v{version}"
_POLL_S = 0.1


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


def run(orca: Orca, folder: Path, parts: list[Path], deadline: float, max_bytes: int, cancelled: Callable[[], bool]) -> tuple[Path, dict]:
    """Slices `parts`, which are already in plate millimetres. `folder` holds machine.json, process.json and filament.json.
    Answers the G-code's path and Orca's own `result.json`."""
    home, out = folder / "home", folder / "out"
    home.mkdir()
    out.mkdir()
    command = [
        str(orca.program),
        "--load-settings", f"{folder / 'machine.json'};{folder / 'process.json'}",
        "--load-filaments", str(folder / "filament.json"),
        "--arrange", "0",
        "--slice", "0",
        "--outputdir", str(out),
        *map(str, parts),
    ]  # fmt: skip
    environment = {"HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}  # nothing of ours: the key is in it
    try:
        process = subprocess.Popen(
            command, cwd=home, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True
        )
    except OSError as exc:
        raise SlicerError("slicer_failed", "The slicer could not be started on the server.") from exc
    try:
        while True:
            if cancelled():
                raise Cancelled
            if time.monotonic() > deadline:
                raise timed_out()
            if _memory_used(process.pid) > max_bytes:
                raise SlicerError("too_large", "Slicing this needs more memory than the server allows. Try a simpler model or thicker layers.")
            try:
                code = process.wait(_POLL_S)
                break
            except subprocess.TimeoutExpired:
                continue
    finally:
        _stop(process)
    try:
        result = json.loads((out / "result.json").read_text(encoding="utf-8", errors="replace"))
    except (OSError, ValueError):
        result = {}
    gcode = out / "plate_1.gcode"
    if code != 0 or not isinstance(result, dict) or result.get("return_code") != 0 or not gcode.is_file():
        raise _failure(code, result if isinstance(result, dict) else {})
    return gcode, result


def timed_out() -> SlicerError:
    return SlicerError("timed_out", "Slicing took too long and was stopped. Try a simpler model or thicker layers.")


def _warnings(result: dict) -> str:
    plates = result.get("sliced_plates")
    return "\n".join(str(p.get("warning_message") or "") for p in plates if isinstance(p, dict)) if isinstance(plates, list) else ""


def _failure(code: int, result: dict) -> SlicerError:
    reason = result.get("return_code")
    if reason in (-50, -102):
        return SlicerError("off_plate", "The part, or the outline, bed grip or supports around it, does not fit on the plate.", "items")
    if reason == -64:
        return SlicerError("slicer_failed", "Parts, or what is printed around them, get in each other's way. Move them further apart.", "items")
    if code < 0:
        return SlicerError("slicer_failed", "The slicer crashed on this model. The server is fine, and you can try again with other settings.")
    heights = re.findall(r"empty layer between (\d+(?:\.\d+)?) and (\d+(?:\.\d+)?)", _warnings(result))
    if heights:
        return SlicerError("slicer_failed", f"There is nothing to print between {heights[0][0]} and {heights[0][1]} mm. The model may be faulty there, or too thin.")
    return SlicerError("slicer_failed", f"The slicer could not slice this model (its error {reason if isinstance(reason, int) else code}).")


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
