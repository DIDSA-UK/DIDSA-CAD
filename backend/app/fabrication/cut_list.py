"""What to saw and what to buy (docs/fabrications-worker-briefs.md, brief L): from the finished pieces of a Part to the items of its cut list,
the bars to buy for them, and the file a spreadsheet reads. Nothing here knows of a Part; `app.document.cut_list` collects the pieces.

**Items.** Pieces are one item when their section, material and `shape_key` are the same. Numbered by section, then the longest first, the
same every time for the same pieces.

**Bars.** For each section and material, best fit with the longest piece first, over every stock length given for that section. A bar gives
`stock - 2 * trim` (each end is cut clean) and each piece but the last one on it costs a saw width."""

from __future__ import annotations

import csv
import io
import math
import re
from dataclasses import dataclass
from typing import TYPE_CHECKING, Mapping, Sequence

from app.fabrication.build import End
from app.fabrication.state import Section

if TYPE_CHECKING:
    from app.document.models import MaterialAssignment

_TOLERANCE = 0.01  # mm: lengths come from the kernel


@dataclass(frozen=True)
class CutPiece:
    """One piece to saw. `shape_key`: that of the finished piece, of a mirrored copy the key of the mirror image. `handed`: its mirror image
    is another piece."""

    section: Section
    material: MaterialAssignment | None
    shape_key: str
    length: float
    volume: float
    ends: tuple[End, End]
    body_ids: tuple[str, ...] = ()
    handed: bool = False
    mirrored: bool = False


@dataclass(frozen=True)
class Item:
    item: int
    quantity: int
    section: Section
    material: MaterialAssignment | None
    length: float
    ends: tuple[End, End]
    mass_each: float | None  # kg
    body_ids: tuple[str, ...]
    handed: bool

    @property
    def mass_total(self) -> float | None:
        return None if self.mass_each is None else self.mass_each * self.quantity


def _natural(text: str) -> tuple:
    """So that 40 comes before 100."""
    return tuple((0, float(part), "") if part[:1].isdigit() else (1, 0.0, part) for part in re.split(r"(\d+(?:\.\d+)?)", text) if part)


def _section_key(section: Section) -> tuple:
    dims = tuple(sorted(section.dims.items()))
    return _natural(section.name), section.name, section.standard or "", section.shape, dims, repr(section.outline)


def _material_key(material: MaterialAssignment | None) -> tuple:
    return ("", "", 0.0) if material is None else (material.name, material.material_id, material.density_g_cm3)


def itemised(pieces: Sequence[CutPiece]) -> tuple[list[Item], list[int]]:
    """The items, and the number of each piece's one."""
    groups: dict[tuple, list[int]] = {}
    for place, piece in enumerate(pieces):
        key = _section_key(piece.section), _material_key(piece.material), piece.shape_key
        groups.setdefault(key, []).append(place)
    first = {key: pieces[next((i for i in places if not pieces[i].mirrored), places[0])] for key, places in groups.items()}
    order = sorted(groups, key=lambda key: (key[0], key[1], -round(first[key].length, 1), key[2]))
    items, numbers = [], [0] * len(pieces)
    for number, key in enumerate(order, 1):
        places, one = groups[key], first[key]
        for place in places:
            numbers[place] = number
        items.append(
            Item(
                number,
                len(places),
                one.section,
                one.material,
                one.length,
                (_seen_in_a_mirror(one.ends[0]), _seen_in_a_mirror(one.ends[1])) if one.mirrored else one.ends,
                None if one.material is None else one.volume * one.material.density_g_cm3 * 1e-6,
                tuple(body_id for place in places for body_id in pieces[place].body_ids),
                one.handed,
            )
        )
    return items, numbers


def _seen_in_a_mirror(end: End) -> End:
    """The same cut of the mirror image, whose section has its x turned over."""
    return End(end.angle_deg, 0.0 if end.angle_deg == 0 else (180.0 - end.plane_deg) % 360 + 0.0, end.cut)


# --- Bars ------------------------------------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Bar:
    """`quantity` bars of `stock` that are all sawn like this. `pieces`: (item, length). `offcut`: what is left of each."""

    section: Section
    material: MaterialAssignment | None
    stock: float
    quantity: int
    pieces: tuple[tuple[int, float], ...]
    offcut: float


@dataclass(frozen=True)
class Buying:
    """`too_long`: the items that no bar can give. `least_bars`: fewer bars than this cannot do, however they are sawn."""

    bars: list[Bar]
    too_long: list[Item]
    least_bars: int


def bars_for(items: Sequence[Item], stock: float, by_section: Mapping[str, Sequence[float]], kerf: float, trim: float) -> Buying:
    groups: dict[tuple, list[Item]] = {}
    for item in items:  # they are in order: by section, then material, then the longest first
        groups.setdefault((_section_key(item.section), _material_key(item.material)), []).append(item)
    bars, too_long, least = [], [], 0
    for of_group in groups.values():
        section, material = of_group[0].section, of_group[0].material
        lengths = sorted(set(by_section.get(section.name) or (stock,)))
        most = lengths[-1] - 2 * trim
        fit = [item for item in of_group if item.length <= most + _TOLERANCE]
        too_long += [item for item in of_group if item not in fit]
        pieces = [(item.item, item.length) for item in fit for _ in range(item.quantity)]
        if not pieces:
            continue
        least += _least_bars([length for _, length in pieces], most, kerf)
        packed = min(
            (_packed(pieces, lengths, opening, kerf, trim) for opening in lengths),
            key=lambda made: (sum(length for length, _ in made), len(made)),
        )
        alike: dict[tuple, int] = {}
        for bar in packed:
            alike[bar] = alike.get(bar, 0) + 1
        for (length, on_it), quantity in sorted(alike.items(), key=lambda one: (-one[0][0], one[0][1])):
            offcut = max(0.0, length - 2 * trim - sum(piece for _, piece in on_it) - kerf * len(on_it))
            bars.append(Bar(section, material, length, quantity, on_it, offcut))
    return Buying(bars, too_long, least)


def _packed(pieces: list[tuple[int, float]], lengths: list[float], opening: float, kerf: float, trim: float) -> list[tuple[float, tuple]]:
    """Each bar (its stock length, its pieces), longest piece first into the bar it fills best. A new bar is one of `opening`, or of the
    longest if the piece needs that; at the end each bar is the shortest that holds what is on it."""
    # A piece takes its length and a saw width, and a bar gives one saw width more than it is long: none is needed behind the last piece.
    room = lambda length: length - 2 * trim + kerf
    left: list[float] = []
    opened: list[float] = []
    on: list[list[tuple[int, float]]] = []
    for item, length in sorted(pieces, key=lambda piece: (-piece[1], piece[0])):
        need = length + kerf
        fits = [i for i, space in enumerate(left) if need <= space + _TOLERANCE]
        if fits:
            i = min(fits, key=left.__getitem__)
        else:
            stock = opening if need <= room(opening) + _TOLERANCE else lengths[-1]
            i = len(left)
            left.append(room(stock))
            opened.append(stock)
            on.append([])
        left[i] -= need
        on[i].append((item, length))
    made = []
    for space, stock, pieces_on in zip(left, opened, on):
        used = room(stock) - space
        made.append((next(length for length in lengths if used <= room(length) + _TOLERANCE), tuple(pieces_on)))
    return made


def _least_bars(lengths: list[float], most: float, kerf: float) -> int:
    """By all that is to be sawn, and by the pieces of which no two share even the longest bar."""
    room = most + kerf
    by_length = math.ceil((sum(length + kerf for length in lengths) - _TOLERANCE) / room)
    alone = sum(length + kerf > room / 2 + _TOLERANCE for length in lengths)
    return max(by_length, alone, 1)


# --- The file ----------------------------------------------------------------------------------------------------------------------------------


def _text(value: str | None) -> str:
    """A spreadsheet runs what starts like this as a formula."""
    value = value or ""
    return "'" + value if value.startswith(("=", "+", "-", "@", "\t", "\r")) else value


def _mm(value: float) -> str:
    return f"{value:.1f}"


def _kg(value: float | None) -> str:
    return "" if value is None else f"{value:.3f}"


def csv_file(items: Sequence[Item], buying: Buying, not_counted: int) -> bytes:
    """Commas, quotes where needed, UTF-8 with a mark so that Excel reads it."""
    out = io.StringIO()
    rows = csv.writer(out, lineterminator="\r\n")
    rows.writerow(
        ["Item", "Quantity", "Section", "Standard", "Material", "Length mm"]
        + ["End 1", "End 1 angle deg", "End 1 lean deg", "End 2", "End 2 angle deg", "End 2 lean deg"]
        + ["Mass each kg", "Mass total kg", "Handed"]
    )
    name = lambda material: None if material is None else material.name
    for item in items:
        ends = [cell for end in item.ends for cell in (end.cut, _mm(end.angle_deg), _mm(end.plane_deg))]
        rows.writerow(
            [item.item, item.quantity, _text(item.section.name), _text(item.section.standard), _text(name(item.material)), _mm(item.length)]
            + ends
            + [_kg(item.mass_each), _kg(item.mass_total), "yes" if item.handed else ""]
        )
    rows.writerow([])
    rows.writerow(["Bars to buy"])
    rows.writerow(["Section", "Standard", "Material", "Stock mm", "Quantity", "Offcut mm", "Pieces (item: length mm)"])
    for bar in buying.bars:
        pieces = "; ".join(f"{item}: {_mm(length)}" for item, length in bar.pieces)
        rows.writerow(
            [_text(bar.section.name), _text(bar.section.standard), _text(name(bar.material)), _mm(bar.stock), bar.quantity, _mm(bar.offcut), pieces]
        )
    if buying.too_long:
        rows.writerow([])
        rows.writerow(["Longer than any bar"])
        rows.writerow(["Item", "Quantity", "Section", "Length mm"])
        for item in buying.too_long:
            rows.writerow([item.item, item.quantity, _text(item.section.name), _mm(item.length)])
    if not_counted:
        rows.writerow([])
        rows.writerow(["Copies not counted (joined with something else)", not_counted])
    return out.getvalue().encode("utf-8-sig")
