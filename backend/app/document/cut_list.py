"""The pieces of the cut list of a Part (docs/fabrications-worker-briefs.md, brief L): every member of every fabrication, and every copy made
of one by a Mirror, a Pattern or a Move Body. Items, bars and the file are `app.fabrication.cut_list`.

A member is counted as it is sawn: holes, fillets and cuts made to its body later change nothing, and a member that such a cut has split into
several bodies is one piece. So is each copy of it. Not counted are what a Delete Body took away or a Subtract used up, and copies that were
joined with something else (`not_counted`)."""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Iterator, Mapping

from fastapi import HTTPException

from app.document.extrude import compute_part_bodies
from app.document.fabrication import body_name, made_frame
from app.document.models import BooleanFeature, DeleteBodyFeature, FabricationFeature, MaterialAssignment, Part
from app.document.part_bodies import Copy, PartBodies
from app.document.subshape_identity import bodies_before_feature
from app.fabrication.build import BUILD_ERRORS, End, Member
from app.fabrication.cut_list import CutPiece, Item, itemised
from app.fabrication.state import Section

logger = logging.getLogger(__name__)


def bodies_before(part: Part, feature: FabricationFeature) -> PartBodies:
    """None when what comes before cannot be built: the frame can still be read, and what it follows is reported as lost."""
    try:
        return bodies_before_feature(part, feature.id)
    except (HTTPException, RuntimeError):  # RuntimeError: OCCT, in a Feature before it
        return PartBodies()


@dataclass(frozen=True)
class PartCutList:
    """`item_of`: the number for a member, by `<feature>#<member>`. `names`: for each body that is a member or a copy of one, its number and
    section. `not_counted`: how many copies were joined with something else, by the Feature that made them."""

    items: list[Item]
    item_of: dict[str, int]
    names: dict[str, str]
    not_counted: dict[str, int]


@dataclass(frozen=True)
class _Made:
    member: Member
    section: Section
    material: MaterialAssignment | None  # of its section
    turned_over: bool  # `MemberChoice.mirror`: its section is drawn as the mirror image


def _member_key(body_id: str) -> str:
    """`<feature>#<member>` of `<feature>#<member>#0`."""
    return "#".join(body_id.split("#")[:2])


def part_cut_list(part: Part, frames: Mapping[str, tuple] | None = None) -> PartCutList:
    """`frames`: `made_frame` of a fabrication where it is not to be worked out from the Part, by Feature id. Copies, and what was deleted,
    are read from the Part's Bodies as they are. Raises what `compute_part_bodies` raises: without the Bodies the counts would be wrong."""
    members: dict[str, _Made] = {}
    for feature in part.features:
        if not isinstance(feature, FabricationFeature):
            continue
        given = (frames or {}).get(feature.id)
        read, frame = given if given is not None else made_frame(part, feature.state, bodies_before(part, feature))
        for member in frame.members:
            # The line it is named after: `_2` is the second piece of a member that is cut in two.
            used = read.section_of[member.id.partition("_")[0]]
            choice = feature.state.members.get(member.id.partition("_")[0])
            members[f"{feature.id}#{member.id}"] = _Made(member, used.section, used.material, choice is not None and choice.mirror)

    bodies = compute_part_bodies(part) if members else PartBodies()
    own: dict[str, list[str]] = {}  # the bodies of each member
    copies: dict[tuple, tuple[Copy, list[str]]] = {}  # by member and the way the copy was made
    joined: set[tuple] = set()
    for body_id in bodies:
        copy = bodies.copy_of(body_id)
        if copy is None or not copy.made_by:
            own.setdefault(_member_key(copy.of if copy else body_id), []).append(body_id)
        else:
            copies.setdefault((_member_key(copy.of), copy.made_by), (copy, []))[1].append(body_id)
        joined.update((_member_key(one.of), one.made_by) for one in bodies.joined_into(body_id))
    within = {member for member, made_by in joined if not made_by}

    deleted = set()
    for body_id in _taken_away(part):
        copy = bodies.copy_of(body_id)
        if copy is None or not copy.made_by:
            deleted.add(_member_key(copy.of if copy else body_id))
        deleted.update(_member_key(one.of) for one in bodies.joined_into(body_id) if not one.made_by)
    deleted -= {*own, *within}

    pieces: list[CutPiece] = []
    of_member: list[str | None] = []

    def take(key: str, body_ids: list[str], mirrored: bool, material_of: list[str]) -> None:
        made = members[key]
        member = made.member
        given = next((part.body_material_assignments[i] for i in material_of if i in part.body_material_assignments), None)
        pieces.append(
            CutPiece(
                made.section,
                given or made.material or part.default_material,
                member.mirror_key if mirrored else member.shape_key,
                member.length,
                member.volume,
                _as_sawn(member.ends, made.turned_over, mirrored),
                tuple(body_ids),
                handed=member.shape_key != member.mirror_key,
            )
        )

    for key in members:
        if key not in deleted:
            take(key, own.get(key, []), False, [*own.get(key, []), key])
            of_member.append(key)
    for (key, _), (copy, body_ids) in sorted(copies.items()):
        if key in members:
            take(key, body_ids, copy.mirrored, [*body_ids, copy.of, key])
            of_member.append(None)

    items, numbers = itemised(pieces)
    item_of = {key: number for key, number in zip(of_member, numbers) if key is not None}
    names = {body_id: f"{number} {piece.section.name}" for piece, number in zip(pieces, numbers) for body_id in piece.body_ids}
    not_counted: dict[str, int] = {}
    for key, made_by in joined:
        if made_by and key in members and (key, made_by) not in copies:
            feature_id = made_by[-1][0]
            not_counted[feature_id] = not_counted.get(feature_id, 0) + 1
    order = [feature.id for feature in part.features]
    return PartCutList(items, item_of, names, {f: not_counted[f] for f in sorted(not_counted, key=order.index)})


def item_numbers(part: Part, frames: Mapping[str, tuple]) -> dict[str, int]:
    """`PartCutList.item_of`; empty if the list cannot be made, so that the frame can still be read and changed."""
    try:
        return part_cut_list(part, frames).item_of
    except (HTTPException, *BUILD_ERRORS):
        logger.exception("The cut list of a Part could not be made")
        return {}


def _taken_away(part: Part) -> Iterator[str]:
    """The Body ids that a Feature takes out of the Part."""
    for feature in part.features:
        if isinstance(feature, DeleteBodyFeature):
            yield from feature.body_ids
        elif isinstance(feature, BooleanFeature) and feature.consume_tool_bodies:
            yield from feature.tool_body_ids


def _as_sawn(ends: tuple[End, End], turned_over: bool, mirrored: bool) -> tuple[End, End]:
    """The ends as they are cut on the bar that is bought, whose section is never a mirror image. A mirrored copy is the same section with its
    ends the other way round; a section drawn mirrored is the bar turned end for end, which also turns the lean of a cut."""
    if turned_over:
        ends = tuple(End(e.angle_deg, 0.0 if e.angle_deg == 0 else (180.0 - e.plane_deg) % 360 + 0.0, e.cut) for e in ends)
    return (ends[1], ends[0]) if turned_over != mirrored else ends


def body_names(part: Part, bodies: Mapping, rolled_back: bool = False) -> dict[str, str]:
    """The name of each of `bodies` that is a member of a fabrication or a copy of one: its number in the cut list and its section.

    While the Part is `rolled_back` (an earlier Feature is being edited) only its section: the list is of the whole Part, so its numbers
    would cost a build of every Feature after the one being edited, at each change."""
    if not any(isinstance(feature, FabricationFeature) for feature in part.features):
        return {}
    names: dict[str, str] = {}
    if not rolled_back:
        try:
            names = part_cut_list(part).names
        except (HTTPException, *BUILD_ERRORS):
            logger.exception("The cut list of a Part could not be made")
    # A body that the list does not know (the Part is rolled back, or the list failed) keeps the name of its section.
    for body_id in bodies:
        if body_id in names:
            continue
        copy = bodies.copy_of(body_id) if isinstance(bodies, PartBodies) else None
        name = body_name(part, copy.of if copy is not None else body_id)
        if name is not None:
            names[body_id] = name
    return names
