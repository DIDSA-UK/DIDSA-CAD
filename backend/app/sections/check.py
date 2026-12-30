"""Is this a size that can exist: every dimension of its shape is there, the wall fits and the radii fit. Millimetres. `dims` are those of
"A section" in docs/fabrications-worker-briefs.md. Section axes: `b` across, `h` up.

`slope` is rise over run on the inside face of a flange, as in docs/fabrications-trials/frame_trial.py; `tf` is then measured half way along the
flange (a quarter of `b` from the edge of a beam, half of `b` from the edge of a channel)."""

import math
from typing import Mapping

from fastapi import HTTPException

_RADII = {"ro", "ri", "r", "r1", "r2"}
_MAY_BE_ZERO = _RADII | {"slope"}

SHAPE_DIMS: dict[str, tuple[str, ...]] = {
    "tube_rect": ("h", "b", "t", "ro", "ri"),
    "tube_round": ("d", "t"),
    "angle": ("h", "b", "t", "r1", "r2"),
    "channel": ("h", "b", "tw", "tf", "r1", "r2", "slope"),
    "beam": ("h", "b", "tw", "tf", "r", "slope"),
    "tee": ("h", "b", "tw", "tf", "r"),
    "bar_round": ("d",),
    "bar_rect": ("h", "b"),
}

_LARGEST = 1e6  # mm
# mm: a length that may not be nothing, what a wall must leave of a hole or a flange of a web, and the least radius worth drawing. Far below any
# section; the outline code cannot work with less than a thousandth of it.
_SMALLEST = 0.01
# Room for rounding where two lengths may be exactly equal (a toe radius as large as its leg is thick).
_TOL = 1e-9


def section_error(reason: str) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": "invalid_section", "reason": reason})


def check_dims(shape: str, dims: Mapping[str, object]) -> dict[str, float]:
    """The dimensions as numbers, or 422 `invalid_section` saying what does not fit."""
    names = SHAPE_DIMS.get(shape)
    if names is None:
        raise section_error(f"There is no typed size for the shape '{shape}'.")
    missing = [name for name in names if name not in dims]
    extra = [name for name in dims if name not in names]
    if missing or extra:
        raise section_error(f"A '{shape}' takes {', '.join(names)}.")
    values: dict[str, float] = {}
    for name in names:
        value = dims[name]
        # Comparing, not `math.isfinite`: that raises on a JSON integer too big for a float. A NaN fails the comparison.
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not abs(value) <= _LARGEST:
            too_big = isinstance(value, (int, float)) and value > _LARGEST
            raise section_error(f"{name} must be {_LARGEST:.0f} or less." if too_big else f"{name} is not a usable number.")
        if value < 0 or (value < _SMALLEST and name not in _MAY_BE_ZERO):
            raise section_error(f"{name} must be {'zero or more' if name in _MAY_BE_ZERO else f'{_SMALLEST} or more'}.")
        values[name] = 0.0 if name in _RADII and value < _SMALLEST else float(value)
    check = _CHECKS.get(shape)
    if check is not None:
        check(**values)
    return values


def _room(length: float) -> bool:
    """Is this much left to draw?"""
    return length >= _SMALLEST - _TOL


def _need(condition: bool, reason: str) -> None:
    if not condition:
        raise section_error(reason)


def _tube_rect(h: float, b: float, t: float, ro: float, ri: float) -> None:
    _need(_room(min(h, b) - 2 * t), "The wall is too thick to leave a hole.")
    _need(ro <= min(h, b) / 2 + _TOL, "The outside corner radius is more than half the smaller side.")
    _need(ri <= (min(h, b) - 2 * t) / 2 + _TOL, "The inside corner radius is more than half the smaller side of the hole.")
    # On the corner's diagonal the outer arc is (sqrt 2 - 1) ro from the corner and the inner one sqrt 2 t + (sqrt 2 - 1) ri.
    _need(_room(math.sqrt(2) * t - (math.sqrt(2) - 1) * (ro - ri)), "The outside corner radius cuts through the wall at the corners.")


def _tube_round(d: float, t: float) -> None:
    _need(_room(d - 2 * t), "The wall is too thick to leave a hole.")


def _angle(h: float, b: float, t: float, r1: float, r2: float) -> None:
    _need(_room(min(h, b) - t), "The legs are thicker than they are long.")
    _need(r2 <= t + _TOL, "The toe radius is more than the leg is thick.")
    _need(r1 + r2 <= min(h, b) - t + _TOL, "The radii do not fit along the shorter leg.")


def _flanges(h: float, web_clear: float, at_tip: float, outstand: float, root: float, toe: float, slope: float) -> None:
    """What channels and beams share. `web_clear` is the height of web between the flanges, `at_tip` the thickness of a flange at its tip,
    `outstand` how far it reaches from the web; `root` and `toe` are the radii at the web and at the tip."""
    _need(_room(at_tip), "The flanges slope away to nothing before their tips.")
    _need(_room(web_clear), "The flanges are too thick to leave a web.")
    lean = math.atan(slope)
    # How far along its two faces a radius reaches. The corners at the web and at the tip are alternate angles: both arcs turn a slope less than a
    # right angle.
    reach = math.tan((math.pi / 2 - lean) / 2)
    root_reach, toe_reach = root * reach, toe * reach
    _need(2 * root_reach <= web_clear + _TOL, "The root radius does not fit up the web.")
    _need(toe_reach <= at_tip + _TOL, "The toe radius is more than the flange is thick at its tip.")
    _need(root_reach + toe_reach <= outstand * math.hypot(1, slope) + _TOL, "The radii do not fit along the flange.")


def _channel(h: float, b: float, tw: float, tf: float, r1: float, r2: float, slope: float) -> None:
    _need(_room(b - tw), "The web is as thick as the channel is wide.")
    at_web = tf + slope * (b / 2 - tw)
    _flanges(h, h - 2 * at_web, tf - slope * b / 2, b - tw, r1, r2, slope)


def _beam(h: float, b: float, tw: float, tf: float, r: float, slope: float) -> None:
    _need(_room(b - tw), "The web is as thick as the beam is wide.")
    at_web = tf + slope * (b / 4 - tw / 2)
    _flanges(h, h - 2 * at_web, tf - slope * b / 4, (b - tw) / 2, r, 0.0, slope)


def _tee(h: float, b: float, tw: float, tf: float, r: float) -> None:
    _need(_room(h - tf), "The flange is as thick as the tee is deep.")
    _need(_room(b - tw), "The web is as thick as the tee is wide.")
    _need(r <= (b - tw) / 2 + _TOL and r <= h - tf + _TOL, "The root radius does not fit.")


_CHECKS = {
    "tube_rect": _tube_rect,
    "tube_round": _tube_round,
    "angle": _angle,
    "channel": _channel,
    "beam": _beam,
    "tee": _tee,
}
