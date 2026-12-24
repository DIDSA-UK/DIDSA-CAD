"""A stand-in for OrcaSlicer, with made-up printers, and small shapes: for the slicer tests that do not need the real program."""

import json
import os
import struct
import sys
import textwrap
import time
from pathlib import Path

BRACKET = Path(__file__).parent / "data" / "slicer" / "bracket.stl"
KEY = {"X-API-Key": "test-api-key"}

_START = "M140 S[bed]\nM104 S[nozzle]\nG28\nM190 S[bed]\nM109 S[nozzle]\nG1 Z2 F3000"
_END = "M104 S0\nM140 S0\nM84"

PROFILES = {
    "machine_model": [{"name": "Square"}, {"name": "Macro"}],
    "machine": [
        {"name": "base", "printable_height": "100", "nozzle_diameter": ["0.4"], "gcode_flavor": "marlin", "machine_max_speed_x": ["200"],
         "machine_start_gcode": _START, "machine_end_gcode": _END},
        {"name": "Mixed 0.4", "inherits": "base", "instantiation": "true", "printer_model": "Mixed", "printable_area": ["0x0", "100x0", "100x100", "0x100"],
         "machine_start_gcode": _START + "\n{if true}START_PRINT{endif}"},
        {"name": "Square 0.4", "inherits": "base", "instantiation": "true", "printer_model": "Square", "printable_area": ["0x0", "100x0", "", "100x100", "0x100"],
         "bed_exclude_area": ["0x0", "10x0", "10x10", "0x10"], "default_print_profile": "0.2 Usual @Square"},
        {"name": "Macro 0.4", "inherits": "base", "instantiation": "true", "printer_model": "Macro", "gcode_flavor": "klipper",
         "printable_area": "-50x-50,50x-50,50x50,-50x50", "machine_start_gcode": "PRINT_START BED=60 EXTRUDER=210", "machine_end_gcode": "PRINT_END"},
        {"name": "No size", "inherits": "base", "instantiation": "true", "printable_area": [""]},
        {"name": "Orphan", "inherits": "nobody", "instantiation": "true"},
    ],
    "process": [
        {"name": "p base", "layer_height": "0.2", "sparse_infill_speed": "50", "outer_wall_speed": "25", "inner_wall_speed": ["40"],
         "initial_layer_speed": "15", "support_speed": "150", "wall_loops": "3", "sparse_infill_density": "15%", "outer_wall_line_width": "0.4",
         "inner_wall_line_width": "110%", "post_process": ["rm -rf /"]},
        {"name": "0.2 Usual @Square", "inherits": "p base", "instantiation": "true", "compatible_printers": ["Square 0.4", "Macro 0.4", "Mixed 0.4", "No size"]},
        {"name": "0.1 Fine @Square", "inherits": "p base", "instantiation": "true", "layer_height": "0.1",
         "compatible_printers_condition": "nozzle_diameter[0]==0.4 and printer_model=~/.*quare.*/"},
    ],
    "filament": [
        {"name": "Plastic @Square", "instantiation": "true", "compatible_printers": ["Square 0.4"], "filament_type": ["PLA"], "nozzle_temperature": ["200"],
         "nozzle_temperature_initial_layer": ["205"], "nozzle_temperature_range_low": ["190"], "nozzle_temperature_range_high": ["230"],
         "hot_plate_temp": ["60"], "hot_plate_temp_initial_layer": ["65"], "cool_plate_temp": ["35"], "filament_density": ["1.25"],
         "filament_max_volumetric_speed": ["12"]},
        {"name": "Too hot", "instantiation": "true", "compatible_printers": ["Square 0.4"], "filament_type": ["PA-CF"], "nozzle_temperature": ["290"]},
        {"name": "Hot first layer", "instantiation": "true", "compatible_printers": ["Square 0.4"], "nozzle_temperature": ["250"],
         "nozzle_temperature_initial_layer": ["270"]},
        {"name": "Hot bed", "instantiation": "true", "compatible_printers": ["Square 0.4"], "nozzle_temperature": ["250"], "hot_plate_temp": ["120"]},
    ],
}  # fmt: skip
LIBRARY = {
    "filament": [
        {"name": "Plastic @System", "instantiation": "true", "filament_type": ["PLA"], "nozzle_temperature": ["210"]},
        {"name": "General PETG @System", "instantiation": "true", "filament_type": ["PETG"], "nozzle_temperature": ["240"], "hot_plate_temp": ["80"],
         "filament_start_gcode": ["{if hot}\nM190 S110{endif}\nM109S185 T0 ; not S185\n{if x}M109 T1 S175{endif}\nM104 S[nozzle]\nM106 S0"]},
    ]
}

# The stand-in: reads what it is given like Orca, and behaves as the file `mode` beside it says.
_PROGRAM = '''\
#!{python}
import json, os, signal, struct, subprocess, sys, time
from pathlib import Path
here = Path(__file__).resolve().parent
mode = (here / "mode").read_text().strip()
args = sys.argv[1:]
out = Path(args[args.index("--outputdir") + 1])
machine, process = (json.load(open(p)) for p in args[args.index("--load-settings") + 1].split(";"))
filament = json.load(open(args[args.index("--load-filaments") + 1]))
parts = args[args.index("--outputdir") + 2:]
(here / "seen.json").write_text(json.dumps(dict(machine=machine, process=process, filament=filament, environment=dict(os.environ), args=args)))
with open(here / "runs", "a") as f:
    f.write("run\\n")
if mode in ("hang", "hog"):
    child = subprocess.Popen(["sleep", "600"])
    (here / "pids").write_text(f"{{os.getpid()}} {{child.pid}}")
    hog = bytearray(os.urandom(1) * (400 * 1024 * 1024)) if mode == "hog" else None
    time.sleep(600)
if mode == "crash" or (mode == "crash once" and (here / "runs").read_text().count("run") == 1):
    (out / "plate_1.gcode").write_text("half a file")
    os.kill(os.getpid(), signal.SIGSEGV)
def finish(code, text="", warning=""):
    (out / "result.json").write_text(json.dumps(dict(return_code=code, error_string=text, sliced_plates=[dict(id=1, warning_message=warning)])))
    sys.exit(0 if code == 0 else 256 + code)
if mode == "killed":
    os.kill(os.getpid(), signal.SIGKILL)
if mode == "crash, then hang":
    if (here / "runs").read_text().count("run") == 1:
        os.kill(os.getpid(), signal.SIGABRT)
    time.sleep(600)
if mode == "no reason" or mode == "refused":
    finish(-100 if mode == "no reason" else -51, "Failed slicing the model.")
if mode == "off":
    finish(-50)
if mode == "empty":
    finish(-100, "", "Object can't be printed for empty layer between 0.2 and 6.2.")
if mode == "conflict":
    finish(-64)
if mode == "nothing":
    sys.exit(0)
boxes = []
for part in parts:
    points = []
    data = open(part, "rb").read()
    for i in range(struct.unpack_from("<I", data, 80)[0]):
        v = struct.unpack_from("<9f", data, 84 + 50 * i + 12)
        points += [v[0:3], v[3:6], v[6:9]]
    boxes.append(([min(p[i] for p in points) for i in range(3)], [max(p[i] for p in points) for i in range(3)]))
nozzle = 400 if mode == "hot" else filament["nozzle_temperature_initial_layer"][0]
def fill(code):
    return code.replace("[nozzle]", str(nozzle)).replace("[bed]", filament["hot_plate_temp_initial_layer"][0])
lines = ["; HEADER", "; total layer number: 7", "M73 P0 R12", "M201 X500 Y500", fill(machine["machine_start_gcode"]), "G90", "M83"]
for low, high in boxes:
    lines += ["G1 Z0.2 F600", f"G1 X{{low[0]}} Y{{low[1]}} F9000", f"G1 X{{high[0]}} Y{{low[1]}} E2 F1500", f"G1 X{{high[0]}} Y{{high[1]}} Z{{high[2]}} E2"]
lines += [fill(machine["machine_end_gcode"]), "; filament used [mm] = 1234.5", "; total filament used [g] = 3.7",
         "; estimated printing time (normal mode) = 1d 2h 3m 4s"]
(out / "plate_1.gcode").write_text("\\n".join(lines) + "\\n")
finish(0, "Success.", "It seems object x has floating cantilever. Please re-orient the object or enable support generation.")
'''


class FakeOrca:
    def __init__(self, folder: Path):
        self.folder = folder
        (folder / "bin").mkdir(parents=True)
        program = folder / "bin" / "orca-slicer"
        program.write_text(textwrap.dedent(_PROGRAM.format(python=sys.executable)))
        program.chmod(0o755)
        (folder / "VERSION").write_text("9.9.9\n")
        self.mode("ok")
        self._write("Testmaker", "Test Maker", PROFILES)
        self._write("OrcaFilamentLibrary", "OrcaFilamentLibrary", LIBRARY)
        (folder / "resources" / "profiles" / "blacklist.json").write_text("{}")

    def _write(self, key: str, title: str, content: dict) -> None:
        root = self.folder / "resources" / "profiles"
        index = {"name": title}
        for kind, items in content.items():
            index[f"{kind}_list"] = []
            (root / key / kind).mkdir(parents=True)
            for i, item in enumerate(items):
                (root / key / kind / f"{i}.json").write_text(json.dumps({"type": kind, **item}))
                index[f"{kind}_list"].append({"name": item["name"], "sub_path": f"{kind}/{i}.json"})
        (root / f"{key}.json").write_text(json.dumps(index))

    def mode(self, mode: str) -> None:
        (self.folder / "bin" / "mode").write_text(mode)

    @property
    def seen(self) -> dict:
        return json.loads((self.folder / "bin" / "seen.json").read_text())

    @property
    def runs(self) -> int:
        path = self.folder / "bin" / "runs"
        return len(path.read_text().split()) if path.exists() else 0

    def pids(self) -> list[int]:
        path = self.folder / "bin" / "pids"
        wait_for(lambda: path.exists() and len(path.read_text().split()) == 2)
        return [int(p) for p in path.read_text().split()]


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except (ProcessLookupError, FileNotFoundError):
        return False


def wait_for(ready, seconds: float = 30):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = ready()
        if value:
            return value
        time.sleep(0.02)
    raise AssertionError("waited too long")


def box(x: float = 20, y: float = 20, z: float = 10) -> list:
    """The 12 triangles of a box centred on 0,0 and standing on 0."""
    c = [(i * x - x / 2, j * y - y / 2, k * z) for k in (0, 1) for j in (0, 1) for i in (0, 1)]
    faces = [(0, 2, 3), (0, 3, 1), (4, 5, 7), (4, 7, 6), (0, 1, 5), (0, 5, 4), (2, 6, 7), (2, 7, 3), (0, 4, 6), (0, 6, 2), (1, 3, 7), (1, 7, 5)]
    return [tuple(c[i] for i in f) for f in faces]


def stl(triangles) -> bytes:
    body = b"".join(struct.pack("<12fH", 0, 0, 0, *(n for corner in t for n in corner), 0) for t in triangles)
    return bytes(80) + struct.pack("<I", len(triangles)) + body


def text_stl(triangles) -> bytes:
    lines = ["solid a box"]
    for t in triangles:
        lines += ["facet normal 0 0 0", " outer loop", *(f"  vertex {x:.6e} {y:.6e} {z:.6e}" for x, y, z in t), " endloop", "endfacet"]
    return "\r\n".join([*lines, "endsolid a box", ""]).encode()


def at(x: float, y: float, z: float = 0) -> list:
    return [1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z]
