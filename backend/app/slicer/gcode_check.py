"""Reads a finished G-code file back and says whether it is safe to run on a given printer (docs/slicer-scope.md section 7).

    python -m app.slicer.gcode_check part.gcode --outline 0,0 220,0 220,220 0,220 --height 250 --max-nozzle 260 --max-bed 110

It follows every move. A problem is: moving before homing, printing before the nozzle and bed were waited for, leaving the printer's
volume, a temperature over the limit, printing nothing, or ending with a heater on. For a printer of the user's own also: moving faster than it may,
and start or end code, which was written for another printer, that moves beyond this one's plate.

Over a third of printers do some of this in macros stored in the printer, which the file only names. Their files come out as `partial`:
nothing wrong found, but not everything could be seen. Moves and temperatures that are in the file are still checked.
"""

import argparse
import math
import re
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field

from app.slicer.limits import HARDEST_CHAMBER_C
from app.slicer.words import BODY_MARK, CODE, END_MARK, MAKER_MARK, START_MARK, macro_in

_SLACK_MM = 0.02
_SLACK_C = 10  # how far below its target a heater may have been waited for
_WORD = re.compile(r"([A-Za-z])\s*([-+]?\d*\.?\d+)")
_MACRO_VALUE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\"?(-?\d+\.?\d*)")
_PARTS = {START_MARK: "start", BODY_MARK: "body", MAKER_MARK: "maker", END_MARK: "end"}
_HEATER = re.compile(r"HEATER\s*=\s*\"?([A-Z_]+)(\d*)")
_BEDS = ("BED", "PLATE")
_NOZZLES = ("EXTRUDER", "HOTEND", "NOZZLE", "TOOL")
_CHAMBERS = ("CHAMBER",)
# Other ways to heat, which we do not follow: none of Orca's printers uses them. M568 sets a tool's two temperatures, M303 lets the printer tune a heater.
_HEATS_UNSEEN = ("M303", "M568")
_LIFT_MM = 15  # how far above the highest print a printer's own end code may lift the nozzle, on a printer of the user's own


@dataclass
class Report:
    problems: dict = field(default_factory=dict)  # what: first line it was seen on
    unseen: dict = field(default_factory=dict)  # what the file leaves to the printer
    low: list = field(default_factory=lambda: [math.inf] * 3)
    high: list = field(default_factory=lambda: [-math.inf] * 3)

    @property
    def verdict(self) -> str:
        return "failed" if self.problems else "partial" if self.unseen else "passed"


class _Volume:
    def __init__(self, outline, height: float):
        xs, ys = [p[0] for p in outline], [p[1] for p in outline]
        self.outline, self.height = outline, height
        self.box = (min(xs) - _SLACK_MM, max(xs) + _SLACK_MM, min(ys) - _SLACK_MM, max(ys) + _SLACK_MM)
        self.square = len(outline) == 4 and all(
            abs(x - min(xs)) < 1e-6 or abs(x - max(xs)) < 1e-6 for x in xs
        ) and all(abs(y - min(ys)) < 1e-6 or abs(y - max(ys)) < 1e-6 for y in ys)

    def holds(self, x: float, y: float, z: float) -> bool:
        x0, x1, y0, y1 = self.box
        if not (x0 <= x <= x1 and y0 <= y <= y1 and -_SLACK_MM <= z <= self.height + _SLACK_MM):
            return False
        return self.square or self._in_outline(x, y)

    def _in_outline(self, x: float, y: float) -> bool:
        odd, points = False, self.outline
        x1, y1 = points[-1]
        for x2, y2 in points:
            if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
                odd = not odd
            x1, y1 = x2, y2
        if odd:
            return True
        x1, y1 = points[-1]
        for x2, y2 in points:  # just outside a slanted side
            dx, dy = x2 - x1, y2 - y1
            length = dx * dx + dy * dy
            t = min(max(((x - x1) * dx + (y - y1) * dy) / length, 0), 1) if length else 0
            if math.hypot(x - x1 - t * dx, y - y1 - t * dy) <= _SLACK_MM:
                return True
            x1, y1 = x2, y2
        return False


class _KeptClear:
    """An area nothing may be printed on. Its outline may turn back on itself (even-odd rule)."""

    def __init__(self, polygon):
        xs, ys = [p[0] for p in polygon], [p[1] for p in polygon]
        self.box = (min(xs), max(xs), min(ys), max(ys))
        self.sides = [(*a, *b) for a, b in zip(polygon, polygon[1:] + polygon[:1]) if a != b]

    def _holds(self, x: float, y: float) -> bool:
        odd = False
        for x1, y1, x2, y2 in self.sides:
            if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
                odd = not odd
        return odd

    def touched_by(self, x0: float, y0: float, x1: float, y1: float) -> bool:
        """Whether more than the slack of a straight line runs inside."""
        left, right, front, back = self.box
        if max(x0, x1) <= left or min(x0, x1) >= right or max(y0, y1) <= front or min(y0, y1) >= back:
            return False
        dx, dy = x1 - x0, y1 - y0
        length = math.hypot(dx, dy)
        cuts = [0.0, 1.0]
        for ax, ay, bx, by in self.sides:
            across = dx * (by - ay) - dy * (bx - ax)
            if abs(across) > 1e-12:
                t = ((ax - x0) * (by - ay) - (ay - y0) * (bx - ax)) / across
                if 0 < t < 1:
                    cuts.append(t)
        cuts.sort()
        return any((b - a) * length > _SLACK_MM and self._holds(x0 + dx * (a + b) / 2, y0 + dy * (a + b) / 2) for a, b in zip(cuts, cuts[1:]))


def _arc(start, end, words: dict, clockwise: bool):
    """Points along an arc, close enough together that it cannot bulge between them by more than the slack. None if it has no centre."""
    x0, y0, x1, y1 = start[0], start[1], end[0], end[1]
    if "I" in words or "J" in words:
        cx, cy = x0 + words.get("I", 0.0), y0 + words.get("J", 0.0)
    elif words.get("R"):
        r, dx, dy = words["R"], x1 - x0, y1 - y0
        chord = math.hypot(dx, dy)
        if not chord or chord > 2 * abs(r) + 1e-6:
            return None
        h = math.sqrt(max(r * r - chord * chord / 4, 0)) * (-1 if clockwise == (r > 0) else 1)
        cx, cy = (x0 + x1) / 2 - h * dy / chord, (y0 + y1) / 2 + h * dx / chord
    else:
        return None
    r = math.hypot(x0 - cx, y0 - cy)
    if r < 1e-9:
        return None
    a0, a1 = math.atan2(y0 - cy, x0 - cx), math.atan2(y1 - cy, x1 - cx)
    sweep = (a0 - a1 if clockwise else a1 - a0) % (2 * math.pi)
    if sweep < 1e-9 or (math.hypot(x1 - x0, y1 - y0) < 1e-6):
        sweep = 2 * math.pi
    step = 2 * math.acos(max(1 - _SLACK_MM / 2 / r, 0.0))
    n = min(max(int(sweep / step) + 1, 2), 5000)
    # Where the arc reaches furthest along x and y is always looked at. In order, so that the points can be joined up.
    turn = -1 if clockwise else 1
    extremes = [t for t in ((turn * (q * math.pi / 2 - a0)) % (2 * math.pi) for q in range(4)) if t < sweep]
    return [(cx + r * math.cos(a0 + turn * t), cy + r * math.sin(a0 + turn * t)) for t in sorted([sweep * i / n for i in range(1, n)] + extremes)]


def check(
    lines: Iterable[str],
    outline,
    height: float,
    max_nozzle: float,
    max_bed: float,
    *,
    excluded: Iterable = (),
    klipper_like: bool = False,
    macros_expected: bool = False,
    tick: Callable[[], None] | None = None,
    max_chamber: float = HARDEST_CHAMBER_C,
    fastest: float | None = None,
    strict: bool = False,
) -> Report:
    """`excluded`: areas nothing may be printed on. `klipper_like`: G90 / G91 leave the extruder alone. `macros_expected`: the printer's profile is known to hide steps in macros.
    `tick` is called now and then, and may raise to stop. `fastest`: the most mm/s the print may move at. `strict`: the maker's own code was written for
    another plate, so it has no business beyond this one's."""
    volume, report = _Volume(outline, height), Report()
    kept_clear = [_KeptClear([tuple(p) for p in area]) for area in excluded]
    pos, e = [0.0, 0.0, 0.0], 0.0
    known = [False, False, False]  # whether each axis is somewhere the file has said
    xyz_abs = e_abs = True
    scale = 1.0
    homed: set[str] = set()
    moved_early = False
    nozzles: dict[int, float] = {}  # what each is set to, and what it was last waited for at
    nozzles_waited: dict[int, float] = {}
    bed = bed_waited = chamber = 0.0
    feed = 0.0
    warm: set[int] = set()  # nozzles that were ready when the print itself began to use them; later changes are not waited for
    tool, printed, part, macro_in_start, macro_in_end = 0, 0.0, "body", False, False
    n = 0

    def bad(what: str) -> None:
        report.problems.setdefault(what, n)

    def unseen(what: str) -> None:
        report.unseen.setdefault(what, n)

    def note_macro(line: str) -> None:
        """For a line that may call a macro."""
        nonlocal macro_in_start, macro_in_end, nozzles
        if macro_in(line):  # in any part: a layer change or a filament's own code can call one too
            macro_in_start |= part == "start"
            macro_in_end |= part == "end"
            if part == "start":
                nozzles = {k: v for k, v in nozzles.items() if v}  # "off" no longer holds: some turn it off and let the macro heat it
            unseen("the printer's own code calls steps stored in the printer")

    def set_nozzle(value: float, which: int) -> None:
        if value > max_nozzle:
            bad(f"sets the nozzle to {value:g} C, over the limit of {max_nozzle:g} C")
        nozzles[which] = value

    def set_bed(value: float) -> None:
        nonlocal bed
        if value > max_bed:
            bad(f"sets the bed to {value:g} C, over the limit of {max_bed:g} C")
        bed = value

    def set_chamber(value: float) -> None:
        nonlocal chamber
        if value > max_chamber:
            bad(f"sets the chamber to {value:g} C, over the limit of {max_chamber:g} C")
        chamber = value

    for n, raw in enumerate(lines, 1):
        if tick and n % 20000 == 0:
            tick()
        if raw.startswith(";"):
            mark = raw.strip()
            part = _PARTS.get(mark, part)
            continue
        line = raw.split(";", 1)[0].strip()
        if not line:
            continue
        if line[0] in "Nn" and line[1:2].isdigit():
            line = line.split(None, 1)[1] if " " in line else ""
            if not line:
                continue
        found = CODE.match(line)
        if not found or macro_in(line):
            name = line.split()[0].upper()
            if name == "TURN_OFF_HEATERS":  # Klipper's own, not a stored macro
                nozzles = dict.fromkeys([*nozzles, tool], 0.0)  # off, not unknown: what was waited for before no longer counts
                bed = chamber = 0.0
                continue
            if name == "SET_HEATER_TEMPERATURE":  # so is this
                if any(c in line.upper() for c in _CHAMBERS):
                    set_chamber(next((float(v) for k, v in _MACRO_VALUE.findall(line) if k.upper() == "TARGET"), 0.0))
                    continue
                heater = _HEATER.search(line.upper())
                target = next((float(v) for k, v in _MACRO_VALUE.findall(line) if k.upper() == "TARGET"), 0.0)
                if heater and heater[1] == "HEATER_BED":
                    set_bed(target)
                elif heater and heater[1] == "EXTRUDER":
                    set_nozzle(target, int(heater[2] or 0))
                continue
            # A macro stored in the printer. What it does cannot be seen, but the temperatures handed to it can.
            note_macro(line)
            for name, value in _MACRO_VALUE.findall(line):
                name, value = name.upper(), float(value)
                heater = line.upper() if name in ("TARGET", "S", "TEMP") else name
                if name in ("TARGET", "S", "TEMP") or "TEMP" in name or name in _BEDS + _NOZZLES + _CHAMBERS:
                    if any(c in heater for c in _CHAMBERS):
                        if value > max_chamber:
                            bad(f"sets the chamber to {value:g} C, over the limit of {max_chamber:g} C")
                    elif any(b in heater for b in _BEDS):
                        if value > max_bed:
                            bad(f"sets the bed to {value:g} C, over the limit of {max_bed:g} C")
                    elif any(w in heater for w in _NOZZLES) and value > max_nozzle:
                        bad(f"sets the nozzle to {value:g} C, over the limit of {max_nozzle:g} C")
            continue
        code = f"{found[1].upper()}{int(found[2])}" + (f".{found[3]}" if found[3] else "")
        words = {k.upper(): float(v) for k, v in _WORD.findall(line[found.end() :])}

        if code in _HEATS_UNSEEN:
            bad(f"heats the printer in a way we cannot check ({code})")
        elif code in ("G0", "G1", "G2", "G3"):
            feed = words.get("F", feed / scale) * scale
            if fastest and part == "body" and feed > fastest * 60 * 1.01 + 1 and any(a in words for a in "XYZ"):
                bad(f"moves at {feed / 60:.0f} mm/s, faster than the {fastest:g} mm/s this printer may")
            new = list(pos)
            moves = False
            for i, axis in enumerate("XYZ"):
                if axis in words:
                    moves = True
                    value = words[axis] * scale
                    if xyz_abs:
                        new[i] = value
                        known[i] = True
                    else:
                        new[i] = pos[i] + value
            pushed = 0.0
            if "E" in words:
                value = words["E"] * scale
                pushed = value - e if e_abs else value
                e += pushed
            if moves and any(a in words and a not in homed for a in "XYZ"):
                if part != "body":
                    moved_early = True
                elif not (macros_expected or macro_in_start):
                    bad("moves before homing")
            if pushed > 0 and part == "body" and nozzles.get(tool) == 0:
                bad("prints with the nozzle's heater off")
            elif pushed > 0 and tool not in warm:
                waited = nozzles_waited.get(tool, 0.0)
                hot = waited > 0
                if part == "body":  # the maker's own code pushes a little out at temperatures of its own
                    hot = hot and waited >= nozzles.get(tool, 0.0) - _SLACK_C and (bed <= 0 or bed_waited >= bed - _SLACK_C)
                    if hot:
                        warm.add(tool)
                if not hot:
                    what = "prints before the nozzle and bed were waited for"
                    # Heat that no macro can have given, and that the file never asks for, is not a matter of what we can see.
                    unseen(what) if macro_in_start or (macros_expected and (part != "body" or tool in nozzles)) else bad(what)
            if moves:
                path = []
                if code in ("G2", "G3"):
                    path = _arc(pos, new, {k: v * scale for k, v in words.items() if k in "IJR"}, code == "G2")
                    if path is None:
                        bad("has an arc without a centre")
                        path = []
                z = new[2]  # an arc's height is between its ends', and both are looked at
                level = "X" in words or "Y" in words or path  # going up where the maker's own code left off, beside the plate, is no news
                for x, y in [(new[0], new[1]), *path]:
                    if not volume.holds(
                        x if known[0] and level else outline[0][0], y if known[1] and level else outline[0][1], z if known[2] else 0.0
                    ):
                        where = f"to X{x:.1f} Y{y:.1f} Z{z:.1f}"
                        if part == "body":
                            report.problems.setdefault("leaves the plate", (n, where))
                        elif strict and not (
                            # Only higher than the highest print, as when the nozzle is lifted clear at the end.
                            volume.holds(x if known[0] and level else outline[0][0], y if known[1] and level else outline[0][1], 0.0)
                            and 0 <= z <= height + _LIFT_MM
                        ):
                            report.problems.setdefault("has start or end code for another printer", (n, where))
                        else:
                            # The maker's own code: a waste chute beside the plate, or lifting clear of a tall part.
                            unseen("the printer's own code moves beyond the plate")
                        break
                if part == "body" and pushed > 0:
                    x0, y0 = pos[0], pos[1]
                    for x, y in [*path, (new[0], new[1])] if kept_clear else ():
                        if any(area.touched_by(x0, y0, x, y) for area in kept_clear):
                            report.problems.setdefault("prints on an area kept clear", (n, f"near X{x:.1f} Y{y:.1f}"))
                        x0, y0 = x, y
                    printed += pushed
                    report.low = [min(a, b) for a, b in zip(report.low, new)]
                    report.high = [max(a, b) for a, b in zip(report.high, new)]
                pos = new
        elif code == "G28":
            axes = [a for a in "XYZ" if a in line[found.end() :].upper()] or "XYZ"
            homed.update(axes)
            for i, axis in enumerate("XYZ"):
                if axis in axes:
                    pos[i], known[i] = 0.0, False  # home is wherever the printer keeps it, until the next absolute move
        elif code in ("G90", "G91"):
            xyz_abs = code == "G90"
            if not klipper_like:
                e_abs = xyz_abs
        elif code in ("M82", "M83"):
            e_abs = code == "M82"
        elif code in ("G20", "G21"):
            scale = 25.4 if code == "G20" else 1.0
        elif code == "G92":
            if "E" in words or not words:
                e = words.get("E", 0.0) * scale
            for i, axis in enumerate("XYZ"):
                if axis in words:
                    if part == "body":
                        bad("changes where the printer thinks it is")
                    pos[i] = words[axis] * scale
        elif code in ("G18", "G19"):
            bad("has arcs that are not level with the plate")
        elif found[1] in "Tt" and int(found[2]) < 20:
            tool = int(found[2])
        elif code == "G10" and "S" in words and "P" in words:  # RepRapFirmware's way to set a tool's temperature
            set_nozzle(words["S"], int(words["P"]))
        elif code == "M116":  # and to wait for everything
            nozzles_waited, bed_waited = dict(nozzles), bed
        elif code in ("M104", "M109"):
            value = words.get("S", words.get("R"))
            which = int(words.get("T", tool))
            if value is not None:
                set_nozzle(value, which)
            if code == "M109":
                nozzles_waited[which] = nozzles.get(which, 0.0)
        elif code in ("M140", "M190"):
            value = words.get("S", words.get("R"))
            if value is not None:
                set_bed(value)
            if code == "M190":
                bed_waited = bed
        elif code in ("M141", "M191"):
            value = words.get("S", words.get("R"))
            if value is not None:
                set_chamber(value)

    if not printed:
        n = 0
        bad("prints nothing")
    if len(homed) < 3:
        what = "does not home the printer"
        unseen(what) if macros_expected or macro_in_start else bad(what)
    elif moved_early:
        unseen("the printer's own start code moves before homing")
    if bed or chamber or any(nozzles.values()):
        what = "ends with a heater on"
        unseen(what) if macro_in_end else bad(what)
    if macros_expected:
        unseen("the printer's own code calls steps stored in the printer")
    return report


def explain(problems: dict) -> str:
    """The first problem, for a person."""
    what, where = min(problems.items(), key=lambda item: item[1][0] if isinstance(item[1], tuple) else item[1])
    if what == "leaves the plate":
        return (
            f"The print would leave the plate ({where[1]}). The outline, bed grip or supports around the part need more room: "
            "move it away from the edge, or turn them off."
        )
    if what == "has start or end code for another printer":
        return (
            f"The start or end code would move the nozzle beyond this printer's plate ({where[1]}). It belongs to the printer that yours is based on: "
            "base yours on another one, with a plate about as large or smaller."
        )
    if what == "prints on an area kept clear":
        return f"The outline, bed grip or supports around the part would be printed on an area this printer keeps clear ({where[1]}). Move the part, or turn them off."
    return f"The file was not safe to print, so it was thrown away: it {what}."


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("file")
    ap.add_argument("--outline", nargs="+", required=True, metavar="X,Y")
    ap.add_argument("--height", type=float, required=True)
    ap.add_argument("--max-nozzle", type=float, required=True)
    ap.add_argument("--max-bed", type=float, required=True)
    ap.add_argument("--max-chamber", type=float, default=HARDEST_CHAMBER_C)
    ap.add_argument("--klipper", action="store_true")
    a = ap.parse_args()
    with open(a.file, encoding="utf-8", errors="replace") as f:
        report = check(
            f, [[float(v) for v in p.split(",")] for p in a.outline], a.height, a.max_nozzle, a.max_bed, klipper_like=a.klipper, max_chamber=a.max_chamber
        )
    for what, line in report.problems.items():
        print(f"PROBLEM: {what} (line {line})")
    for what, line in report.unseen.items():
        print(f"not seen: {what} (line {line})")
    print(report.verdict)
    return 1 if report.problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
