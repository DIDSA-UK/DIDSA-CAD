"""Finding room for several parts on one or more plates (docs/slicer-ux-scope.md sections 6 and 10).

Orca does it when it can. It has no way to keep one part where it is, always leaves 2 mm between parts, and will not fill the last few
millimetres of a plate, so our own packer below does the rest. Whoever did it, `jobs.Slicer` checks the places again before they are sent.
"""

import json
import math
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from app.slicer import engine, outline
from app.slicer.errors import SlicerError
from app.slicer.models import TRIANGLE
from app.slicer.outline import UM, Outline

ORCA_GAP_MM = 2.0  # what Orca leaves, whatever its profiles say
MOST_PLATES = 50
MOST_ON_PLATE = 50  # what one slicing job takes


@dataclass(frozen=True)
class Spot:
    plate: int
    turn: np.ndarray  # 3x3, about the upright axis
    x: int  # where the lowest corner of the turned outline goes, in micrometres
    y: int


# --- Orca ---


def _prism(corners: np.ndarray) -> bytes:
    """A flat block with this outline. Orca looks at nothing else of a part, and reads this faster."""
    p = np.vstack([np.column_stack([corners, np.full(len(corners), z)]) for z in (0.0, 1.0)])
    n = len(corners)
    ring = np.arange(n)
    after = (ring + 1) % n
    fan = np.column_stack([np.zeros(n - 2, int), ring[1:-1], ring[2:]])
    faces = np.vstack([fan[:, ::-1], fan + n, np.column_stack([ring, after, after + n]), np.column_stack([ring, after + n, ring + n])])
    data = np.zeros(len(faces), TRIANGLE)
    data["normal"] = -0.0  # see models.write_moved
    data["v"] = p[faces]
    return bytes(80) + len(faces).to_bytes(4, "little") + data.tobytes()


def with_orca(run: Callable[[list[Path], list[str]], list[engine.Laid]], folder: Path, parts: list[Outline], printer, gap_mm: float) -> list[Spot] | None:
    """Orca's own arranging, or None when it left a part out. `run` starts it on some files."""
    more = (gap_mm - ORCA_GAP_MM) / 2
    angles = np.linspace(0, 2 * math.pi, 16, endpoint=False)
    ring = np.column_stack([np.cos(angles), np.sin(angles)]) * (more / math.cos(math.pi / 16) * UM)
    files, middles = [], []
    for i, part in enumerate(parts):
        corners = outline.hull(part)
        if more > 0:
            grown = np.rint((corners[:, None] + ring[None]).reshape(-1, 2)).astype(np.int64)
            corners = outline.hull(Outline(np.hstack([grown, grown]), np.ones(len(grown), np.int64)))
        middle = (corners.min(0) + corners.max(0)) / 2
        middles.append(middle)
        files.append(folder / f"part{i}.stl")
        files[-1].write_bytes(_prism((corners - middle) / UM))
    laid = run(files, ["--arrange", "1"])
    plates = max((spot.plate for spot in laid if spot.plate is not None), default=-1) + 1
    if not plates or any(spot.plate is None for spot in laid):
        return None
    if max(sum(spot.plate == number for spot in laid) for number in range(plates)) > MOST_ON_PLATE:
        return None
    edge = np.array(printer.outline, float)
    size = edge.max(0) - edge.min(0)
    columns = math.ceil(math.sqrt(plates))
    spots = []
    for part, middle, spot in zip(parts, middles, laid):
        turn = spot.matrix[:, :3]
        if not np.allclose(turn[2], [0, 0, 1], atol=1e-6) or not np.allclose(turn @ turn.T, np.eye(3), atol=1e-6):
            return None
        # Orca draws the plates in rows, a fifth of a plate apart.
        plate_at = np.array([spot.plate % columns, -(spot.plate // columns)]) * size * 1.2
        points = (part.sides.reshape(-1, 2) - middle) @ turn[:2, :2].T
        x, y = np.rint(points.min(0) + (spot.matrix[:2, 3] - plate_at) * UM).astype(int)
        spots.append(Spot(spot.plate, turn, int(x), int(y)))
    return spots


# --- our own ---


class _Plate:
    """The squares of the plate that are taken, and where a part's squares would hit none of them."""

    def __init__(self, blocked: np.ndarray, parts: int = 0):
        self.taken = blocked.copy()
        self.parts = parts
        self._seen: np.ndarray | None = None
        self.full_for: set = set()  # shapes that no longer fit; a plate only gets fuller

    def add(self, squares: np.ndarray, row: int, column: int) -> None:
        """`squares` may stick out beyond the plate."""
        rows, columns = self.taken.shape
        r0, c0 = max(row, 0), max(column, 0)
        r1, c1 = min(row + squares.shape[0], rows), min(column + squares.shape[1], columns)
        if r1 > r0 and c1 > c0:
            self.taken[r0:r1, c0:c1] |= squares[r0 - row : r1 - row, c0 - column : c1 - column]
        self.parts += 1
        self._seen = None

    def free(self, squares: np.ndarray, seen: np.ndarray) -> np.ndarray:
        """For every place of the part's first square, whether nothing is in the way."""
        if self._seen is None:
            self._seen = np.fft.rfft2(self.taken)
        hits = np.fft.irfft2(self._seen * np.conj(seen), self.taken.shape)
        return hits[: self.taken.shape[0] - squares.shape[0] + 1, : self.taken.shape[1] - squares.shape[1] + 1] < 0.5


def _grown(squares: np.ndarray, gap: float) -> tuple[np.ndarray, int]:
    """The squares nearer than `gap` squares to one of these, on a grid that starts so many squares earlier."""
    reach = math.ceil(gap)
    if not reach:
        return squares, 0
    away = np.maximum(np.abs(np.arange(-reach, reach + 1)) - 1, 0)
    near = np.hypot(away[:, None], away[None]) < gap - 1e-6
    size = (squares.shape[0] + 2 * reach, squares.shape[1] + 2 * reach)
    return np.fft.irfft2(np.fft.rfft2(squares, size) * np.fft.rfft2(near, size), size) > 0.5, reach


def _other_turns(part: Outline, size: np.ndarray) -> list[float]:
    """For a part that fits neither as it is nor a quarter turned: the turn that leaves the most room on a plate of this size, and for plates that
    are not plain rectangles every 15 degrees from where its smallest box is upright. So a long part can go from corner to corner however it lay."""
    corners = outline.hull(part).astype(float)
    sides = np.roll(corners, -1, axis=0) - corners
    angles = -np.degrees(np.arctan2(sides[:, 1], sides[:, 0]))

    def box(angle: float) -> np.ndarray:
        return np.ptp(corners @ outline.turn_matrix(angle)[:2, :2].T, axis=0)

    upright = float(min(angles, key=lambda a: float(np.prod(box(a)))))
    return [min(np.arange(0, 180, 0.5).tolist(), key=lambda a: float((box(a) / size).max())), *(upright + step for step in range(0, 180, 15))]


@dataclass(eq=False)
class _Shape:
    """One part, turned one way."""

    turn: float
    squares: np.ndarray
    grown: np.ndarray
    reach: int
    seen: np.ndarray


def pack(
    parts: list[Outline], names: list, kept: list[Outline], printer, gap_mm: float, tick: Callable[[], None], fields: list[str]
) -> list[Spot]:
    """Puts the largest part first, each in the free place nearest the middle, on the first plate with room. If that takes more than one plate
    it tries again from the front left corner, which fills a plate better. Parts with the same name have the same outline."""
    edge = outline.of_polygon(printer.outline)
    low, size = edge.low, edge.high - edge.low
    cell = 500 if size.max() <= 260 * UM else 1000 if size.max() <= 600 * UM else 2000
    grid = tuple(int(n) for n in -(-size[::-1] // cell))
    empty = ~outline.middles(edge.shifted(*-low), cell, grid) | outline.touched(edge.shifted(*-low), cell, grid)
    for area in printer.excluded:
        empty |= outline.covered(outline.of_polygon(area).shifted(*-low), cell, grid)
    gap = gap_mm * UM / cell

    first = _Plate(empty)
    for part in kept:
        at = part.low - low
        square = at // cell  # it may stand anywhere, so its own corner need not be a square's
        extent = tuple(int(n) for n in ((part.high - low) // cell - square + 1)[::-1])
        squares, reach = _grown(outline.covered(part.shifted(*(-low - square * cell)), cell, extent), gap)
        first.add(squares, int(square[1]) - reach, int(square[0]) - reach)

    shapes: dict = {}

    def shape(i: int, turn: float) -> _Shape | None:
        """None when it is larger than the plate."""
        key = (names[i], turn)
        if key not in shapes:
            tick()
            part = parts[i].turned(turn)
            extent = tuple(int(n) for n in -(-(part.high - part.low)[::-1] // cell))
            shapes[key] = None
            if min(extent) > 0 and extent[0] <= grid[0] and extent[1] <= grid[1]:
                squares = outline.covered(part.shifted(*-part.low), cell, extent)
                shapes[key] = _Shape(turn, squares, *_grown(squares, gap), np.fft.rfft2(squares, grid))
        return shapes[key]

    order = sorted(range(len(parts)), key=lambda i: -float(np.prod((parts[i].high - parts[i].low).astype(float))))

    def attempt(from_corner: bool) -> list[Spot]:
        plates, spots = [_Plate(first.taken, len(kept))], {}

        def place(i: int, number: int) -> bool:
            plate = plates[number]
            if plate.parts >= MOST_ON_PLATE:
                return False
            for otherwise in (False, True) if not plate.parts else (False,):
                best = None
                for turn in _other_turns(parts[i], size) if otherwise else (0.0, 90.0):
                    s = shape(i, turn)
                    if s is None or (names[i], turn) in plate.full_for:
                        continue
                    tick()
                    rows, columns = np.nonzero(plate.free(s.squares, s.seen))
                    if not len(rows):
                        plate.full_for.add((names[i], turn))
                        continue
                    if from_corner:
                        score = (rows + s.squares.shape[0]) * float(grid[1] * 2) + columns
                    else:
                        score = np.hypot(rows + (s.squares.shape[0] - grid[0]) / 2, columns + (s.squares.shape[1] - grid[1]) / 2)
                    n = int(score.argmin())
                    if best is None or score[n] < best[0]:
                        best = (score[n], s, int(rows[n]), int(columns[n]))
                if best:
                    _, s, row, column = best
                    plate.add(s.grown, row - s.reach, column - s.reach)
                    spots[i] = Spot(number, outline.turn_matrix(s.turn), int(low[0]) + column * cell, int(low[1]) + row * cell)
                    return True
            return False

        for i in order:
            if any(place(i, number) for number in range(len(plates))):
                continue
            if len(plates) >= MOST_PLATES:
                raise SlicerError("too_large", f"These parts need more than {MOST_PLATES} plates.", "items")
            plates.append(_Plate(empty))
            if not place(i, len(plates) - 1):
                raise SlicerError("off_plate", "This part is too big for the plate, whichever way it is turned.", fields[i])
        return [spots[i] for i in range(len(parts))]

    middle = attempt(False)
    if all(spot.plate == 0 for spot in middle):
        return middle
    corner = attempt(True)
    return corner if max(s.plate for s in corner) < max(s.plate for s in middle) else middle
