"""All the other settings (docs/slicer-worker-briefs.md, "Added by G1"): one table with our names, what each may be, and where it goes in Orca's files.

A setting the client leaves out follows the profile, so only those it sends are written. Every value written is a number we have checked or a word
from this file: text of the client's never gets as far as Orca.
"""

import math
import re
from collections.abc import Callable
from dataclasses import dataclass

from app.slicer.errors import SlicerError
from app.slicer.models import usable
from app.slicer.profiles import first, number


@dataclass(frozen=True)
class Room:
    """What the ranges depend on."""

    nozzle_mm: float
    fastest: float
    acceleration: float


Bound = float | Callable[[Room], float]


@dataclass(frozen=True)
class More:
    name: str
    key: str  # Orca's
    low: Bound = 0
    high: Bound = 0
    kind: str = "process"  # or "filament"
    whole: bool = False
    words: dict | None = None  # our word: Orca's
    times: float = 1  # Orca's number for 1 of ours
    ending: str = ""
    silent: str | None = None  # what Orca takes when the profile does not say; without it, the setting is then not offered
    line: bool = False  # a line's width: may be a share of the nozzle, or left to another setting
    over: str | None = None  # the printer's setting that a filament's own replaces


_FASTEST = {"low": 1, "high": lambda r: r.fastest}
_SPEEDUP = {"low": 50, "high": lambda r: r.acceleration}
_LINE = {"low": lambda r: r.nozzle_mm * 0.5, "high": lambda r: r.nozzle_mm * 2, "line": True}
_SWITCH = {"off": "0", "on": "1"}
_PATTERNS = {
    "grid": "grid",
    "gyroid": "gyroid",
    "cubic": "cubic",
    "adaptive_cubic": "adaptivecubic",
    "crosshatch": "crosshatch",
    "honeycomb": "honeycomb",
    "honeycomb_3d": "3dhoneycomb",
    "triangles": "triangles",
    "lines": "line",
    "rectilinear": "rectilinear",
    "aligned_rectilinear": "alignedrectilinear",
    "concentric": "concentric",
    "lightning": "lightning",
}

TABLE = {
    m.name: m
    for m in (
        More("outer_wall_speed_mm_s", "outer_wall_speed", **_FASTEST),
        More("inner_wall_speed_mm_s", "inner_wall_speed", **_FASTEST),
        More("solid_infill_speed_mm_s", "internal_solid_infill_speed", **_FASTEST),
        More("top_speed_mm_s", "top_surface_speed", **_FASTEST),
        More("support_speed_mm_s", "support_speed", **_FASTEST),
        More("bridge_speed_mm_s", "bridge_speed", **_FASTEST),
        More("first_layer_speed_mm_s", "initial_layer_speed", **_FASTEST),
        More("travel_speed_mm_s", "travel_speed", **_FASTEST),
        More("acceleration_mm_s2", "default_acceleration", **_SPEEDUP),
        More("outer_wall_acceleration_mm_s2", "outer_wall_acceleration", silent="500", **_SPEEDUP),
        More("first_layer_acceleration_mm_s2", "initial_layer_acceleration", **_SPEEDUP),
        More("first_layer_height_mm", "initial_layer_print_height", 0.04, lambda r: r.nozzle_mm * 0.8),
        More("outer_wall_line_mm", "outer_wall_line_width", **_LINE),
        More("inner_wall_line_mm", "inner_wall_line_width", **_LINE),
        More("infill_line_mm", "sparse_infill_line_width", **_LINE),
        More("top_line_mm", "top_surface_line_width", **_LINE),
        More("first_layer_line_mm", "initial_layer_line_width", **_LINE),
        More("top_layers", "top_shell_layers", 0, 50, whole=True),
        More("bottom_layers", "bottom_shell_layers", 0, 50, whole=True),
        More("infill_pattern", "sparse_infill_pattern", words=_PATTERNS),
        More("infill_overlap_percent", "infill_wall_overlap", 0, 60, ending="%"),
        More("seam", "seam_position", words={w: w for w in ("aligned", "aligned_back", "back", "nearest", "random")}, silent="aligned"),
        More(
            "wall_order",
            "wall_sequence",
            words={"inner_first": "inner wall/outer wall", "outer_first": "outer wall/inner wall", "inner_outer_inner": "inner-outer-inner wall"},
            silent="inner wall/outer wall",
        ),
        More("top_smoothing", "ironing_type", words={"off": "no ironing", "last": "topmost", "top": "top", "all": "solid"}, silent="no ironing"),
        More("hole_size_mm", "xy_hole_compensation", -1, 1, times=0.5, silent="0"),
        More("outer_size_mm", "xy_contour_compensation", -1, 1, times=0.5, silent="0"),
        More("closed_gap_mm", "slice_closing_radius", 0, 1, times=0.5, silent="0.049"),  # Orca counts from each side of the gap
        More("first_layer_shrink_mm", "elefant_foot_compensation", 0, 1, silent="0"),
        More("support_shape", "support_type", words={"tree": "tree(auto)", "normal": "normal(auto)"}),
        More("support_from_plate_only", "support_on_build_plate_only", words=_SWITCH, silent="0"),
        More("support_angle_deg", "support_threshold_angle", 1, 89, whole=True, silent="30"),
        More("support_gap_mm", "support_top_z_distance", 0, 2, silent="0.2"),
        More("support_gap_below_mm", "support_bottom_z_distance", 0, 2, silent="0.2"),
        More("support_side_gap_mm", "support_object_xy_distance", 0, 5, silent="0.35"),
        More("brim_width_mm", "brim_width", 0.4, 30, silent="0"),
        More("brim_gap_mm", "brim_object_gap", 0, 2, silent="0"),
        More("skirt_loops", "skirt_loops", 0, 10, whole=True, silent="1"),
        More("skirt_distance_mm", "skirt_distance", 0, 20, silent="2"),
        More("fan_percent", "fan_max_speed", 0, 100, kind="filament"),
        More("fan_low_percent", "fan_min_speed", 0, 100, kind="filament"),
        More("bridge_fan_percent", "overhang_fan_speed", 0, 100, kind="filament"),
        More("fan_off_layers", "close_fan_the_first_x_layers", 0, 100, kind="filament", whole=True),
        More("layer_time_s", "slow_down_layer_time", 0, 300, kind="filament"),
        More("retraction_mm", "filament_retraction_length", 0, 15, kind="filament", over="retraction_length"),
        More("retraction_speed_mm_s", "filament_retraction_speed", 1, 200, kind="filament", over="retraction_speed"),
        More("lift_mm", "filament_z_hop", 0, 5, kind="filament", over="z_hop"),
        More("flow_percent", "filament_flow_ratio", 70, 130, kind="filament", times=0.01),
    )
}

# These change with another setting when they are not set themselves.
FOLLOW_SPEED = {"outer_wall_speed_mm_s", "inner_wall_speed_mm_s", "solid_infill_speed_mm_s", "top_speed_mm_s"}
_FOLLOW_ACCELERATION = ("outer_wall_acceleration", "inner_wall_acceleration", "top_surface_acceleration", "sparse_infill_acceleration", "internal_solid_infill_acceleration")

_UNIT = re.compile(r"_(mm|mm_s|mm_s2|mm3_s|g_cm3|percent|deg|c|s)$")
_UNITS = {"mm_s": "mm/s", "mm_s2": "mm/s2", "mm3_s": "mm3/s", "g_cm3": "g/cm3", "percent": "%", "deg": "degrees", "c": "C"}
_LARGE = 1e6


def label(name: str) -> tuple[str, str]:
    """What to call a setting in a message, and its unit."""
    found = _UNIT.search(name)
    return (_UNIT.sub("", name).replace("_", " "), _UNITS.get(found[1], found[1])) if found else (name.replace("_", " "), "")


def text(value: float) -> str:
    return f"{value:.6f}".rstrip("0").rstrip(".")


def same_shape(old, value: str):
    """Orca's settings are text, or a list with one for each nozzle."""
    return [value] * max(len(old), 1) if isinstance(old, list) else value


def checked_number(name: str, value, low: float, high: float, whole: bool = False) -> float:
    called, unit = label(name)
    if not usable(value) or (whole and value != int(value)):
        raise SlicerError("out_of_range", f"The {called} setting must be a {'whole ' if whole else ''}number.", name)
    if not low <= value <= high:
        raise SlicerError("out_of_range", f"The {called} must be between {low:g} and {high:g}{f' {unit}' if unit and unit != '%' else unit}.", name)
    return int(value) if whole else float(value)


def checked_word(name: str, value, words) -> str:
    if not isinstance(value, str) or value not in words:
        raise SlicerError("out_of_range", f"The {label(name)[0]} setting must be one of: {', '.join(words)}.", name)
    return value


def line_mm(process: dict, key: str, nozzle_mm: float) -> float:
    for name in (key, "line_width"):
        said = first(process.get(name))
        value = number(said.rstrip("%"))
        if value:
            return round(value * nozzle_mm / 100, 4) if said.endswith("%") else value
    return round(nozzle_mm * 1.125, 4)


def _own(row: More, profiles, nozzle_mm: float) -> float | str | None:
    """What the profile comes to, in our terms. None when our names cannot say it."""
    data = getattr(profiles, row.kind)
    if row.line:
        return line_mm(data, row.key, nozzle_mm)
    said = first(data.get(row.key))
    if row.over and said in ("", "nil"):
        said = first(profiles.machine.get(row.over))
    if row.name == "support_shape":
        said = "tree(auto)"  # `settings.build` always asks for these
    if said == "zig-zag":
        said = "rectilinear"  # the same to Orca
    if row.words:
        return next((ours for ours, orcas in row.words.items() if orcas == (said or row.silent)), None)
    value = number(said.rstrip("%") if row.ending else said)
    if value is None and row.silent is not None:
        value = number(row.silent)
    if value is None or not math.isfinite(value):
        return None
    if row.name == "brim_width_mm" and value <= 0:
        value = 5  # what `settings.build` writes for a profile without a width
    if row.name in ("top_layers", "bottom_layers"):  # Orca lays as many as make up the least thickness, if that is more
        value = max(value, math.ceil(_least_mm(row, data) / (number(data.get("layer_height"), 0.2) or 0.2) - 1e-6) if value else 0)
    value = round(value / row.times, 4)
    return int(value) if row.whole else value


def _least_mm(row: More, process: dict) -> float:
    return number(process.get(row.key.replace("layers", "thickness")), 0) or 0


def _bounds(row: More, own: float, room: Room) -> tuple[float, float]:
    """The profile's own value is always allowed."""
    low, high = (round(b(room), 4) if callable(b) else b for b in (row.low, row.high))
    return min(low, own), max(high, own)


def room_of(printer, machine: dict, fastest: float) -> Room:
    return Room(printer.nozzle_mm, fastest, highest_acceleration(machine))


def highest_acceleration(machine: dict) -> float:
    return number(machine.get("machine_max_acceleration_x")) or 20000


def offered(profiles, room: Room) -> dict:
    """`{name: {value, low, high}}`, or `{name: {value, choices}}`: every setting that this printer and filament have."""
    out = {}
    for row in TABLE.values():
        own = _own(row, profiles, room.nozzle_mm)
        if own is None:
            continue
        if row.name == "outer_wall_acceleration_mm_s2" and not number(profiles.process.get("default_acceleration")):
            continue  # Orca then leaves all of them to the printer
        if row.words:
            out[row.name] = {"value": own, "choices": list(row.words)}
        else:
            low, high = _bounds(row, own, room)
            out[row.name] = {"value": own, "low": low, "high": high}
        if row.name in ("top_layers", "bottom_layers"):  # what `value` comes from, for another layer height
            out[row.name] |= {"at_least": int(number(first(profiles.process.get(row.key))) or 0), "least_mm": _least_mm(row, profiles.process)}
    return out


def read(given: dict, profiles, room: Room, layer_mm: float) -> dict:
    """The settings of the table among the client's, checked."""
    can, out = offered(profiles, room), {}
    for name, value in given.items():
        if name not in TABLE:
            continue
        if name not in can:
            raise SlicerError("unknown_setting", f"This printer does not have the {label(name)[0]} setting.", name)
        here = can[name]
        if "choices" in here:
            out[name] = checked_word(name, value, here["choices"])
        else:
            out[name] = checked_number(name, value, here["low"], here["high"], TABLE[name].whole)
    check_fans(out)
    first_layer = out.get("first_layer_height_mm") or number(profiles.process.get("initial_layer_print_height"), 0) or 0
    for name, row in TABLE.items():  # Orca refuses these with a bare number
        thick = first_layer if name == "first_layer_line_mm" else layer_mm
        if row.line and name in out and out[name] <= thick:
            raise SlicerError("out_of_range", f"The {label(name)[0]} must be wider than its layer is thick ({thick:g} mm).", name)
    return out


def check_fans(chosen: dict) -> None:
    if chosen.get("fan_low_percent", 0) > chosen.get("fan_percent", 100):
        raise SlicerError("out_of_range", "The fan on slow layers cannot be faster than on quick ones.", "fan_low_percent")


def scaled(value, factor: float, most: float = _LARGE):
    """A speed, or one for each nozzle, never above `most` unless it was already. A percentage follows another speed by itself."""
    if isinstance(value, list):
        return [scaled(v, factor, most) for v in value]
    speed = number(value)
    return value if speed is None else text(min(speed * factor, max(most, speed)))


def write_filament(filament: dict, chosen: dict) -> None:
    """The filament's settings of the table, into its profile."""
    for name, value in chosen.items():
        row = TABLE.get(name)
        if row and row.kind == "filament":
            filament[row.key] = same_shape(filament.get(row.key), text(value * row.times))
    if "retraction_speed_mm_s" in chosen:
        filament["filament_deretraction_speed"] = same_shape(filament.get("filament_deretraction_speed"), text(chosen["retraction_speed_mm_s"]))
    # The fan that was not set gives way to the one that was.
    if "fan_percent" in chosen and "fan_low_percent" not in chosen and (number(filament.get("fan_min_speed")) or 0) > chosen["fan_percent"]:
        filament["fan_min_speed"] = same_shape(filament.get("fan_min_speed"), text(chosen["fan_percent"]))
    if "fan_low_percent" in chosen and "fan_percent" not in chosen and (number(filament.get("fan_max_speed")) or 0) < chosen["fan_low_percent"]:
        filament["fan_max_speed"] = same_shape(filament.get("fan_max_speed"), text(chosen["fan_low_percent"]))


def write_process(process: dict, chosen: dict, fastest: float, most_acceleration: float) -> None:
    """The print's settings of the table, into its profile. After `speed_mm_s`, which some of them would otherwise follow."""
    if "acceleration_mm_s2" in chosen:
        usual = number(process.get("default_acceleration"))
        for key in _FOLLOW_ACCELERATION if usual else ():
            if key in process:
                process[key] = scaled(process[key], chosen["acceleration_mm_s2"] / usual, most_acceleration)
        if usual and "outer_wall_acceleration" not in process:
            process["outer_wall_acceleration"] = text(min(500 * chosen["acceleration_mm_s2"] / usual, max(most_acceleration, 500)))
    if "first_layer_speed_mm_s" in chosen:
        usual = number(process.get("initial_layer_speed"))
        if usual and "initial_layer_infill_speed" in process:
            process["initial_layer_infill_speed"] = scaled(process["initial_layer_infill_speed"], chosen["first_layer_speed_mm_s"] / usual, fastest)
    for name, value in chosen.items():
        row = TABLE[name]
        if row.kind == "process":
            process[row.key] = same_shape(process.get(row.key), row.words[value] if row.words else text(value * row.times) + row.ending)
    for name in ("top_layers", "bottom_layers"):
        if name in chosen:
            process[TABLE[name].key.replace("layers", "thickness")] = "0"
    if "support_shape" in chosen:
        process["support_style"] = "default"  # a profile's own style may be one of the other shape's
