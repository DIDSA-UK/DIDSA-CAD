"""Read a G-code file back and say whether it is safe to run on a given printer (docs/slicer-scope.md section 7, "after slicing").

    python3 gcode_check.py part.gcode --bed 220 220 250 --max-nozzle 260 --max-bed 110

Follows every move. Exit code 1 and one line per problem if it: moves before homing, prints before the nozzle and bed were waited for,
leaves the printer's volume, goes over a temperature limit, never prints, or ends with a heater on. Marlin-style G-code, 1.75 mm filament.
"""

import argparse
import math
import re

AREA = math.pi * (1.75 / 2) ** 2


def word(line: str, letter: str):
    found = re.search(letter + r"(-?\d*\.?\d+)", line)
    return float(found[1]) if found else None


def check(lines, bed, max_nozzle, max_bed):
    pos, e, feed = [0.0, 0.0, 0.0], 0.0, 0.0
    xyz_abs = e_abs = True
    homed = nozzle_ready = bed_ready = False
    nozzle = bed_temp = 0.0
    low, high, peak_flow, printed = [math.inf] * 3, [-math.inf] * 3, 0.0, 0.0
    problems = {}  # first line of each kind only: a bad file repeats itself

    def bad(kind, n):
        problems.setdefault(kind, n)

    for n, raw in enumerate(lines, 1):
        line = raw.split(";")[0].strip()
        if not line:
            continue
        code = line.split()[0]
        if code == "G28":
            homed, pos = True, [0.0, 0.0, 0.0]
        elif code in ("G90", "G91"):
            xyz_abs = e_abs = code == "G90"  # Marlin: G90 / G91 set E as well
        elif code in ("M82", "M83"):
            e_abs = code == "M82"
        elif code == "G92":
            e = word(line, "E") if word(line, "E") is not None else e
        elif code in ("M104", "M109"):
            nozzle = word(line, "S") or word(line, "R") or 0.0
            nozzle_ready = (nozzle_ready or code == "M109") and nozzle > 0
            if nozzle > max_nozzle:
                bad(f"nozzle set to {nozzle:g} C, limit {max_nozzle:g} C", n)
        elif code in ("M140", "M190"):
            bed_temp = word(line, "S") or word(line, "R") or 0.0
            bed_ready = bed_ready or code == "M190"
            if bed_temp > max_bed:
                bad(f"bed set to {bed_temp:g} C, limit {max_bed:g} C", n)
        elif code in ("G0", "G1", "G2", "G3"):
            if code in ("G2", "G3"):
                bad("arc moves are not checked by this script", n)
            if not homed:
                bad("moves before homing", n)
            feed = word(line, "F") or feed
            new = [p if v is None else v if xyz_abs else p + v for p, v in zip(pos, (word(line, a) for a in "XYZ"))]
            amount = word(line, "E")
            pushed = 0.0 if amount is None else amount - e if e_abs else amount
            e += pushed
            if pushed > 0 and not (nozzle_ready and bed_ready):
                bad("prints before the nozzle and bed are hot", n)
            distance = math.dist(pos, new)
            if pushed > 0 and distance > 0.05 and feed:
                peak_flow = max(peak_flow, pushed * AREA / (distance / (feed / 60)))
                printed += pushed
            low, high = [min(a, b) for a, b in zip(low, new)], [max(a, b) for a, b in zip(high, new)]
            if any(v < -0.01 or v > limit + 0.01 for v, limit in zip(new, bed)):
                bad(f"moves outside the printer, to {[round(v, 1) for v in new]}", n)
            pos = new
    if not printed:
        bad("prints nothing", 0)
    if nozzle or bed_temp:
        bad("ends with a heater on", n)
    return problems, dict(low=low, high=high, peak_flow=round(peak_flow, 1), filament_m=round(printed / 1000, 2))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("file")
    ap.add_argument("--bed", nargs=3, type=float, required=True, metavar=("X", "Y", "Z"))
    ap.add_argument("--max-nozzle", type=float, required=True)
    ap.add_argument("--max-bed", type=float, required=True)
    a = ap.parse_args()
    with open(a.file, encoding="utf-8", errors="replace") as f:
        problems, seen = check(f, a.bed, a.max_nozzle, a.max_bed)
    print(seen)
    for kind, line in problems.items():
        print(f"PROBLEM line {line}: {kind}")
    print("OK" if not problems else f"{len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
