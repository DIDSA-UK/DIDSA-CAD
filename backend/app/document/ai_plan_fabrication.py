"""An AI plan's `fabrication` step (docs/fabrications-worker-briefs.md, brief G) turned into a fabrication's state.

The dry run (`ai_plan.py`) and the call that makes the feature for real (`fabrication_routes.py`) both come here, so what was checked is
what is built. The step names everything as the plan does: lines of its `sketch_3d` step as "<point>-<point>", sections and materials by
their names in the catalogue, joints by point name. Nothing is made up: a name that is not there is refused with those that are."""

from __future__ import annotations

import math
import re
import uuid
from dataclasses import dataclass

from app.document.ai_plan_schemas import FabricationStep
from app.document.ai_plan_sketch_3d import PlanSketchError, line_id
from app.document.fabrication import Bodies, Read, made_frame, member_id, read_lines
from app.document.models import (
    MaterialAssignment,
    Part,
    Sketch3DEntityRef,
    Sketch3DEntityType,
    Sketch3DFeature,
    SketchOrEdgeRef,
)
from app.fabrication.build import Fabrication
from app.fabrication.cut_list import CutPiece, itemised
from app.fabrication.joints import KINDS
from app.fabrication.layout import PieceSpec, lay_out
from app.fabrication.state import FabricationState, InvalidState, state_from_dict
from app.sections.catalogue import catalogue
from app.sections.schemas import SectionFamily, SectionMaterial, SectionSize
from app.sketch3d.models import Vec, dot, sub

_LISTED = 12  # names in one message, and items of the cut list in the report
_NEAREST = 5  # real names offered for a size that does not exist
_AT_POINT_MM = 0.5  # how near a meeting has to be to a point to be at it
_CARBON, _STAINLESS, _ALUMINIUM = "steel", "stainless", "aluminium"
_SWG_MM = {10: 3.251, 16: 1.626, 18: 1.219}


class PlanFabricationError(PlanSketchError):
    """As `PlanSketchError`: the step's error, a `type` and a `message` the plan's author can act on."""


@dataclass
class PlanFabrication:
    """`members`: by line name ("a-b"), the member ids of its pieces, the one from the line's start first. `report`: what the dry run says
    about the frame. `warnings`: what is wrong with it."""

    state: FabricationState
    read: Read
    frame: Fabrication
    members: dict[str, list[str]]
    report: list[str]
    warnings: list[str]


def _listed(names: list[str], limit: int = _LISTED) -> str:
    more = f" and {len(names) - limit} more" if len(names) > limit else ""
    return ", ".join(names[:limit]) + more


# --- Sections and materials -------------------------------------------------------------------------------------------------------------------


def _squash(name: str) -> str:
    """A section's name as two writings of it are alike: no spaces or case, "x" for any times sign, 3 for 3.0."""
    text = name.lower().replace("×", "x").replace("*", "x").replace("″", '"').replace("”", '"').replace("“", '"')
    return re.sub(r"(\d)\.0+(?!\d)", r"\1", re.sub(r"\s+", "", text))


def _grade(name: str) -> str:
    text = _squash(name).replace("aluminium", "aluminum").replace("-", "")
    for word in ("steel", "stainless", "aluminum", "alloy", "grade"):
        text = text.replace(word, "")
    return text


def _aliases(material: SectionMaterial) -> set[str]:
    names = {_grade(part) for part in material.name.split("/")} | {_grade(material.name), _squash(material.id)}
    if _class_of(material.id) == _ALUMINIUM:
        names |= {_grade(material.name.split()[-1].split("-")[0])}  # "6082" of "Aluminum 6082-T6"
    return names - {""}


def _class_of(material_id: str) -> str:
    return _STAINLESS if "stainless" in material_id else _ALUMINIUM if "aluminum" in material_id else _CARBON


def _family_class(family: SectionFamily) -> str:
    return _class_of(family.materials[0])


def _preference(one: tuple[SectionFamily, SectionSize]) -> tuple:
    """Which of several sizes of one name is meant: carbon steel before stainless before aluminium, a common size, cold formed."""
    family, size = one
    return (_CARBON, _STAINLESS, _ALUMINIUM).index(_family_class(family)), not size.common, family.id.endswith("_hot"), family.id


def _numbers(name: str) -> list[float]:
    """The sizes written in a name, in mm: "SHS 50x50x3" is [50, 50, 3], 'Tube 1 1/2" x 16 SWG' [38.1, 1.626]."""
    rest = re.sub(r"^\s*[A-Za-z]+", "", name.replace("×", "x").replace("*", "x"))
    found = []
    for token in re.split(r"[xX]", rest):
        token = token.strip()
        if inch := re.fullmatch(r'(?:(\d+)\s+)?(\d+)/(\d+)\s*"', token):
            whole, over, under = inch.groups()
            if int(under):
                found.append((int(whole or 0) + int(over) / int(under)) * 25.4)
        elif inch := re.fullmatch(r'(\d+(?:\.\d+)?)\s*"', token):
            found.append(float(inch[1]) * 25.4)
        elif gauge := re.fullmatch(r"(\d+)\s*swg", token, re.IGNORECASE):
            found.append(_SWG_MM.get(int(gauge[1]), 0.0))
        elif number := re.search(r"\d+(?:\.\d+)?", token):
            found.append(float(number[0]))
    return [value for value in found if value > 0]


def _word(name: str) -> str:
    found = re.match(r"\s*([A-Za-z]+)", name)
    return found[1].lower() if found else ""


def _nearest(asked: str, among: list[tuple[SectionFamily, SectionSize]]) -> list[str]:
    word, numbers = _word(asked), _numbers(asked)
    if same := [one for one in among if _word(one[1].name) == word]:
        among = same

    def far(one: tuple[SectionFamily, SectionSize]) -> tuple:
        other = _numbers(one[1].name)
        # The first numbers say the most: a 60x60x3 is nearer a 60x60x4 than a 50x50x3.
        off = sum(abs(math.log(a / b)) / (1 + 0.1 * k) for k, (a, b) in enumerate(zip(numbers, other)))
        return off + 0.5 * abs(len(numbers) - len(other)), _preference(one)

    names = dict.fromkeys(size.name for _, size in sorted(among, key=far))
    return list(names)[:_NEAREST]


def _metal(asked: str) -> str | None:
    """The metal of a material that names no grade: "aluminium", "stainless steel"."""
    text = _squash(asked)
    return _STAINLESS if "stainless" in text else _ALUMINIUM if "alumin" in text else _CARBON if "steel" in text else None


def _find_material(asked: str) -> SectionMaterial | None:
    """The one written out in full, or by all of its grade."""
    grade = _grade(asked)
    return next((material for material in catalogue().materials if grade in _aliases(material)), None)


@dataclass(frozen=True)
class _Picked:
    family: SectionFamily
    size: SectionSize
    material: SectionMaterial | None
    notes: tuple[str, ...]


def _pick(section: str, family_id: str | None, material: str | None) -> _Picked:
    """Raises `PlanFabricationError`: `unknown_family`, `unknown_section`, `unknown_material`."""
    families = catalogue().families
    if family_id is not None:
        families = [family for family in families if family.id == family_id]
        if not families:
            ids = ", ".join(family.id for family in catalogue().families)
            raise PlanFabricationError("unknown_family", f"there is no family \"{family_id}\"; the families are {ids}")
    every = [(family, size) for family in families for size in family.sizes]
    wanted = _squash(section)
    named = sorted((one for one in every if _squash(one[1].name) == wanted), key=_preference)

    exact = _find_material(material) if material else None
    graded = _grade(material) if material and exact is None and re.fullmatch(r"s\d{3}[a-z0-9]*", _grade(material)) else None
    bare = bool(material) and not _grade(material)
    kind = _class_of(exact.id) if exact is not None else _CARBON if graded else _metal(material) if bare else None

    def sold(family: SectionFamily) -> list[SectionMaterial]:
        by_id = {one.id: one for one in catalogue().materials}
        return [by_id[one] for one in family.materials]

    if kind is not None:
        every = [one for one in every if _family_class(one[0]) == kind]
        if family_id is not None and not every:
            family = families[0]
            raise PlanFabricationError(
                "unknown_material",
                f"there is no material \"{material}\" for {family.name.lower()} (family \"{family.id}\"); it is sold in "
                f"{', '.join(one.name for one in sold(family))}",
            )
    fitting = [one for one in named if kind is None or _family_class(one[0]) == kind]
    if not fitting:
        nearest = _nearest(section, every or [(family, size) for family in families for size in family.sizes])
        of = f" in {kind}" if kind is not None and named else ""
        raise PlanFabricationError(
            "unknown_section",
            f"there is no section \"{section}\"{of}; the nearest there are: {', '.join(nearest)}. Use one of these names exactly, and ask "
            "the user when none of them will do",
            suggestions=nearest,
        )

    notes: list[str] = []
    chosen = None
    if exact is not None:
        family, size = next((one for one in fitting if exact.id in one[0].materials), fitting[0])
        chosen = exact
        if exact.id not in family.materials:
            notes.append(f"{exact.name} is not a grade that {size.name} is usually sold in")
    elif material:
        for family, size in fitting:
            chosen = next((one for one in sold(family) if graded and _grade(one.name).startswith(graded)), None)
            if chosen is not None:
                notes.append(f"\"{material}\" is taken as {chosen.name}, the grade {size.name} is sold in")
                break
        if chosen is None:
            # "aluminium 5083": the grades named are those of the metal asked for, where the size is made in it.
            metal = _metal(material)
            family, size = next((one for one in fitting if _family_class(one[0]) == metal), fitting[0])
            raise PlanFabricationError(
                "unknown_material",
                f"there is no material \"{material}\" for {size.name}; it is sold in {', '.join(one.name for one in sold(family))} "
                f"(all there are: {', '.join(one.name for one in catalogue().materials)})",
            )
    else:
        family, size = fitting[0]
        notes.append(f"no material was given for {size.name}: give one (it is sold in {', '.join(one.name for one in sold(family))})")
    others = [f for f, _ in fitting if f.id != family.id and _family_class(f) == _family_class(family)]
    if others and family_id is None:
        notes.append(f"{size.name} is taken as {family.name.lower()}; family \"{others[0].id}\" is {others[0].name.lower()}")
    return _Picked(family, size, chosen, tuple(notes))


# --- The step -------------------------------------------------------------------------------------------------------------------------------


def _name_of(line) -> str:
    """"a-b" as the line runs, from its first point."""
    return f"{line.a}-{line.b}"


def _line_of(asked: str, lines: dict, field: str) -> str:
    """The id of the line named "<point>-<point>", either way round."""
    names = asked.split("-")
    if len(names) != 2 or line_id(*names) not in lines:
        known = sorted(_name_of(line) for line in lines.values())
        raise PlanFabricationError(
            "unknown_3d_line", f"{field}: the sketch has no line \"{asked}\"; its lines are {_listed(known, 20)}", field=field
        )
    return line_id(*names)


def _assigned(step: FabricationStep, lines: dict) -> tuple[dict[str, int], set[str]]:
    """For each line that is a member, the entry of `members` that has the last word on it; and those that have it from the last "all"."""
    if not step.members:
        raise PlanFabricationError("invalid_step_payload", "a fabrication step needs at least one members entry")
    assigned: dict[str, int] = {}
    whole: set[str] = set()
    for index, member in enumerate(step.members):
        field = f"members[{index}].lines"
        if member.lines in ("all", ["all"]):
            assigned = dict.fromkeys(lines, index)
            whole = set(lines)
            continue
        if not member.lines:
            raise PlanFabricationError("invalid_step_payload", f"{field}: \"all\" or a list of lines, each \"<point>-<point>\"")
        for asked in [member.lines] if isinstance(member.lines, str) else member.lines:
            ident = _line_of(asked, lines, field)
            assigned[ident] = index
            whole.discard(ident)
    return assigned, whole


def _state(step: FabricationStep, sketch: Sketch3DFeature) -> tuple[dict, list[str]]:
    """The state without joints, as a dict, and what was taken for what."""
    lines = {line.id: line for line in sketch.state.lines if not line.construction}
    assigned, whole = _assigned(step, lines)
    sections: dict[tuple, str] = {}
    used: list[dict] = []
    keys: dict[int, str] = {}
    notes: list[str] = []
    for index in sorted(set(assigned.values())):
        member = step.members[index]
        picked = _pick(member.section, member.family, member.material)
        notes += picked.notes
        material = picked.material
        of = picked.family.id, picked.size.name, material.id if material is not None else None
        if of not in sections:
            sections[of] = f"s{len(sections) + 1}"
            used.append(
                {
                    "key": sections[of],
                    "section": {
                        "name": picked.size.name,
                        "shape": picked.family.shape,
                        "dims": picked.size.dims,
                        "source": "catalogue",
                        "family": picked.family.id,
                        "standard": picked.family.standard,
                    },
                    "material": None
                    if material is None
                    else {"material_id": material.id, "name": material.name, "density_g_cm3": material.density_g_cm3},
                }
            )
        keys[index] = sections[of]

    sources = []
    if whole:
        sources.append(
            {
                "id": str(uuid.uuid4()),
                "section": keys[assigned[next(iter(whole))]],
                "sketch_feature_id": sketch.id,
                "except": [ident for ident in lines if ident not in whole],
            }
        )
    sources += [
        {"id": str(uuid.uuid4()), "section": keys[assigned[ident]], "line": ident} for ident in lines if ident in assigned and ident not in whole
    ]
    members = {
        member_id(f"{sketch.id}/{ident}"): {"turn": step.members[index].turn}
        for ident, index in assigned.items()
        if step.members[index].turn
    }
    return {"sections": used, "sources": sources, "members": members, "gap": step.gap}, list(dict.fromkeys(notes))


def _checked(data: dict, sketch: Sketch3DFeature) -> FabricationState:
    def read_line(ident: str) -> SketchOrEdgeRef:
        return SketchOrEdgeRef(sketch_3d_ref=Sketch3DEntityRef(feature_id=sketch.id, entity_type=Sketch3DEntityType.LINE, entity_id=ident))

    try:
        return state_from_dict(data, read_line)
    except InvalidState as error:
        raise PlanFabricationError(error.type, error.reason) from None


def _joints(step: FabricationStep, sketch: Sketch3DFeature, meetings: list, ids: dict[str, str]) -> tuple[list[dict], dict[frozenset, str]]:
    """The choices for the step's joints, and the point each is at, by its ends. `meetings`: those of the frame; `ids`: member id by line id."""
    lines = {line.id: line for line in sketch.state.lines}
    places = {point.id: point.at for point in sketch.state.points}
    name_of = {member: _name_of(lines[ident]) for ident, member in ids.items()}

    def at(point: str):
        return next((joint for joint in meetings if math.dist(joint.at, places[point]) <= _AT_POINT_MM), None)

    joints, points = [], {}
    for index, asked in enumerate(step.joints):
        field = f"joints[{index}]"
        if asked.type not in KINDS:
            raise PlanFabricationError("unknown_joint_type", f"{field}: there is no joint \"{asked.type}\"; the types are {', '.join(KINDS)}")
        if asked.at not in places:
            names = sorted(places)
            raise PlanFabricationError(
                "unknown_point_name", f"{field}: there is no point \"{asked.at}\"; the points are {_listed(names)}", field=field, name=asked.at
            )
        here = at(asked.at)
        if here is None:
            met = [point for point in sorted(places) if at(point) is not None]
            raise PlanFabricationError(
                "no_joint_here",
                f"{field}: no members meet at \"{asked.at}\"" + (f"; they meet at {_listed(met)}" if met else ""),
                field=field,
            )
        if frozenset(here.ends) in points:
            raise PlanFabricationError(
                "invalid_joint",
                f"{field}: there is a joint at \"{asked.at}\" already; give one for each point, with its \"type\" for all the lines there",
                field=field,
            )
        there = [end.rpartition(":")[0] for end in here.ends]
        order = []
        for name in asked.order:
            member = ids.get(_line_of(name, lines, f"{field}.order"))
            if member not in there:
                raise PlanFabricationError(
                    "line_not_at_point",
                    f"{field}.order: the line \"{name}\" is not a member at \"{asked.at}\"; those there are "
                    f"{_listed([name_of[one] for one in dict.fromkeys(there)])}",
                    field=field,
                )
            order.append(member)
        ends = list(here.ends)
        # Naming the lines of a mitre, a bend and so on says which ends it is between; of `through`, only which goes first.
        if asked.type != "through" and len(set(order)) >= 2:
            ends = [end for end in ends if end.rpartition(":")[0] in order]
        joints.append(
            {
                "ends": ends,
                "kind": asked.type,
                "order": order if order and asked.type == "through" else None,
                "radius": asked.radius,
            }
        )
        points[frozenset(here.ends)] = asked.at
    return joints, points


# --- What the dry run says ------------------------------------------------------------------------------------------------------------------


def _end_words(end) -> str:
    return end.cut if end.cut in ("square", "cope") else f"{end.cut} {end.angle_deg:.3g}°"


def _cut_list(frame: Fabrication, read: Read, default: MaterialAssignment | None) -> tuple[str, list[str]]:
    """The total, and the items in short."""
    pieces = []
    for member in frame.members:
        used = read.section_of[member.id.partition("_")[0]]
        pieces.append(
            CutPiece(
                used.section,
                used.material or default,
                member.shape_key,
                member.length,
                member.volume,
                member.ends,
                handed=member.shape_key != member.mirror_key,
            )
        )
    items, _ = itemised(pieces)
    masses = [item.mass_total for item in items]
    length = sum(item.length * item.quantity for item in items) / 1000
    if None in masses:
        mass = "no mass (a material is missing)"
    else:
        mass = f"{sum(masses):.3g} kg" if sum(masses) < 100 else f"{sum(masses):.0f} kg"
    total = f"{len(frame.members)} member{'' if len(frame.members) == 1 else 's'}, {length:.3g} m of section, {mass}"
    lines = [
        f"{item.quantity} x {item.section.name}, {item.length:.1f} mm, ends {_end_words(item.ends[0])} and {_end_words(item.ends[1])}"
        for item in items[:_LISTED]
    ]
    if len(items) > _LISTED:
        lines.append(f"and {len(items) - _LISTED} more cut list items")
    return total, lines


def _warnings(frame: Fabrication, read: Read, name_of: dict[str, str], points: dict[frozenset, str]) -> list[str]:
    found = []
    joint_of = {frozenset(joint.ends): joint for joint in frame.joints}
    for note in (*read.notes, *frame.notes):
        names = list(dict.fromkeys(name_of.get(member.partition("_")[0], member) for member in note.member_ids))
        point = points.get(frozenset(note.ends))
        if note.code == "joint_fell_back" and point is not None:
            possible = joint_of[frozenset(note.ends)].possible
            found.append(f"joint_fell_back: at \"{point}\" that joint is not possible, so the usual one is made; possible there: {', '.join(possible)}")
            continue
        found.append(f"{note.code}: {note.message}" + (f" (lines {_listed(names, 6)})" if names else ""))
    return list(dict.fromkeys(found))


def _from_start(piece: PieceSpec, line: str, a: Vec, b: Vec) -> float:
    """How far along the line from `a` to `b` the piece's part of it begins. A bent run can go through a line backwards, so the order of its
    pieces does not say."""
    along = sub(b, a)
    found = []
    for k, frame in enumerate(piece.frames):
        if piece.line_ids[k % len(piece.line_ids)] != line:  # an opened ring ends on the line it starts on
            continue
        forward = dot(frame.z, along) > 0
        # The piece begins or ends on this straight part; else it has all of the line from `a`.
        here = piece.start if forward and k == 0 else piece.end if not forward and k == len(piece.frames) - 1 else None
        found.append(0.0 if here is None else dot(sub(here, a), along))
    return min(found, default=0.0)


def build(part: Part, step: FabricationStep, sketch: Sketch3DFeature, bodies: Bodies, default: MaterialAssignment | None = None) -> PlanFabrication:
    """`sketch`: the 3D sketch feature that `step.sketch` names, made from its plan step. `bodies`: those before the fabrication. `default`:
    the Part's material, which a member without one is of. Raises `PlanSketchError`."""
    data, notes = _state(step, sketch)
    state = _checked(data, sketch)
    read = read_lines(part, state, bodies, frozenset())
    if not read.lines:
        raise PlanFabricationError("no_lines", "no line of the sketch is a member")
    lines = {line.id: line for line in sketch.state.lines}
    present = {line.id for line in read.lines}
    ids = {ident: member for ident in lines if (member := member_id(f"{sketch.id}/{ident}")) in present}
    points: dict[frozenset, str] = {}
    if step.joints:
        data["joints"], points = _joints(step, sketch, lay_out(read.lines, (), state.gap).joints, ids)
        state = _checked(data, sketch)
    read, frame = made_frame(part, state, bodies)
    if not frame.members:
        raise PlanFabricationError("fabrication_failed", frame.notes[0].message if frame.notes else "the frame could not be built")

    name_of = {member: _name_of(lines[ident]) for ident, member in ids.items()}
    places = {point.id: point.at for point in sketch.state.points}
    specs = {piece.id: piece for piece in lay_out(read.lines, state.joints, state.gap).pieces}
    members = {}
    for ident, member in ids.items():
        line = lines[ident]
        of_line = [one.id for one in frame.members if member in one.line_ids]
        members[ident] = sorted(of_line, key=lambda one: _from_start(specs[one], member, places[line.a], places[line.b]))
    total, items = _cut_list(frame, read, default)
    report = [total, *(f"cut list: {item}" for item in items)]
    met = {end for joint in frame.joints for end in joint.ends}
    loose = sorted(
        {
            point
            for ident, member in ids.items()
            for side, point in (("a", lines[ident].a), ("b", lines[ident].b))
            if f"{member}:{side}" not in met
        }
    )
    if loose:
        report.append(f"loose ends (no other member there): {_listed(loose)}")
    if unused := [_name_of(line) for ident, line in lines.items() if ident not in ids and not line.construction]:
        report.append(f"lines with no section, so no member: {_listed(unused)}")
    report += notes
    return PlanFabrication(state, read, frame, members, report, _warnings(frame, read, name_of, points))
