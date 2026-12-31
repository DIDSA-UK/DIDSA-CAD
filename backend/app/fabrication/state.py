"""A fabrication as it is stored (docs/fabrications-worker-briefs.md, "A fabrication's state"): the sections it uses, where its lines come from,
what was chosen for its members and joints. Dataclasses, the checks on them, and the form they have in a file and in the API, which differ only
in how a reference to a line is written: `state_from_dict` and `state_to_dict` are given that.

A stored state is never changed in place."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from functools import cached_property
from typing import TYPE_CHECKING, Any, Callable, Mapping

from app.fabrication import section_shape
from app.fabrication.joints import KINDS
from app.fabrication.layout import JointChoice
from app.fabrication.section_shape import AnchorKey, InvalidSection, Outline
from app.sketch3d.models import Vec

if TYPE_CHECKING:
    from app.document.models import MaterialAssignment, SketchOrEdgeRef

_LARGEST = 1e6  # mm, and turns in degrees: past this, numbers lose their thousandths
_SIDES = ("a", "b", "on")
_SOURCES = ("catalogue", "typed", "own")
_NO_WAY = 1e-9  # shorter than this, a direction says nothing


class InvalidState(ValueError):
    """`type`: `invalid_section`, `invalid_joint`, or `invalid_state` for what is no state at all. `reason` in words."""

    def __init__(self, type: str, reason: str):
        super().__init__(f"{type}: {reason}")
        self.type, self.reason = type, reason


@dataclass(frozen=True)
class Section:
    """A section with its sizes, as the catalogue answers it ("A section" in the briefs). `outline` (`loops`, `origin`) is of an `own` one only."""

    name: str
    shape: str
    dims: dict[str, float]
    source: str
    key: str | None = None
    family: str | None = None
    standard: str | None = None
    outline: dict | None = None

    @cached_property
    def drawn(self) -> Outline:
        """Raises `InvalidSection`."""
        return section_shape.outline(self.shape, self.dims, self.outline)


@dataclass(frozen=True)
class UsedSection:
    """A section under the key by which the rest of the state names it."""

    key: str
    section: Section
    material: MaterialAssignment | None = None


@dataclass(frozen=True)
class Source:
    """Where members come from: one line (`line`), or every line of a sketch (`sketch_feature_id`) but those in `excepted`. `way`: for the edge
    of a body, from its start to its end when it was taken, since an edge itself has neither."""

    id: str
    section: str
    line: SketchOrEdgeRef | None = None
    sketch_feature_id: str | None = None
    excepted: tuple[str, ...] = ()
    way: Vec | None = None


@dataclass(frozen=True)
class MemberChoice:
    """What is stored of one member. `section` None is its source's."""

    section: str | None = None
    up: Vec | None = None
    turn: float = 0.0
    mirror: bool = False
    anchor: AnchorKey = 5
    shift: tuple[float, float] = (0.0, 0.0)


@dataclass(frozen=True)
class FabricationState:
    sections: tuple[UsedSection, ...] = ()
    sources: tuple[Source, ...] = ()
    members: dict[str, MemberChoice] = field(default_factory=dict)  # by member id; also of members that are not there now
    joints: tuple[JointChoice, ...] = ()
    gap: float = 0.0

    def used(self, key: str) -> UsedSection:
        return next(used for used in self.sections if used.key == key)


# --- To a dict and back --------------------------------------------------------------------------------------------------------------------


def state_to_dict(state: FabricationState, write_line: Callable[[SketchOrEdgeRef], Any]) -> dict:
    def source(one: Source) -> dict:
        if one.line is not None:
            way = {"way": list(one.way) if one.way is not None else None} if one.line.edge_ref is not None else {}
            return {"id": one.id, "section": one.section, "line": write_line(one.line), **way}
        return {"id": one.id, "section": one.section, "sketch_feature_id": one.sketch_feature_id, "except": list(one.excepted)}

    def material(one: MaterialAssignment | None) -> dict | None:
        return None if one is None else {"material_id": one.material_id, "name": one.name, "density_g_cm3": one.density_g_cm3}

    return {
        "sections": [
            {
                "key": used.key,
                "section": {name: getattr(used.section, name) for name in _SECTION_FIELDS},
                "material": material(used.material),
            }
            for used in state.sections
        ],
        "sources": [source(one) for one in state.sources],
        "members": {
            member_id: {
                "section": one.section,
                "up": list(one.up) if one.up is not None else None,
                "turn": one.turn,
                "mirror": one.mirror,
                "anchor": one.anchor,
                "shift": list(one.shift),
            }
            for member_id, one in state.members.items()
        },
        "joints": [
            {
                "ends": list(one.ends),
                "kind": one.kind,
                "order": list(one.order) if one.order is not None else None,
                "radius": one.radius,
                "gap": one.gap,
            }
            for one in state.joints
        ],
        "gap": state.gap,
    }


_SECTION_FIELDS = ("key", "family", "name", "standard", "shape", "dims", "source", "outline")


def state_from_dict(data: Mapping, read_line: Callable[[Any], SketchOrEdgeRef]) -> FabricationState:
    """Checked: raises `InvalidState` for what is not a state or cannot be built whatever the lines are. That a line is there is not asked."""
    try:
        sections = tuple(_used_section(one) for one in data.get("sections") or ())
        keys = {used.key for used in sections}
        _need(len(keys) == len(sections), "invalid_section", "Two sections have the same key.")
        sources = tuple(_source(one, keys, read_line) for one in data.get("sources") or ())
        _need(len({one.id for one in sources}) == len(sources), "invalid_state", "Two sources have the same id.")
        members = {_text(member_id): _member(one, keys) for member_id, one in (data.get("members") or {}).items()}
        joints = tuple(_joint(one) for one in data.get("joints") or ())
        gap = _number(data.get("gap") or 0.0, 0.0)
    except (TypeError, KeyError, AttributeError, IndexError, ValueError) as error:
        if isinstance(error, InvalidState):
            raise
        raise InvalidState("invalid_state", f"It cannot be read: {error!r}") from error
    return FabricationState(sections, sources, members, joints, gap)


def _need(condition: bool, type: str, reason: str) -> None:
    if not condition:
        raise InvalidState(type, reason)


def _number(value, least: float = -_LARGEST, type: str = "invalid_state") -> float:
    usable = isinstance(value, (int, float)) and not isinstance(value, bool) and least <= value <= _LARGEST  # a NaN fails the comparison
    _need(usable, type, f"{value!r} is not a usable number.")
    return float(value)


def _text(value) -> str:
    _need(isinstance(value, str) and value != "", "invalid_state", f"{value!r} is not a name.")
    return value


def _maybe_text(value) -> str | None:
    return None if value is None else _text(value)


def _used_section(data: Mapping) -> UsedSection:
    from app.document.models import MaterialAssignment

    section = _section(data["section"])
    material = data.get("material")
    if material is not None:
        name = material["name"]
        _need(isinstance(name, str), "invalid_state", "The name of a material is a text.")
        material = MaterialAssignment(_text(material["material_id"]), name, _number(material["density_g_cm3"], 0.0))
    return UsedSection(_text(data["key"]), section, material)


def _section(data: Mapping) -> Section:
    _need(data["source"] in _SOURCES, "invalid_section", f"The source of a section is one of {', '.join(_SOURCES)}.")
    own = data.get("outline") if data["shape"] == "own" else None
    if own is not None:
        # As plain numbers, so that nothing else is stored; the reader of outlines says what is wrong with them.
        try:
            pair = lambda p: [_number(p[0], type="invalid_section"), _number(p[1], type="invalid_section")]
            side = lambda s: {"start": pair(s["start"]), "end": pair(s["end"]), "mid": pair(s["mid"]) if s.get("mid") is not None else None}
            origin = own.get("origin")
            own = {"loops": [[side(s) for s in loop] for loop in own["loops"]], "origin": pair(origin) if origin is not None else None}
        except (TypeError, KeyError, IndexError, AttributeError):
            raise InvalidState("invalid_section", "Its outline cannot be read.") from None
    dims = {_text(name): _number(value, type="invalid_section") for name, value in (data.get("dims") or {}).items()}
    section = Section(
        name=_text(data["name"]),
        shape=_text(data["shape"]),
        dims={} if data["shape"] == "own" else dims,
        source=data["source"],
        key=_maybe_text(data.get("key")),
        family=_maybe_text(data.get("family")),
        standard=_maybe_text(data.get("standard")),
        outline=own,
    )
    try:
        section.drawn
    except InvalidSection as error:
        raise InvalidState("invalid_section", _REASONS.get(error.reason, "No outline can be drawn for this section.")) from None
    return section


_REASONS = {
    "unknown_shape": "There is no such shape of section.",
    "missing_size": "A size of this shape is missing.",
    "size_not_positive": "A size must be more than zero.",
    "wall_too_thick": "The wall is too thick for this size.",
    "radius_too_large": "A radius does not fit this size.",
    "no_outline": "It has no outline that can be read.",
    "not_closed": "Its outline is not closed.",
    "crosses_itself": "Its outline crosses itself.",
    "hole_outside": "A hole of it is not inside its outline.",
    "too_complex": "Its outline has too many sides or holes.",
}


def _source(data: Mapping, keys: set[str], read_line) -> Source:
    source_id, section = _text(data["id"]), data["section"]
    _need(section in keys, "invalid_section", f"There is no section {section!r}.")
    line, sketch = data.get("line"), data.get("sketch_feature_id")
    _need((line is None) != (sketch is None), "invalid_state", "A source is one line or one sketch.")
    if line is not None:
        ref = read_line(line)
        return Source(source_id, section, line=ref, way=_direction(data.get("way")) if ref.edge_ref is not None else None)
    return Source(source_id, section, sketch_feature_id=_text(sketch), excepted=tuple(_text(one) for one in data.get("except") or ()))


def _direction(value) -> Vec | None:
    if value is None:
        return None
    x, y, z = value
    way = (_number(x), _number(y), _number(z))
    return way if math.hypot(*way) >= _NO_WAY else None


def _member(data: Mapping, keys: set[str]) -> MemberChoice:
    section, up, anchor = data.get("section"), _direction(data.get("up")), data.get("anchor", 5)
    _need(section is None or section in keys, "invalid_section", f"There is no section {section!r}.")
    known = anchor in ("centroid", "origin") if isinstance(anchor, str) else type(anchor) is int and 1 <= anchor <= 9
    _need(known, "invalid_state", f"{anchor!r} is no place in a section.")
    x, y = data.get("shift") or (0.0, 0.0)
    return MemberChoice(section, up, _number(data.get("turn") or 0.0), bool(data.get("mirror", False)), anchor, (_number(x), _number(y)))


def _joint(data: Mapping) -> JointChoice:
    ends, kind, order, radius, gap = (data.get(name) for name in ("ends", "kind", "order", "radius", "gap"))
    _need(kind in KINDS, "invalid_joint", f"There is no joint {kind!r}.")
    whole = isinstance(ends, (list, tuple)) and all(isinstance(end, str) and end.rpartition(":")[0] and end.rpartition(":")[2] in _SIDES for end in ends)
    _need(whole, "invalid_joint", 'An end is "<member>:a", "<member>:b" or "<member>:on".')
    _need(len(set(ends)) == len(ends) >= 2, "invalid_joint", "A joint is of two ends or more, each named once.")
    _need(order is None or all(isinstance(one, str) for one in order), "invalid_joint", "The order is of member ids.")
    if radius is not None:
        radius = _number(radius, 0.0, "invalid_joint")
        _need(radius > 0, "invalid_joint", "The radius of a bend must be more than zero.")
    gap = None if gap is None else _number(gap, 0.0, "invalid_joint")
    return JointChoice(tuple(ends), kind, None if order is None else tuple(order), radius, gap)
