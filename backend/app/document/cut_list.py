"""The pieces of the cut list of a Part (docs/fabrications-worker-briefs.md, brief L): every member of every fabrication, and every copy made
of one by a Mirror, a Pattern or a Move Body. Items, bars and the file are `app.fabrication.cut_list`.

A member is counted as it is sawn: holes, fillets and cuts made to its body later change nothing, and a member that such a cut has split into
several bodies is one piece. So is each copy of it. Not counted are what a Delete Body took away, and copies that were joined with something
else (`not_counted`)."""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Mapping

from fastapi import HTTPException

from app.document.extrude import compute_part_bodies
from app.document.fabrication import body_name, made_frame
from app.document.models import DeleteBodyFeature, FabricationFeature, MaterialAssignment, Part
from app.document.part_bodies import Copy, PartBodies
from app.document.subshape_identity import bodies_before_feature
from app.fabrication.build import BUILD_ERRORS, Member
from app.fabrication.cut_list import CutPiece, Item, itemised
from app.fabrication.state import Section

logger = logging.getLogger(__name__)


def bodies_before(part: Part, feature: FabricationFeature) -> PartBodies:
    """None when what comes before cannot be built: the frame can still be read, and what it follows is reported as lost."""
    try:
        return bodies_before_feature(part, feature.id)
    except (HTTPException, RuntimeError):  # RuntimeError: OCCT, in a Feature before it
        return PartBodies()


def _current_bodies(part: Part) -> PartBodies | None:
    try:
        return compute_part_bodies(part)
    except (HTTPException, RuntimeError):
        return None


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


def _member_key(body_id: str) -> str:
    """`<feature>#<member>` of `<feature>#<member>#0`."""
    return "#".join(body_id.split("#")[:2])


def part_cut_list(part: Part, frames: Mapping[str, tuple] | None = None) -> PartCutList:
    """`frames`: `made_frame` of a fabrication where it is not to be worked out from the Part, by Feature id. Copies, and what was deleted,
    are read from the Part's Bodies as they are; where the Part cannot be built, the members alone are counted."""
    members: dict[str, _Made] = {}
    for feature in part.features:
        if not isinstance(feature, FabricationFeature):
            continue
        given = (frames or {}).get(feature.id)
        read, frame = given if given is not None else made_frame(part, feature.state, bodies_before(part, feature))
        for member in frame.members:
            # The line it is named after: `_2` is the second piece of a member that is cut in two.
            used = read.section_of[member.id.partition("_")[0]]
            members[f"{feature.id}#{member.id}"] = _Made(member, used.section, used.material)

    bodies = _current_bodies(part) if members else None
    own: dict[str, list[str]] = {}  # the bodies of each member
    copies: dict[tuple, tuple[Copy, list[str]]] = {}  # by member and the way the copy was made
    joined: set[tuple] = set()
    for body_id in bodies or ():
        copy = bodies.copy_of(body_id)
        if copy is None:
            own.setdefault(_member_key(body_id), []).append(body_id)
        else:
            copies.setdefault((_member_key(copy.of), copy.made_by), (copy, []))[1].append(body_id)
        joined.update((_member_key(one.of), one.made_by) for one in bodies.joined_into(body_id))
    within = {member for member, made_by in joined if not made_by}

    deleted = set()
    for feature in part.features:
        if bodies is not None and isinstance(feature, DeleteBodyFeature):
            deleted.update(_member_key(body_id) for body_id in feature.body_ids if bodies.copy_of(body_id) is None)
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
                member.ends,
                tuple(body_ids),
                handed=member.shape_key != member.mirror_key,
                mirrored=mirrored,
            )
        )

    for key in members:
        if key not in deleted:
            take(key, own.get(key, []), False, [key, *own.get(key, [])])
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


def body_names(part: Part, bodies: Mapping) -> dict[str, str]:
    """The name of each of `bodies` that is a member of a fabrication or a copy of one: its number in the cut list and its section."""
    if not any(isinstance(feature, FabricationFeature) for feature in part.features):
        return {}
    try:
        names = part_cut_list(part).names
    except (HTTPException, *BUILD_ERRORS):
        logger.exception("The cut list of a Part could not be made")
        names = {}
    # A body that the list does not know (the Part is rolled back, or the list failed) keeps the name of its section.
    for body_id in bodies:
        if body_id not in names and (name := body_name(part, body_id)) is not None:
            names[body_id] = name
    return names
