"""Printers and filaments of the user's own: "based on X, with these changes" (docs/slicer-worker-briefs.md, "Added by G1").

They are sent whole with every request and never kept here. All that is taken from the request is numbers inside the ranges below, two fixed words and
the id of one of Orca's own profiles. Everything else, the start and end code above all, is Orca's.
"""

import math
import re
from dataclasses import dataclass, field

from app.slicer import limits, more_settings
from app.slicer.errors import SlicerError
from app.slicer.models import usable
from app.slicer.more_settings import checked_number, checked_word, same_shape, text
from app.slicer.profiles import PLATE_KEYS, first, nozzle_temperatures, number

COLDEST_LIMIT_C = 150  # a printer that cannot reach this melts nothing
_SHAPES = {"rectangle", "round"}
_ZEROS = {"corner", "centre"}
_CORNERS = 72  # of the outline of a round plate

PRINTER_RANGES = {
    "width_mm": (50, 1000),
    "depth_mm": (50, 1000),
    "height_mm": (50, 1000),
    "nozzle_mm": (0.1, 1.2),
    "max_nozzle_c": (COLDEST_LIMIT_C, limits.HARDEST_NOZZLE_C),
    "max_bed_c": (0, limits.HARDEST_BED_C),
    "max_speed_mm_s": (10, 1000),
    "max_acceleration_mm_s2": (50, 50000),
}
FILAMENT_RANGES = {
    "nozzle_c": (COLDEST_LIMIT_C, limits.HARDEST_NOZZLE_C),
    "first_layer_nozzle_c": (COLDEST_LIMIT_C, limits.HARDEST_NOZZLE_C),
    "bed_c": (0, limits.HARDEST_BED_C),
    "first_layer_bed_c": (0, limits.HARDEST_BED_C),
    "nozzle_low_c": (COLDEST_LIMIT_C, limits.HARDEST_NOZZLE_C),
    "nozzle_high_c": (COLDEST_LIMIT_C, limits.HARDEST_NOZZLE_C),
    "density_g_cm3": (0.5, 10),
    "max_flow_mm3_s": (0.5, 100),
} | {row.name: (row.low, row.high) for row in more_settings.TABLE.values() if row.kind == "filament"}
_HOT = {"max_nozzle_c", "max_bed_c", "nozzle_c", "first_layer_nozzle_c", "bed_c", "first_layer_bed_c", "nozzle_low_c", "nozzle_high_c"}


@dataclass(frozen=True)
class CustomPrinter:
    shape: str
    width_mm: float
    depth_mm: float
    height_mm: float
    zero: str
    nozzle_mm: float
    max_speed_mm_s: float
    max_acceleration_mm_s2: float
    limits: limits.Limits
    outline: list = field(repr=False)

    def scale(self, base_nozzle_mm: float) -> float:
        return self.nozzle_mm / base_nozzle_mm


def _fields(given: dict, what: str, known) -> None:
    for name in given:
        if name not in known:
            raise SlicerError("bad_request", f"The {what} has something in it that the slicer does not know: {str(name)[:40]}.", what)


def _number(what: str, name: str, value, ranges: dict) -> float:
    low, high = ranges[name]
    if name in _HOT and usable(value) and value > high:
        called = "bed" if "bed" in name else "nozzle"
        raise SlicerError("over_temperature", f"{value:g} C is hotter than this server allows for any printer's {called}. The most is {high:g} C.", f"{what}.{name}")
    try:
        return checked_number(name, value, low, high, name in more_settings.TABLE and more_settings.TABLE[name].whole)
    except SlicerError as exc:
        raise SlicerError(exc.code, exc.message, f"{what}.{name}") from None


def read_printer(given: dict) -> CustomPrinter:
    """Everything but the base, which only the library knows."""
    _fields(given, "printer", {"base", "shape", "zero", "confirmed", *PRINTER_RANGES})
    if given.get("confirmed") is not True:
        raise SlicerError("bad_request", "Confirm the printer's size and highest temperatures first.", "printer.confirmed")
    shape, zero = (checked_word(name, given.get(name), words) for name, words in (("shape", sorted(_SHAPES)), ("zero", sorted(_ZEROS))))
    wanted = dict(given)
    if shape == "round":
        wanted.setdefault("depth_mm", wanted.get("width_mm"))
    values = {}
    for name in PRINTER_RANGES:
        if name not in wanted:
            raise SlicerError("bad_request", f"The printer does not say its {more_settings.label(name)[0]}.", f"printer.{name}")
        values[name] = _number("printer", name, wanted[name], PRINTER_RANGES)
    if shape == "round" and values["depth_mm"] != values["width_mm"]:
        raise SlicerError("bad_request", "A round plate has one size across.", "printer.depth_mm")
    allowed = limits.Limits(values.pop("max_nozzle_c"), values.pop("max_bed_c"), True)
    return CustomPrinter(shape=shape, zero=zero, limits=allowed, outline=_outline(shape, zero, values["width_mm"], values["depth_mm"]), **values)


def _outline(shape: str, zero: str, width: float, depth: float) -> list:
    x0, y0 = (-width / 2, -depth / 2) if zero == "centre" else (0.0, 0.0)
    if shape == "rectangle":
        return [[x0, y0], [x0 + width, y0], [x0 + width, y0 + depth], [x0, y0 + depth]]
    r = width / 2
    turns = (2 * math.pi * i / _CORNERS for i in range(_CORNERS))
    return [[round(x0 + r + r * math.cos(t), 3), round(y0 + r + r * math.sin(t), 3)] for t in turns]


def _low(outline: list) -> tuple[float, float]:
    return min(p[0] for p in outline), min(p[1] for p in outline)


def moved_area(area: list, base_outline: list, custom: CustomPrinter) -> list:
    """An area the base keeps clear, at the same place seen from the front left corner."""
    (ax, ay), (bx, by) = _low(custom.outline), _low(base_outline)
    return [[x + ax - bx, y + ay - by] for x, y in area]


def _points(area: list) -> list[str]:
    return [f"{text(x) or '0'}x{text(y) or '0'}" for x, y in area]


def machine(base: dict, custom: CustomPrinter, base_nozzle_mm: float, base_outline: list, excluded: list) -> dict:
    """The base's machine profile with the user's size, nozzle and highest speeds. Its name stays: Orca matches the other profiles by it."""
    out = dict(base)
    out["printable_area"] = _points(custom.outline)
    out["printable_height"] = text(custom.height_mm)
    out["nozzle_diameter"] = same_shape(base.get("nozzle_diameter"), text(custom.nozzle_mm))
    if excluded:
        out["bed_exclude_area"] = _points(excluded[0])
    for key in ("min_layer_height", "max_layer_height"):
        if key in out:
            out[key] = more_settings.scaled(out[key], custom.scale(base_nozzle_mm))
    for axis in "xy":
        out[f"machine_max_speed_{axis}"] = same_shape(base.get(f"machine_max_speed_{axis}"), text(custom.max_speed_mm_s))
        out[f"machine_max_acceleration_{axis}"] = same_shape(base.get(f"machine_max_acceleration_{axis}"), text(custom.max_acceleration_mm_s2))
    for key in ("machine_max_speed_z", "machine_max_speed_e"):
        out[key] = _at_most(base.get(key), custom.max_speed_mm_s)
    for key in ("machine_max_acceleration_z", "machine_max_acceleration_e", "machine_max_acceleration_extruding", "machine_max_acceleration_travel", "machine_max_acceleration_retracting"):
        out[key] = _at_most(base.get(key), custom.max_acceleration_mm_s2)
    # What each nozzle of a larger printer reaches, and where its probe goes, was measured for the base.
    for key in ("extruder_printable_area", "extruder_printable_height"):
        out.pop(key, None)
    xs, ys = [p[0] for p in custom.outline], [p[1] for p in custom.outline]
    shift = [a - b for a, b in zip(_low(custom.outline), _low(base_outline))]  # the same place, seen from the front left corner
    for key, edge, pick in (("bed_mesh_min", (min(xs), min(ys)), max), ("bed_mesh_max", (max(xs), max(ys)), min)):
        said = base.get(key)
        own = [number(v) for v in (said if isinstance(said, list) else str(said or "").split(","))]
        if len(own) == 2 and None not in own:
            ends = [text(pick(a + by, b)) or "0" for a, b, by in zip(own, edge, shift)]
            out[key] = ends if isinstance(said, list) else ",".join(ends)
    return out


def _at_most(value, most: float):
    if isinstance(value, list):
        return [_at_most(v, most) for v in value]
    own = number(value)
    return text(most if not own else min(own, most))  # 0 is "no limit"


_WIDTH = re.compile(r"(?:^|_)line_width$")
_SPEED = re.compile(r"_speed(_z)?$")


# What Orca takes for a speed that a profile does not mention: these too must stay below the printer's highest.
_SILENT = {
    "bridge_speed": "25", "gap_infill_speed": "30", "initial_layer_infill_speed": "60", "initial_layer_speed": "30", "inner_wall_speed": "60",
    "internal_bridge_speed": "150%", "internal_solid_infill_speed": "100", "outer_wall_speed": "60", "skirt_speed": "50", "sparse_infill_speed": "100",
    "support_interface_speed": "80", "support_speed": "80", "top_surface_speed": "100", "travel_speed": "120", "wipe_tower_max_purge_speed": "90",
    "default_acceleration": "500", "initial_layer_acceleration": "300", "inner_wall_acceleration": "10000", "outer_wall_acceleration": "500",
    "top_surface_acceleration": "500", "travel_acceleration": "10000",
}  # fmt: skip


# Orca takes a share of another speed only for these. In any other it reads "35%" as 35 mm/s, or takes its own figure from `_SILENT`.
_SHARES = re.compile(r"^(small_perimeter_speed|overhang_[1-4]_4_speed|overhang_totally_speed|internal_bridge_speed|initial_layer_travel_speed|scarf_joint_speed)$|_acceleration$")


def same_plate(base_outline: list, base_height: float, custom: CustomPrinter) -> bool:
    """Whether the base's start and end code was written for a plate just like this one."""

    def box(outline: list) -> list:
        xs, ys = [p[0] for p in outline], [p[1] for p in outline]
        return [min(xs), min(ys), max(xs), max(ys)]

    alike = (len(base_outline) == 4) == (custom.shape == "rectangle") and custom.height_mm >= base_height
    return alike and all(abs(a - b) < 0.1 for a, b in zip(box(base_outline), box(custom.outline)))


def process(base: dict, custom: CustomPrinter, base_nozzle_mm: float) -> dict:
    """The base's print settings for this nozzle, and with no speed above the printer's highest."""
    base, factor = _SILENT | base, custom.scale(base_nozzle_mm)
    out = dict(base)
    for key, value in base.items():
        if factor != 1 and (_WIDTH.search(key) or key in ("layer_height", "initial_layer_print_height")):
            out[key] = more_settings.scaled(value, factor)
        elif _SPEED.search(key):
            out[key] = _slowed(value, custom.max_speed_mm_s, None if _SHARES.search(key) else number(_SILENT.get(key)) or 0)
        elif key.endswith("_acceleration"):
            out[key] = _slowed(value, custom.max_acceleration_mm_s2)
    return out


def _slowed(value, most: float, silent: float | None = None):
    """`silent` is what Orca may take in place of a percentage. None where it knows them."""
    if isinstance(value, list):
        return [_slowed(v, most, silent) for v in value]
    if str(value).endswith("%"):
        share = number(str(value)[:-1]) or 0
        if silent is None:  # of another speed, which may be the highest already
            return "100%" if share > 100 else value
        return value if max(share, silent) <= most else text(most)
    own = number(value)
    return value if own is None or own <= most else text(most)


def read_filament(given: dict, printer_limits: limits.Limits) -> dict:
    """The user's values, checked. The base stays for the library."""
    _fields(given, "filament", {"base", *FILAMENT_RANGES})
    out = {name: _number("filament", name, value, FILAMENT_RANGES) for name, value in given.items() if name != "base"}
    for name, most, part in (
        ("nozzle_c", printer_limits.max_nozzle_c, "nozzle"),
        ("first_layer_nozzle_c", printer_limits.max_nozzle_c, "nozzle"),
        ("bed_c", printer_limits.max_bed_c, "bed"),
        ("first_layer_bed_c", printer_limits.max_bed_c, "bed"),
    ):
        if out.get(name, 0) > most:
            raise SlicerError("over_temperature", f"This filament needs {out[name]:g} C, and this printer's {part} may go up to {most:g} C.", f"filament.{name}")
    more_settings.check_fans(out)
    return out


def filament_for_nozzle(base: dict, custom: CustomPrinter, base_nozzle_mm: float) -> dict:
    """Less plastic a second goes through a smaller nozzle than the base's; for a larger one the profile's figure stays the safe one."""
    factor, key = custom.scale(base_nozzle_mm), "filament_max_volumetric_speed"
    return base | {key: more_settings.scaled(base[key], factor**2)} if factor < 1 and key in base else base


def own_bed(base: dict, values: dict, machine: dict) -> tuple[float, float] | None:
    """(usual, first layer) when the user said either. Here 0 is a cold bed; in Orca's profiles it is "not stated"."""
    from app.slicer.profiles import bed_temperatures

    if "bed_c" not in values and "first_layer_bed_c" not in values:
        return None
    usual, start = bed_temperatures(base, machine)
    now = values.get("bed_c", usual)
    return now, values.get("first_layer_bed_c", max(now + start - usual, 0) if now else 0)


def filament(base: dict, values: dict, machine: dict) -> dict:
    """The base's filament profile with the user's values. The first layer keeps its difference when only the usual temperature was given."""
    out = dict(base)

    def put(key: str, value: float) -> None:
        out[key] = same_shape(base.get(key), text(value))

    usual, start = nozzle_temperatures(base)
    if "nozzle_c" in values or "first_layer_nozzle_c" in values:
        now = values.get("nozzle_c", usual)
        put("nozzle_temperature", now)
        put("nozzle_temperature_initial_layer", values.get("first_layer_nozzle_c", now + start - usual))
    if bed := own_bed(base, values, machine):
        for key in PLATE_KEYS:
            put(key, bed[0])
            put(f"{key}_initial_layer", bed[1])
    for name, key in (
        ("nozzle_low_c", "nozzle_temperature_range_low"),
        ("nozzle_high_c", "nozzle_temperature_range_high"),
        ("density_g_cm3", "filament_density"),
        ("max_flow_mm3_s", "filament_max_volumetric_speed"),
    ):
        if name in values:
            put(key, values[name])
    low, high = (number(first(out.get(f"nozzle_temperature_range_{end}"))) for end in ("low", "high"))
    if low and high and low > high:
        raise SlicerError("out_of_range", "The filament's lowest nozzle temperature is above its highest.", "filament.nozzle_low_c")
    more_settings.write_filament(out, {k: v for k, v in values.items() if k in more_settings.TABLE})
    return out
