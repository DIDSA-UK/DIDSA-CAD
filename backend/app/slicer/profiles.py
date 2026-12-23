"""Orca's printer, quality ("process") and filament profiles, read from its own files.

Orca keeps them as JSON files that inherit from one another, one folder per maker, listed in `<maker>.json`. Its command line refuses a
profile that still has `inherits`, so each is merged with its parents, child values last. Reading every maker's files is slow on a small
computer: it is done once, when first asked, and only the printer list is kept; a maker's profiles are then read again when used.
"""

import hashlib
import json
import logging
import re
import threading
from collections import OrderedDict
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import TYPE_CHECKING

from app.slicer import limits
from app.slicer.errors import SlicerError
from app.slicer.words import lines_of, macro_in

if TYPE_CHECKING:
    from app.slicer.custom import CustomPrinter

log = logging.getLogger(__name__)

LIBRARY = "OrcaFilamentLibrary"  # filaments every maker's printers may use
_LISTS = {"machine_model_list": "machine_model", "machine_list": "machine", "process_list": "process", "filament_list": "filament"}
_MAKERS_KEPT = 4

# The bed temperature setting of each kind of plate, and Orca's name for the plate.
_PLATES = {
    "hot_plate_temp": "High Temp Plate",
    "textured_plate_temp": "Textured PEI Plate",
    "eng_plate_temp": "Engineering Plate",
    "cool_plate_temp": "Cool Plate",
}
_TEXTURED = ("Textured PEI Plate", "4")  # how a printer profile says its own plate is the textured one


def first(value, default: str = "") -> str:
    """A setting is text or a list with one entry per nozzle; the first entry."""
    if isinstance(value, list):
        value = value[0] if value else None
    return default if value is None else str(value).split(",")[0].strip()


def number(value, default: float | None = None) -> float | None:
    try:
        return float(first(value))
    except ValueError:
        return default


def points(value) -> list[list[float]]:
    """`["0x0", "220x0", ...]`, or the same in one text. Empty and unreadable entries are left out, and a point that repeats the one before."""
    text = ",".join(str(v) for v in value) if isinstance(value, list) else str(value or "")
    out: list[list[float]] = []
    for part in text.split(","):
        found = re.fullmatch(r"\s*(-?\d*\.?\d+)x(-?\d*\.?\d+)\s*", part)
        if found:
            point = [float(found[1]), float(found[2])]
            if not out or out[-1] != point:
                out.append(point)
    if len(out) > 1 and out[0] == out[-1]:
        out.pop()
    return out


def make_id(kind: str, maker: str, name: str) -> str:
    """Safe in an address and the same after a restart: it depends on the profile's name only."""
    slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")[:60].strip("-")
    return f"{slug}-{hashlib.sha256(f'{kind}/{maker}/{name}'.encode()).hexdigest()[:8]}"


@dataclass(frozen=True)
class Printer:
    id: str
    maker_key: str  # the profile folder
    maker: str
    name: str
    model: str
    nozzle_mm: float
    checked: bool
    klipper_like: bool  # G90 / G91 leave the extruder alone
    outline: list
    excluded: list
    height_mm: float
    limits: limits.Limits
    custom: "CustomPrinter | None" = None  # one of the user's own; `maker_key` and `name` are then its base's, and `id` is empty
    other_plate: bool = False  # its start and end code were written for a plate unlike its own


@dataclass(frozen=True)
class Quality:
    id: str
    key: str  # Orca's exact name
    name: str
    layer_height_mm: float


@dataclass(frozen=True)
class Filament:
    id: str
    maker_key: str
    key: str
    name: str
    type: str
    nozzle_low_c: float
    nozzle_high_c: float
    custom: dict | None = None  # the user's own values


@dataclass
class Maker:
    title: str
    files: dict = field(default_factory=dict)  # (kind, name) -> the file as it is


def start_code_is_plain(code: str) -> bool:
    """Whether the start code itself homes the printer and waits for the nozzle, and calls no macro stored in the printer."""

    def says(word: str) -> bool:
        return re.search(rf"^[^;\n]*(?<![A-Za-z0-9_]){word}(?![0-9.])", code, re.M) is not None

    return says("G28") and says("M109") and not any(map(macro_in, lines_of(code)))


class Library:
    def __init__(self, folder: Path):
        self.folder = Path(folder)
        self._lock = threading.RLock()
        self._makers: OrderedDict[str, Maker] = OrderedDict()
        self._printers: dict[str, Printer] | None = None

    # --- reading ---

    def _read(self, key: str) -> Maker:
        index = json.loads((self.folder / f"{key}.json").read_text(encoding="utf-8"))
        maker = Maker(title=index.get("name") or key)
        for list_name, kind in _LISTS.items():
            for entry in index.get(list_name) or []:
                try:
                    data = json.loads((self.folder / key / entry["sub_path"]).read_text(encoding="utf-8"))
                    maker.files[(kind, data["name"])] = data
                except (OSError, ValueError, KeyError, TypeError) as exc:
                    log.warning("slicer: skipped a profile of %s: %s", key, exc)
        return maker

    def _maker(self, key: str) -> Maker:
        with self._lock:
            maker = self._makers.pop(key, None) or self._read(key)
            self._makers[key] = maker
            for old in [k for k in self._makers if k not in (key, LIBRARY)][: max(0, len(self._makers) - _MAKERS_KEPT)]:
                del self._makers[old]
            return maker

    def _merged(self, maker: Maker, kind: str, name: str, seen: tuple = ()) -> dict:
        own = maker.files.get((kind, name))
        if own is None and kind == "filament":
            own = self._maker(LIBRARY).files.get((kind, name))
        if own is None or name in seen:
            raise ValueError(f"{kind} profile {name!r} is missing or inherits from itself")
        parent = own.get("inherits")
        out = self._merged(maker, kind, parent, (*seen, name)) if parent else {}
        out.update({k: v for k, v in own.items() if k != "inherits"})
        return out

    def flatten(self, maker_key: str, kind: str, name: str) -> dict:
        """One complete profile, with our own changes (`limits.PROFILE_CHANGES`) on top."""
        with self._lock:
            out = self._merged(self._maker(maker_key), kind, name)
        out["from"] = "system"
        if kind == "filament":  # Orca crashes on one with nothing in it, such as "filament_notes": "" in its own library
            out |= {k: [""] for k, v in out.items() if v == "" and not k.startswith("compatible_")}
        out.update(limits.PROFILE_CHANGES.get((kind, name), {}))
        return out

    # --- printers ---

    def _selectable(self, maker: Maker, kind: str) -> list[dict]:
        out = []
        for (k, name), own in maker.files.items():
            if k == kind and own.get("instantiation") == "true":
                try:
                    out.append(self._merged(maker, kind, name))
                except ValueError as exc:
                    log.info("slicer: skipped a profile: %s", exc)
        return out

    def _printer(self, key: str, maker: Maker, data: dict) -> Printer:
        name = data["name"]
        outline, excluded = points(data.get("printable_area")), points(data.get("bed_exclude_area"))
        height, nozzle = number(data.get("printable_height")), number(data.get("nozzle_diameter"))
        if len(outline) < 3 or not height or not nozzle:
            raise ValueError(f"printer {name!r} does not state its size or nozzle")
        model = first(data.get("printer_model"))
        return Printer(
            id=make_id("machine", key, name),
            maker_key=key,
            maker=maker.title,
            name=name,
            model=model,
            nozzle_mm=nozzle,
            checked=start_code_is_plain(first_text(data.get("machine_start_gcode"))),
            klipper_like=first(data.get("gcode_flavor")) in ("klipper", "reprapfirmware", "reprap"),
            outline=outline,
            excluded=[excluded] if len(excluded) >= 3 else [],
            height_mm=height,
            limits=limits.limits_for(model),
        )

    def printers(self) -> dict[str, Printer]:
        with self._lock:
            if self._printers is None:
                found = {}
                for path in sorted(self.folder.glob("*.json"), key=lambda p: p.stem.lower()):
                    key = path.stem
                    if key == LIBRARY or not (self.folder / key).is_dir():
                        continue
                    try:
                        maker = self._read(key)
                    except (OSError, ValueError, AttributeError) as exc:
                        log.warning("slicer: skipped the maker %s: %s", key, exc)
                        continue
                    processes = [p for p in self._selectable(maker, "process") if (number(p.get("layer_height")) or 0) > 0]
                    for machine in self._selectable(maker, "machine"):
                        try:
                            if not any(fits(p, machine) for p in processes):
                                raise ValueError(f"printer {machine['name']!r} has no print settings")
                            printer = self._printer(key, maker, machine)
                            found[printer.id] = printer
                        except (ValueError, TypeError) as exc:
                            log.info("slicer: skipped a printer of %s: %s", key, exc)
                self._printers = found
            return self._printers

    def printer(self, given) -> Printer:
        """One of Orca's by its id, or one of the user's own, which is sent whole."""
        if isinstance(given, dict):
            return self._custom_printer(given)
        found = self.printers().get(given) if isinstance(given, str) else None
        if found is None:
            raise SlicerError("unknown_printer", "The slicer does not know this printer.", "printer")
        return found

    def _custom_printer(self, given: dict) -> Printer:
        from app.slicer import custom

        wanted = custom.read_printer(given)
        base = self.printers().get(given["base"]) if isinstance(given.get("base"), str) else None
        if base is None:
            raise SlicerError("unknown_printer", "This server does not have the printer that yours is based on. Choose another to start from.", "printer.base")
        return replace(
            base,
            id="",
            nozzle_mm=wanted.nozzle_mm,
            outline=wanted.outline,
            excluded=[custom.moved_area(area, base.outline, wanted) for area in base.excluded],
            height_mm=wanted.height_mm,
            limits=wanted.limits,
            custom=wanted,
            other_plate=not custom.same_plate(base.outline, base.height_mm, wanted),
        )

    def _base_machine(self, printer: Printer) -> dict:
        return self.flatten(printer.maker_key, "machine", printer.name)

    def machine(self, printer: Printer) -> dict:
        """The printer's own profile, with the user's changes if it is one of theirs."""
        from app.slicer import custom

        base = self._base_machine(printer)
        return custom.machine(base, printer.custom, number(base.get("nozzle_diameter")), points(base.get("printable_area")), printer.excluded) if printer.custom else base

    def process(self, printer: Printer, name: str) -> dict:
        """The same for one of its print settings."""
        from app.slicer import custom

        base = self.flatten(printer.maker_key, "process", name)
        return custom.process(base, printer.custom, number(self._base_machine(printer).get("nozzle_diameter"))) if printer.custom else base

    def filament_profile(self, printer: Printer, filament: "Filament") -> dict:
        from app.slicer import custom

        base, machine = self.flatten(filament.maker_key, "filament", filament.key), self._base_machine(printer)
        if printer.custom:
            base = custom.filament_for_nozzle(base, printer.custom, number(machine.get("nozzle_diameter")))
        return base if filament.custom is None else custom.filament(base, filament.custom, machine)

    def own_bed(self, printer: Printer, filament: "Filament") -> tuple[float, float] | None:
        """The bed temperatures the user gave a filament of their own."""
        from app.slicer import custom

        if filament.custom is None:
            return None
        return custom.own_bed(self.flatten(filament.maker_key, "filament", filament.key), filament.custom, self._base_machine(printer))

    # --- what fits a printer ---

    def _usable(self, printer: Printer, maker_key: str, kind: str) -> dict[str, dict]:
        """`{Orca's name: flattened profile}` of the selectable profiles that say they fit this printer."""
        with self._lock:
            files = self._maker(maker_key).files
            machine = self._base_machine(printer)
            out = {}
            for (k, name), own in files.items():
                if k != kind or own.get("instantiation") != "true":
                    continue
                try:
                    data = self.flatten(maker_key, kind, name)
                except ValueError as exc:
                    log.warning("slicer: skipped %s", exc)
                    continue
                if fits(data, machine):
                    out[name] = data
            return out

    def qualities(self, printer: Printer) -> tuple[list[Quality], str]:
        """The print qualities of a printer, finest first, and the id of the one to start with."""
        usable = {n: d for n, d in self._usable(printer, printer.maker_key, "process").items() if (number(d.get("layer_height")) or 0) > 0}
        if not usable:
            raise SlicerError("unknown_quality", "Orca has no print settings for this printer.", "printer")
        names = short_names(usable)
        factor = printer.custom.scale(number(self._base_machine(printer).get("nozzle_diameter"))) if printer.custom else 1
        out = []
        for name, data in usable.items():
            layer, called = number(data["layer_height"]), names[name]
            if factor != 1:  # another nozzle than the base's: thicker or thinner layers, and the name says how thick
                layer = round(layer * factor, 4)
                called = f"{layer:.2f}mm {re.sub(r'^[0-9.]+ *mm *', '', called)}".strip()
            out.append(Quality(make_id("process", printer.maker_key, name), name, called, layer))
        out.sort(key=lambda q: (q.layer_height_mm, q.name))
        # Some printers name a default that differs from the real profile by a space, or that does not exist.
        wanted = first(self._base_machine(printer).get("default_print_profile")).replace(" ", "").lower()
        exact = [q for q in out if q.key.replace(" ", "").lower() == wanted]
        best = exact[0] if exact else min(out, key=lambda q: abs(q.layer_height_mm - printer.nozzle_mm / 2))
        return out, best.id

    def quality(self, printer: Printer, quality_id) -> Quality:
        for quality in self.qualities(printer)[0]:
            if quality.id == quality_id:
                return quality
        raise SlicerError("unknown_quality", "This printer does not have that print quality.", "quality")

    def filaments(self, printer: Printer) -> list[Filament]:
        """The filaments made for a printer, then Orca's general ones, only those within the printer's limits."""
        out, taken = [], set()
        for maker_key in (printer.maker_key, LIBRARY):
            usable = self._usable(printer, maker_key, "filament")
            names = short_names(usable)
            for key, data in usable.items():
                if maker_key == LIBRARY and names[key] in taken:
                    continue  # the maker has its own version of it
                try:
                    hottest, bed = max(nozzle_temperatures(data)), max(bed_temperatures(data, {}))
                except ValueError:
                    continue  # states no temperature
                if hottest > printer.limits.max_nozzle_c or bed > printer.limits.max_bed_c:
                    continue
                usual = nozzle_temperatures(data)[0]
                out.append(
                    Filament(
                        id=make_id("filament", maker_key, key),
                        maker_key=maker_key,
                        key=key,
                        name=names[key],
                        type=first(data.get("filament_type")),
                        nozzle_low_c=number(data.get("nozzle_temperature_range_low")) or usual,
                        nozzle_high_c=number(data.get("nozzle_temperature_range_high")) or usual,
                    )
                )
            taken = set(names.values())
        return out

    def filament(self, printer: Printer, filament_id) -> Filament:
        """One of Orca's by its id, or one of the user's own, which is sent whole."""
        if isinstance(filament_id, dict):
            from app.slicer import custom

            values, base = custom.read_filament(filament_id, printer.limits), filament_id.get("base")
            if not isinstance(base, str):  # one of the user's own cannot be based on another
                raise SlicerError("unknown_filament", "The filament does not say which one it is based on.", "filament.base")
            return replace(self.filament(printer, base), id="", custom=values)
        for filament in self.filaments(printer):
            if filament.id == filament_id:
                return filament
        raise SlicerError("unknown_filament", "This printer cannot use that filament, or the slicer does not know it.", "filament")


def first_text(value) -> str:
    """Like `first`, for G-code, which has commas of its own."""
    if isinstance(value, list):
        value = value[0] if value else ""
    return str(value or "")


def short_names(profiles) -> dict[str, str]:
    """"0.20mm Standard @Creality Ender3V2Neo" as "0.20mm Standard", unless two would then read the same."""
    short = {name: name.split("@")[0].strip() or name for name in profiles}
    counts: dict[str, int] = {}
    for value in short.values():
        counts[value] = counts.get(value, 0) + 1
    return {name: value if counts[value] == 1 else name for name, value in short.items()}


def nozzle_temperatures(filament: dict) -> tuple[float, float]:
    """(usual, first layer). ValueError if the profile states none."""
    usual, start = number(filament.get("nozzle_temperature")), number(filament.get("nozzle_temperature_initial_layer"))
    usual = usual or start
    if not usual:
        raise ValueError("no nozzle temperature")
    return usual, start or usual


def bed_temperatures(filament: dict, machine: dict) -> tuple[float, float]:
    """(usual, first layer) for the plate this printer has. Orca's command line would take the "Cool Plate" numbers whatever the printer,
    which gives PETG a 60 C bed on the Ender instead of 80 C: `settings.build` names the plate."""
    keys = list(_PLATES)
    if first(machine.get("default_bed_type")) in _TEXTURED:
        keys.insert(0, "textured_plate_temp")
    for key in keys:
        usual, start = number(filament.get(key)), number(filament.get(f"{key}_initial_layer"))
        if usual or start:
            return usual or start, start or usual
    return 0.0, 0.0


PLATE_KEYS = tuple(_PLATES)
ONE_PLATE = _PLATES["hot_plate_temp"]


# --- does a profile fit a printer ---


def fits(profile: dict, machine: dict) -> bool:
    names = profile.get("compatible_printers") or []
    if isinstance(names, str):
        names = [n.strip() for n in names.split(";")]
    if any(names):
        return machine.get("name") in names
    condition = first_text(profile.get("compatible_printers_condition")).strip()
    return condition_holds(condition, machine) if condition else True


def condition_holds(condition: str, machine: dict) -> bool:
    """The few forms Orca's files use: `key=~/re/`, `key!~/re/`, `key[0]==0.4`, `!=`, and a bare flag, joined by `and`.
    Anything else counts as "does not fit"."""
    for term in re.split(r"\s+and\s+", condition):
        found = re.fullmatch(r"(\w+)(?:\[0\])?\s*(?:(=~|!~)\s*/(.*)/|(==|!=)\s*\"?([^\"]*?)\"?)?", term.strip())
        if not found:
            return False
        key, matches, pattern, equals, wanted = found.groups()
        value = machine.get(key)
        if matches:
            try:
                hit = re.search(pattern, first_text(value), re.S) is not None
            except re.error:
                return False
            ok = hit == (matches == "=~")
        elif equals:
            a, b = number(value), number(wanted)
            same = a == b if a is not None and b is not None else first(value) == wanted
            ok = same == (equals == "==")
        else:
            ok = first(value) in ("1", "true")
        if not ok:
            return False
    return True
