"""Lays out the text of a sketch Text: which letter goes where, and the outlines of each. No OCCT here (`app.sketch.text_geometry` makes
Faces of these outlines) and no sketch: everything is in millimetres round the Text's anchor, before its rotation.

HarfBuzz (`uharfbuzz`) reads the font files: it chooses the glyphs, spaces and kerns them, and draws their outlines."""

import math
import unicodedata
from dataclasses import dataclass
from functools import lru_cache
from itertools import groupby
from pathlib import Path
from typing import TYPE_CHECKING

import uharfbuzz as hb

from app.sketch.text_fonts import FONT_ALLOWLIST, SYMBOL_FONT_FILE

if TYPE_CHECKING:
    from app.sketch.text_path import TextPath

_FONTS_DIR = Path(__file__).parent / "fonts"

Point2 = tuple[float, float]
# A line (2 points), or a Bézier curve of degree 2 or 3 (3 or 4 points), from its first point to its last.
Segment = tuple[Point2, ...]
# A closed outline: each segment starts where the one before it ends, and the last ends where the first starts.
Outline = tuple[Segment, ...]

# Ligatures join letters into one glyph, which letter spacing could not then part.
_FEATURES = {"kern": True, "liga": False, "clig": False}

# The same drawing under two codes. Fonts often have only one of the two, and keyboards type the other.
_LOOKALIKES = {"\u03a9": "\u2126", "\u2126": "\u03a9", "\u03bc": "\u00b5", "\u00b5": "\u03bc", "\u0394": "\u2206", "\u2206": "\u0394"}

# Capitals this high, in millimetres. Much smaller, and the shortest lines of a letter are points to OCCT. Wide enough that no real text, and
# no drag of one, meets them.
MIN_SIZE, MAX_SIZE = 0.001, 100_000.0

_ALIGN = {"left": 0.0, "center": 0.5, "right": 1.0}


@dataclass(frozen=True)
class TextStyle:
    """Everything that shapes a Text, and nothing that places it (`TextEntity.style`). What each field means, and its limits:
    `app.sketch.schemas.TextCreate`.

    `path`: the curve the text follows, seen from its anchor (`app.sketch.text_path.placed_text` fills it in). It is here as it is now, not
    as the ids of its curves, because everything made of a text is cached by its style."""

    content: str
    font: str
    size: float
    bold: bool = False
    italic: bool = False
    align: str = "left"
    vertical_align: str = "baseline"
    letter_spacing: float = 0.0
    line_spacing: float = 1.0
    mirrored: bool = False
    path: "TextPath | None" = None
    path_spread: bool = False


@dataclass(frozen=True)
class TextLayout:
    """`letters`: the outlines of each glyph that draws something, letters in reading order. An outline inside another is a hole in it if the
    two run opposite ways round.

    `box`: bottom left, bottom right, top right, top left as the text reads, from the last line's baseline to the top of the first line's
    capitals, and as wide as the longest line. None for a text that follows a path.

    `missing`: the characters neither the font nor the symbol font has, each once. They are left out."""

    letters: tuple[tuple[Outline, ...], ...]
    box: tuple[Point2, Point2, Point2, Point2] | None
    missing: tuple[str, ...]


@dataclass(frozen=True)
class _Font:
    file: str
    font: hb.Font
    characters: frozenset[int]
    capital_height: float  # these two in the font's own units
    line_height: float


@lru_cache(maxsize=None)  # as many as there are bundled files
def _open_font(file: str) -> _Font:
    face = hb.Face(hb.Blob.from_file_path(str(_FONTS_DIR / file)))
    font = hb.Font(face)
    extents = font.get_font_extents("ltr")
    return _Font(
        file=file,
        font=font,
        characters=frozenset(face.unicodes),
        capital_height=font.get_metric_position(hb.OTMetricsTag.CAP_HEIGHT),
        line_height=extents.ascender - extents.descender + extents.line_gap,
    )


class _OutlinePen:
    """Collects what HarfBuzz draws. Makes a curve that is straight a line, and closes up lines shorter than `shortest`: they are slips of the
    font's designer, and one of them (Arvo Bold Italic's "n") doubles back across its neighbour, which OCCT cannot cut or raise."""

    def __init__(self, shortest: float) -> None:
        self.outlines: list[Outline] = []
        self._shortest = shortest
        self._segments: list[Segment] = []
        self._start: Point2 = (0.0, 0.0)
        self._at: Point2 = (0.0, 0.0)

    def _add(self, *points: Point2) -> None:
        segment = (self._at, *points)
        if len(segment) > 2 and _is_straight(segment):
            segment = (segment[0], segment[-1])
        if len(segment) == 2 and math.dist(*segment) < self._shortest:
            return  # the next one starts where this one did
        self._segments.append(segment)
        self._at = points[-1]

    def moveTo(self, point: Point2) -> None:  # noqa: N802 - the names HarfBuzz calls
        self._start = self._at = point

    def lineTo(self, point: Point2) -> None:  # noqa: N802
        self._add(point)

    def qCurveTo(self, control: Point2, point: Point2) -> None:  # noqa: N802
        self._add(control, point)

    def curveTo(self, control1: Point2, control2: Point2, point: Point2) -> None:  # noqa: N802
        self._add(control1, control2, point)

    def closePath(self) -> None:  # noqa: N802
        self._add(self._start)
        if self._segments:
            self._segments[-1] = (*self._segments[-1][:-1], self._start)  # where a last, very short line was left out
            self.outlines.append(tuple(self._segments))
        self._segments = []


def _is_straight(segment: Segment) -> bool:
    """Whether a curve is the straight line between its ends: its control points are on that line, and not past an end of it."""
    (x0, y0), (x1, y1) = segment[0], segment[-1]
    dx, dy = x1 - x0, y1 - y0
    return all(dx * (y - y0) == dy * (x - x0) and 0 <= dx * (x - x0) + dy * (y - y0) <= dx * dx + dy * dy for x, y in segment[1:-1])


@lru_cache(maxsize=4096)
def _glyph_outlines(file: str, glyph: int) -> tuple[Outline, ...]:
    """In the font's own units, round the glyph's origin."""
    font = _open_font(file).font
    pen = _OutlinePen(shortest=font.face.upem / 2000)
    font.draw_glyph_with_pen(glyph, pen)
    return tuple(pen.outlines)


def _draws_nothing(character: str) -> bool:
    """Spaces and marks such as the zero-width joiner. HarfBuzz deals with these in any font, so none is ever missing."""
    return unicodedata.category(character) in ("Zs", "Cf") or "\ufe00" <= character <= "\ufe0f"


def _directions(line: str) -> tuple[list[bool], bool]:
    """Whether each character of `line` reads right to left, and whether the line as a whole does, which its first letter decides. The parts of
    the Unicode rules (UAX 9) that a label needs: numbers read left to right, with the signs beside them, and what has no direction of its own
    takes that of the letters on both sides of it, or else the line's."""
    kinds = [unicodedata.bidirectional(character) for character in line]
    whole = next((kind != "L" for kind in kinds if kind in ("L", "R", "AL")), False)
    ways: list[bool | None] = []
    for i, kind in enumerate(kinds):
        if kind == "NSM" and ways:  # an accent goes with its letter
            ways.append(ways[-1])
        elif kind in ("L", "EN", "AN") or (kind == "ET" and "EN" in kinds[max(i - 1, 0) : i + 2]):
            ways.append(False)
        else:
            ways.append(True if kind in ("R", "AL") else None)
    settled: list[bool] = []
    for i, way in enumerate(ways):
        if way is None:
            before = settled[-1] if settled else whole
            after = next((later for later in ways[i:] if later is not None), whole)
            way = before if before == after else whole
        settled.append(way)
    return settled, whole


@dataclass(frozen=True)
class _Run:
    """A stretch of a line in one font and one direction."""

    font: _Font
    right_to_left: bool
    text: str


def _runs(line: str, font: _Font, symbols: _Font, missing: dict[str, None]) -> list[_Run]:
    """`line` cut into runs, from left to right as they are set. A character neither font has goes to `missing` instead."""
    runs: list[_Run] = []
    directions, whole = _directions(line)
    for character, right_to_left in zip(line, directions):
        drawn, chosen = character, None
        for candidate in (character, _LOOKALIKES.get(character)):
            found = candidate and next((f for f in (font, symbols) if ord(candidate) in f.characters), None)
            if found:
                drawn, chosen = candidate, found
                break
        if chosen is None:
            if not _draws_nothing(character):
                missing[character] = None
                continue
            chosen = runs[-1].font if runs else font
        if runs and (runs[-1].font, runs[-1].right_to_left) == (chosen, right_to_left):
            runs[-1] = _Run(chosen, right_to_left, runs[-1].text + drawn)
        else:
            runs.append(_Run(chosen, right_to_left, drawn))

    stretches = [list(same) for _, same in groupby(runs, key=lambda run: run.right_to_left)]
    if whole:
        stretches.reverse()
    return [run for stretch in stretches for run in (reversed(stretch) if stretch[0].right_to_left else stretch)]


@dataclass(frozen=True)
class _PlacedGlyph:
    """`letter`: which of its line's letters it is part of. An accent can be a glyph of its own."""

    file: str
    glyph: int
    scale: float
    x: float
    y: float
    letter: int


@dataclass(frozen=True)
class _Line:
    """A line of text with its first letter at 0. `left` and `right` are the ends of its letters' widths: 0 and their sum, but letters set
    closer than they are wide can pass each other. `letters`: where each one's width starts and ends, spaces included."""

    glyphs: tuple[_PlacedGlyph, ...]
    left: float
    right: float
    letters: tuple[tuple[float, float], ...]


def _lay_out_line(runs: list[_Run], style: TextStyle) -> _Line:
    gap = style.letter_spacing / 100 * style.size
    glyphs: list[_PlacedGlyph] = []
    letters: list[tuple[float, float]] = []
    x = left = right = 0.0
    first = True
    for run in runs:
        font = run.font
        scale = style.size / font.capital_height
        buffer = hb.Buffer()
        buffer.add_str(run.text)
        buffer.guess_segment_properties()
        buffer.direction = "rtl" if run.right_to_left else "ltr"
        hb.shape(font.font, buffer, _FEATURES)
        cluster = None
        for info, position in zip(buffer.glyph_infos, buffer.glyph_positions):
            if info.cluster != cluster:  # a new letter, not an accent on the last one
                if not first:
                    x += gap
                first, cluster = False, info.cluster
                letters.append((x, x))
            glyphs.append(
                _PlacedGlyph(font.file, info.codepoint, scale, x + position.x_offset * scale, position.y_offset * scale, len(letters) - 1)
            )
            left = min(left, x)
            x += position.x_advance * scale
            right = max(right, x)
            letters[-1] = (letters[-1][0], x)
    return _Line(tuple(glyphs), left, right, tuple(letters))


def _places_along(line: _Line, style: TextStyle) -> list[tuple[float, float, float]]:
    """For each letter of `line` the place on `style.path` that the middle of its width goes to, and which way the path runs there. The text
    is where the path is nearest to the anchor, and `align` says which end of it is there."""
    path, along = style.path, _ALIGN[style.align]
    at = path.nearest(0.0, 0.0)
    if not style.path_spread:
        start = at - line.left - along * (line.right - line.left)
        return [path.at(start + (left + right) / 2) for left, right in line.letters]
    # The room the letters leave, shared out between them: round a closed path also between the last and the first.
    widths = [right - left for left, right in line.letters]
    gaps = len(widths) if path.closed else len(widths) - 1
    gap = (path.length - sum(widths)) / gaps if gaps else 0.0
    if path.closed:
        start = at - along * (path.length - gap)
    else:
        start = 0.0 if gaps else (path.length - sum(widths)) / 2
    places = []
    for width in widths:
        places.append(path.at(start + width / 2))
        start += width + gap
    return places


def _font_file(style: TextStyle) -> str:
    family = FONT_ALLOWLIST.get(style.font)
    if family is None:
        raise ValueError(f"Unknown font: {style.font!r}")
    file = family.file(style.bold, style.italic)
    if file is None:
        cut = " ".join(name for name, wanted in (("bold", style.bold), ("italic", style.italic)) if wanted)
        raise ValueError(f"{style.font} has no {cut}")
    return file


@lru_cache(maxsize=64)
def lay_out(style: TextStyle) -> TextLayout:
    """Where every letter of `style` goes. Raises ValueError for a font, or a cut of one, that is not bundled, and for a size that is none."""
    font, symbols = _open_font(_font_file(style)), _open_font(SYMBOL_FONT_FILE)
    if not (style.size > 0 and math.isfinite(style.size)):
        raise ValueError("Text size must be positive")
    if style.align not in _ALIGN:
        raise ValueError(f"Unknown alignment: {style.align!r}")

    missing: dict[str, None] = {}
    # An accent typed as a character of its own becomes part of its letter, which fonts are more likely to have.
    content = unicodedata.normalize("NFC", style.content)
    lines = [_lay_out_line(_runs(line, font, symbols, missing), style) for line in content.split("\n")]

    # Down from the first line's baseline to the anchor's height, then everything is moved by it.
    line_height = font.line_height * style.size / font.capital_height * style.line_spacing
    last_baseline = -(len(lines) - 1) * line_height
    anchors = {"baseline": 0.0, "top": style.size, "middle": (style.size + last_baseline) / 2, "bottom": last_baseline}
    if style.vertical_align not in anchors:
        raise ValueError(f"Unknown vertical alignment: {style.vertical_align!r}")
    anchor_y = anchors[style.vertical_align]

    along, flip = _ALIGN[style.align], -1.0 if style.mirrored else 1.0
    letters: list[tuple[Outline, ...]] = []
    for index, line in enumerate(lines):
        shift_x = -line.left - along * (line.right - line.left)
        shift_y = -index * line_height - anchor_y
        places = _places_along(line, style) if style.path else None
        for placed in line.glyphs:
            glyph = _glyph_outlines(placed.file, placed.glyph)
            if places:
                left, right = line.letters[placed.letter]
                at = places[placed.letter]
                outlines = tuple(_place_at(o, placed.scale, placed.x - (left + right) / 2, placed.y + shift_y, at) for o in glyph)
            else:
                outlines = tuple(_place(o, placed.scale, placed.x + shift_x, placed.y + shift_y, flip) for o in glyph)
            if outlines:
                letters.append(outlines)

    if style.path:
        return TextLayout(tuple(letters), None, tuple(missing))
    width = max(line.right - line.left for line in lines)
    x0, x1 = flip * -along * width, flip * (1 - along) * width
    y0, y1 = last_baseline - anchor_y, style.size - anchor_y
    return TextLayout(tuple(letters), ((x0, y0), (x1, y0), (x1, y1), (x0, y1)), tuple(missing))


def _place(outline: Outline, scale: float, dx: float, dy: float, flip: float) -> Outline:
    return tuple(tuple((flip * (x * scale + dx), y * scale + dy) for x, y in segment) for segment in outline)


def _place_at(outline: Outline, scale: float, dx: float, dy: float, place: tuple[float, float, float]) -> Outline:
    """As `_place`, then turned to stand on a path at `place`."""
    x0, y0, direction = place
    cos, sin = math.cos(direction), math.sin(direction)
    return tuple(
        tuple((x0 + u * cos - v * sin, y0 + u * sin + v * cos) for u, v in segment) for segment in _place(outline, scale, dx, dy, 1.0)
    )
