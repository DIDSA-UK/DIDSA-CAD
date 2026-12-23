"""Our settings (names and ranges in docs/slicer-worker-briefs.md) and what they are in Orca's files.

A client's values reach Orca only from here: numbers we have checked and a few fixed words, under setting names written in this file.
"""

import re
from dataclasses import asdict, dataclass, field

from app.slicer import more_settings, profiles
from app.slicer.errors import SlicerError
from app.slicer.models import usable
from app.slicer.more_settings import same_shape as _same_shape
from app.slicer.more_settings import scaled as _scaled
from app.slicer.more_settings import text as _text
from app.slicer.profiles import first, number
from app.slicer.words import BODY_MARK, END_MARK, MAKER_MARK, START_MARK

COLDEST_NOZZLE_C = 150
_SCALED_SPEEDS = ("outer_wall_speed", "inner_wall_speed", "internal_solid_infill_speed", "top_surface_speed", "gap_infill_speed")
_BRIM = {"off": "no_brim", "auto": "auto_brim", "on": "outer_only"}
_BRIM_MM = 5
# A heater command with a temperature of its own, which would win over the chosen one (four of re3D's filaments). A comment is matched first, and left.
_FIXED_HEAT = re.compile(r"(;.*)|(?<![A-Za-z0-9_])(M(?:(104|109)|140|190)(?!\d)[^;{}\n]*?[SR][ \t]*)(\d+(?:\.\d+)?)")
_SUPPORTS = {"off": "0", "on": "1"}

_MAKERS_CODE = ("before_layer_change_gcode", "layer_change_gcode", "time_lapse_gcode", "change_filament_gcode")


@dataclass(frozen=True)
class Settings:
    layer_height_mm: float
    speed_mm_s: float
    walls: int
    infill_percent: float
    nozzle_c: float
    bed_c: float
    supports: str
    bed_grip: str
    more: dict = field(default_factory=dict)  # those of `more_settings.TABLE` that the client set, and no others

    def agreed(self) -> dict:
        """The eight that every client knows."""
        return {name: value for name, value in asdict(self).items() if name != "more"}


@dataclass(frozen=True)
class Profiles:
    """The three flattened profiles of one job."""

    machine: dict
    process: dict
    filament: dict
    own_bed: tuple[float, float] | None = None  # of a filament of the user's own, where 0 is a cold bed

    @property
    def bed(self) -> tuple[float, float]:
        """(usual, first layer)"""
        return self.own_bed or profiles.bed_temperatures(self.filament, self.machine)


def _with_heat(code: str, nozzle: float, bed: float) -> str:
    """The code with the chosen temperatures in place of its own. Where it heats several zones differently, the hottest gets the chosen one."""
    own = [float(found[4]) for found in _FIXED_HEAT.finditer(code) if found[3]]

    def chosen(found: re.Match) -> str:
        if found[1] or not float(found[4]):
            return found[0]
        return found[2] + _text(round(max(nozzle - (max(own) - float(found[4])), 0) if found[3] else bed))

    return _FIXED_HEAT.sub(chosen, code)


def _speed(process: dict) -> float | None:
    value = number(process.get("sparse_infill_speed"))
    return value if value and value > 0 else None


def defaults(p: Profiles) -> Settings:
    layer = number(p.process.get("layer_height"), 0.2)
    walls = number(p.process.get("wall_loops"), 2)
    infill = number(first(p.process.get("sparse_infill_density")).rstrip("%"), 15)
    brim = {v: k for k, v in _BRIM.items()}.get(first(p.process.get("brim_type")), "auto")
    return Settings(
        layer_height_mm=layer,
        speed_mm_s=_speed(p.process) or 50,
        walls=min(max(int(walls), 1), 10),
        infill_percent=min(max(infill, 0), 100),
        nozzle_c=profiles.nozzle_temperatures(p.filament)[0],
        bed_c=p.bed[0],
        supports="on" if first(p.process.get("enable_support")) == "1" else "off",
        bed_grip=brim,
    )


def wall_line_mm(process: dict, nozzle_mm: float) -> float:
    """About how thick one wall is: the mean of the outer and inner lines."""
    return round(sum(more_settings.line_mm(process, key, nozzle_mm) for key in ("outer_wall_line_width", "inner_wall_line_width")) / 2, 3)


def fastest_mm_s(machine: dict, base: Settings) -> float:
    """The most `speed_mm_s` may be."""
    return max(number(machine.get("machine_max_speed_x")) or 500, base.speed_mm_s)


def read(given, base: Settings, printer, p: Profiles) -> Settings:
    """The client's settings, checked, over the defaults."""
    if not isinstance(given, dict):
        raise SlicerError("out_of_range", "The settings are not in a form the slicer can read.", "settings")
    known = base.agreed()
    for name in given:
        if name not in known and name not in more_settings.TABLE:
            raise SlicerError("unknown_setting", "The slicer does not have one of these settings.", str(name)[:60])

    ranges = {
        "layer_height_mm": (min(0.04, base.layer_height_mm), max(round(printer.nozzle_mm * 0.8, 3), base.layer_height_mm), "mm"),
        "speed_mm_s": (min(5, base.speed_mm_s), fastest_mm_s(p.machine, base), "mm/s"),
        "walls": (1, 10, "walls"),
        "infill_percent": (0, 100, "%"),
        "nozzle_c": (COLDEST_NOZZLE_C, printer.limits.max_nozzle_c, "C"),
        "bed_c": (0, printer.limits.max_bed_c, "C"),
    }
    words = {"supports": _SUPPORTS, "bed_grip": _BRIM}
    out = dict(known)
    for name, value in given.items():
        if name not in known:
            continue
        label = more_settings.label(name)[0]
        if name in words:
            if not isinstance(value, str) or value not in words[name]:
                raise SlicerError("out_of_range", f"The {label} setting must be one of: {', '.join(words[name])}.", name)
            out[name] = value
            continue
        low, high, unit = ranges[name]
        if not usable(value) or (name == "walls" and value != int(value)):
            raise SlicerError("out_of_range", f"The {label} setting must be a {'whole ' if name == 'walls' else ''}number.", name)
        if name in ("nozzle_c", "bed_c") and value > high:
            part = "nozzle" if name == "nozzle_c" else "bed"
            raise SlicerError("over_temperature", f"{value:g} C is too hot for this printer's {part}. The most is {high:g} C.", name)
        if not low <= value <= high:
            raise SlicerError("out_of_range", f"The {label} must be between {low:g} and {high:g} {unit}.", name)
        out[name] = int(value) if name == "walls" else float(value)
    return Settings(**out, more=more_settings.read(given, p, more_settings.room_of(printer, p.machine, fastest_mm_s(p.machine, base)), out["layer_height_mm"]))


def _heaters_off(end_code: str, chamber: bool) -> list[str]:
    """What the maker's end code leaves out. Over forty profiles (Flashforge's, for one) rely on the printer to turn its bed off."""
    if re.search(r"^\s*TURN_OFF_HEATERS\b", end_code, re.M):
        return []
    return [f"{word} S0" for word in ("M104", "M140", *(("M141",) if chamber else ())) if not re.search(rf"^[^;\n]*\b{word}\b[^;\n]*\bS0\b", end_code, re.M)]


def build(p: Profiles, chosen: Settings, limits) -> Profiles:
    """The profiles Orca gets: the maker's, with the chosen settings written in. Nothing may be written as empty text: Orca crashes on it."""
    machine, process, filament = dict(p.machine), dict(p.process), dict(p.filament)

    process["layer_height"] = _text(chosen.layer_height_mm)
    process["wall_loops"] = str(chosen.walls)
    process["sparse_infill_density"] = f"{_text(chosen.infill_percent)}%"
    process["enable_support"] = _SUPPORTS[chosen.supports]
    process["support_type"] = "tree(auto)"
    process["brim_type"] = _BRIM[chosen.bed_grip]
    if chosen.bed_grip == "on" and not (number(process.get("brim_width")) or 0) > 0:
        process["brim_width"] = str(_BRIM_MM)  # many profiles say 0, and then there would be none
    usual_speed, fastest = _speed(process), fastest_mm_s(machine, chosen)
    if usual_speed and usual_speed != chosen.speed_mm_s:
        for key in _SCALED_SPEEDS:
            if key in process:
                process[key] = _scaled(process[key], chosen.speed_mm_s / usual_speed, fastest)
    process["sparse_infill_speed"] = _same_shape(process.get("sparse_infill_speed"), _text(chosen.speed_mm_s))
    more_settings.write_process(process, chosen.more, fastest, more_settings.highest_acceleration(machine))
    more_settings.write_filament(filament, chosen.more)
    if process["enable_support"] == "1":  # Orca stops at a branch thinner than the line it is drawn with, as any is with a wide nozzle
        line = more_settings.line_mm(process, "support_line_width", number(first(machine.get("nozzle_diameter"))) or 0.4)
        for key, usual, least in (("tree_support_tip_diameter", 0.8, line), ("tree_support_branch_diameter", 5, 2 * line), ("tree_support_branch_diameter_organic", 2, 2 * line)):
            if (number(first(process.get(key))) or usual) < least:
                process[key] = _same_shape(process.get(key), _text(least))
    process.pop("post_process", None)  # programs to run on the file: never

    usual, start = profiles.nozzle_temperatures(p.filament)
    first_layer_nozzle = min(max(chosen.nozzle_c + start - usual, COLDEST_NOZZLE_C), limits.max_nozzle_c)
    filament["nozzle_temperature"] = _same_shape(filament.get("nozzle_temperature"), _text(round(chosen.nozzle_c)))
    filament["nozzle_temperature_initial_layer"] = _same_shape(filament.get("nozzle_temperature_initial_layer"), _text(round(first_layer_nozzle)))
    usual, start = p.bed
    if chosen.bed_c == usual:
        first_layer_bed = start
    else:  # as much warmer than the rest as it was, and cold if it was
        first_layer_bed = 0 if not chosen.bed_c or (usual and not start) else chosen.bed_c + (start - usual if usual else 0)
    first_layer_bed = min(max(first_layer_bed, 0), limits.max_bed_c)
    for key in profiles.PLATE_KEYS:  # the same on every kind of plate, and the plate named, so it cannot matter which one Orca takes
        filament[key] = _same_shape(filament.get(key), _text(round(chosen.bed_c)))
        filament[f"{key}_initial_layer"] = _same_shape(filament.get(f"{key}_initial_layer"), _text(round(first_layer_bed)))
    code = _with_heat(profiles.first_text(filament.get("filament_start_gcode")), first_layer_nozzle, first_layer_bed)
    filament["filament_start_gcode"] = [code]
    process["curr_bed_type"] = profiles.ONE_PLATE

    for data in (process, filament):  # which fit has been settled (`profiles.fits`); Orca's command line does not know the general filaments' way
        data["compatible_printers"] = [machine["name"]]
        data.pop("compatible_printers_condition", None)
    # Only for printers that cut the filament to change it. The app takes any number, the command line only 10 to 18.
    if not 10 <= (number(machine.get("retraction_distances_when_cut")) or 0) <= 18:
        machine.pop("retraction_distances_when_cut", None)

    code = profiles.first_text(machine.get("machine_start_gcode"))
    machine["machine_start_gcode"] = f"{START_MARK}\n{code}\n{BODY_MARK}"
    for key in _MAKERS_CODE:
        code = profiles.first_text(machine.get(key))
        if re.search(r"^\s*G[0-3]\b", code, re.M):
            machine[key] = f"{MAKER_MARK}\n{code}\n{BODY_MARK}"
    heats = [machine["machine_start_gcode"], filament["filament_start_gcode"][0]]
    chamber = first(filament.get("activate_chamber_temp_control")) == "1" or any(re.search(r"^[^;\n]*\bM1[49]1\b", c, re.M) for c in heats)
    code = profiles.first_text(machine.get("machine_end_gcode"))
    machine["machine_end_gcode"] = "\n".join([END_MARK, code, *_heaters_off(code, chamber)])
    return Profiles(machine, process, filament)
