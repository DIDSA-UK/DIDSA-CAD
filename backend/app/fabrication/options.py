"""For one meeting: every joint that is possible there, each with the bodies of that corner only, for a picture of it to choose from."""

from __future__ import annotations

import itertools
import logging
from dataclasses import dataclass, replace
from typing import Sequence

from OCC.Core.TopoDS import TopoDS_Shape

from app.fabrication.build import BUILD_ERRORS, built_shapes
from app.fabrication.joints import Plane
from app.fabrication.layout import Joint, JointChoice, Layout, Note, PieceSpec, bend_tangent, choice_for, lay_out
from app.fabrication.placement import MemberLine
from app.fabrication.shape_key import fibres
from app.sketch3d.models import Vec, add, dot, norm, sub, times

logger = logging.getLogger(__name__)

_PAIRS_UP_TO = 4  # ends at a corner: of more there are too many pairs to show a picture of each


@dataclass(frozen=True)
class Option:
    """`ends`: those the choice names, none if it is made by the usual rules and no one choice comes to the same. `in_force`: this is how the
    corner is made now, chosen or not. `bodies`: (member id, shape), in place."""

    ends: tuple[str, ...]
    kind: str
    order: tuple[str, ...] | None
    radius: float | None
    in_force: bool
    notes: list[Note]
    bodies: list[tuple[str, TopoDS_Shape]]


def joint_options(
    lines: Sequence[MemberLine], choices: Sequence[JointChoice], gap: float, ends: Sequence[str]
) -> list[Option]:
    """`ends`: those of a joint in the answer for the same lines and choices. None if there is no such joint any more. Where two members can
    run through, both ways round are given; where more can, the order in force or else the usual one. All of these name every end that is
    there, but for a mitre of two where three or four ends meet: it names those two, and the others are cut back against them. If the corner is now
    made in a way that none of them gives (another choice for some of its ends), that way comes first. One that the kernel cannot build is left
    out, but for the one in force: it has no bodies then, and a note."""
    # All the lines: whether a bend has room is also for members that are not at this corner.
    present = lay_out(lines, choices, gap)
    now = _joint(present, ends)
    if now is None:
        return []
    cuts_now = _cuts(present, present.joints.index(now))
    options = []
    for kind in now.possible:
        orders: list[tuple[str, ...] | None] = [None]
        if kind == "through":
            usual = _joint(lay_out(lines, [JointChoice(now.ends, kind, gap=now.gap), *choices], gap), ends)
            first = now.order or usual.order
            orders = [first, first[::-1]] if len(first) == 2 else [first]
        for order in orders:
            radius = now.radius if kind == now.kind else None
            layout = lay_out(lines, [JointChoice(now.ends, kind, order, radius, now.gap), *choices], gap)
            made = _joint(layout, ends)
            if made.kind != kind:  # a bend for which there is no room
                continue
            place = layout.joints.index(made)
            in_force = (made.kind, made.order, made.radius) == (now.kind, now.order, now.radius) and _cuts(layout, place) == cuts_now
            bodies, notes = _picture(layout, place)
            if not bodies and not in_force:
                continue
            options.append(Option(made.ends, made.kind, made.order, made.radius, in_force, notes, bodies))
        if kind == "mitre":
            options += _mitres_of_two(lines, choices, gap, now, cuts_now)
    if not any(option.in_force for option in options):
        choice = choice_for(set(now.ends), choices) if now.chosen else None
        named_ends = tuple(end for end in now.ends if choice and end in choice.ends)
        bodies, notes = _picture(present, present.joints.index(now))
        options.insert(0, Option(named_ends, now.kind, now.order, now.radius, True, notes, bodies))
    return options


def _mitres_of_two(lines: Sequence[MemberLine], choices: Sequence[JointChoice], gap: float, now: Joint, cuts_now: set) -> list[Option]:
    """Where three or four ends meet: two of them mitred and the others run into those, so that no end stays open. Pairs whose walls do not
    meet are given only if there is no better one."""
    there = [end for end in now.ends if not end.endswith(":on")]
    if not 2 < len(there) <= _PAIRS_UP_TO:
        return []
    # A choice that names more of these ends would count before one for two of them.
    elsewhere = [choice for choice in choices if len(set(choice.ends) & set(now.ends)) < 2]
    found = []
    for pair in itertools.combinations(there, 2):
        layout = lay_out(lines, [JointChoice(pair, "mitre", gap=now.gap), *elsewhere], gap)
        made = _joint(layout, now.ends)
        if made is None or made.kind != "mitre" or not made.chosen:
            continue
        place = layout.joints.index(made)
        in_force = now.kind == "mitre" and _cuts(layout, place) == cuts_now
        bodies, notes = _picture(layout, place)
        if bodies or in_force:
            found.append(Option(pair, "mitre", None, None, in_force, notes, bodies))
    poor = lambda option: any(note.code == "walls_do_not_meet" for note in option.notes)  # noqa: E731
    good = [option for option in found if not poor(option)]
    return [option for option in found if option.in_force or option in good] if good else found


def _cuts(layout: Layout, joint: int) -> set:
    """How the pieces at a joint are cut there."""
    found = set()
    for (place, side), index in layout.joint_at.items():
        if index == joint:
            spec = layout.pieces[place]
            found.add((side, spec.start_cuts if side == "start" else spec.end_cuts))
    return found


def _joint(layout: Layout, ends: Sequence[str]) -> Joint | None:
    return next((joint for joint in layout.joints if set(joint.ends) == set(ends)), None)


def _picture(layout: Layout, joint: int) -> tuple[list[tuple[str, TopoDS_Shape]], list[Note]]:
    """`_corner`, with no bodies when the kernel cannot build it."""
    try:
        return _corner(layout, joint)
    except BUILD_ERRORS:
        logger.exception("One way to make a corner could not be built")
        ends = layout.joints[joint].ends
        return [], [Note("not_built", "This corner could not be built", tuple(dict.fromkeys(end.rpartition(":")[0] for end in ends)), ends)]


def _corner(layout: Layout, joint: int) -> tuple[list[tuple[str, TopoDS_Shape]], list[Note]]:
    """The pieces at one joint, each cut off beyond its last cut there by twice the largest side of any section there."""
    at = layout.joints[joint].at
    names = {end.rsplit(":", 1)[0] for end in layout.joints[joint].ends}
    kept, sides = [], []
    for place, spec in enumerate(layout.pieces):
        mine = {side for side in ("start", "end") if layout.joint_at.get((place, side)) == joint}
        if mine or names & set(spec.line_ids):
            kept.append(place)
            sides.append(mine)
    more = 2 * max(max(layout.pieces[k].outline.width, layout.pieces[k].outline.height) for k in kept)
    small = Layout(joints=layout.joints, notes=[note for note in layout.notes if note.ends and set(note.ends) <= set(layout.joints[joint].ends)])
    where = {}
    for place, mine in zip(kept, sides):
        spec = _cut_off(layout.pieces[place], mine, at, more)
        if spec is not None:
            where[place] = len(small.pieces)
            small.joint_at.update({(where[place], side): joint for side in mine})
            small.pieces.append(spec)
    for contact in layout.contacts:
        if contact.joint == joint:
            loose = tuple((where[place], side) for place, side in contact.loose if place in where)
            small.contacts.append(replace(contact, loose=loose, pieces=tuple(where[k] for k in contact.pieces if k in where)))
    shapes = built_shapes(small)
    return [(spec.id, shape) for spec, shape in zip(small.pieces, shapes)], small.notes


def _cut_off(spec: PieceSpec, mine: set[str], at: Vec, more: float) -> PieceSpec | None:
    """Without what is far from the corner. A bent piece keeps the bend that is there; a piece of the same member that is not there goes."""
    if spec.is_ring:
        spec = _opened(spec, at)
    if mine == {"start", "end"}:
        return spec
    if "start" in mine:
        frame = replace(spec.frames[0], at=spec.start)
        reach = float(fibres(frame, spec.start_cuts, spec.profile.samples, True).max()) + more
        return _until(spec, 0, frame.point(0, 0, reach))
    if "end" in mine:
        frame = replace(spec.frames[-1], at=spec.end)
        reach = float(fibres(frame, spec.end_cuts, spec.profile.samples, False).min()) - more
        return _from(spec, len(spec.frames) - 1, frame.point(0, 0, reach))
    # It passes, or bends there.
    points = [spec.start, *spec.corners, spec.end]
    bend = min(range(len(spec.corners)), key=lambda k: _apart(spec.corners[k], at), default=None)
    if bend is not None and _apart(spec.corners[bend], at) <= more:
        before, after = spec.frames[bend], spec.frames[bend + 1]
        reach = _to_bend(spec, bend) + more
        cut = _until(spec, bend + 1, add(spec.corners[bend], times(after.z, reach)))
        return _from(cut, bend, sub(spec.corners[bend], times(before.z, reach)))
    for k, frame in enumerate(spec.frames):
        z = dot(sub(at, points[k]), frame.z)
        if -more <= z <= dot(sub(points[k + 1], points[k]), frame.z) + more:
            beside = replace(frame, at=points[k])
            if abs(beside.local(at)[0]) + abs(beside.local(at)[1]) <= more:
                return _from(_until(spec, k, beside.point(0, 0, z + more)), k, beside.point(0, 0, z - more))
    return None


def _apart(p: Vec, q: Vec) -> float:
    return norm(sub(p, q))


def _until(spec: PieceSpec, k: int, point: Vec) -> PieceSpec:
    """The piece, ending square at `point` of its straight part `k`, unless it ends before that."""
    limit = spec.corners[k] if k < len(spec.corners) else spec.end
    off = _to_bend(spec, k) if k < len(spec.corners) else 0.0
    z = spec.frames[k].z
    if dot(sub(limit, point), z) <= off:
        return spec
    cuts = (Plane(point, z, "square"),)
    return replace(spec, frames=spec.frames[: k + 1], corners=spec.corners[:k], radii=spec.radii[:k], end=point, end_cuts=cuts)


def _from(spec: PieceSpec, k: int, point: Vec) -> PieceSpec:
    """The piece, starting square at `point` of its straight part `k`, unless it starts after that."""
    limit = spec.corners[k - 1] if k > 0 else spec.start
    off = _to_bend(spec, k - 1) if k > 0 else 0.0
    z = spec.frames[k].z
    if dot(sub(point, limit), z) <= off:
        return spec
    cuts = (Plane(point, times(z, -1), "square"),)
    return replace(spec, frames=spec.frames[k:], corners=spec.corners[k:], radii=spec.radii[k:], start=point, start_cuts=cuts)


def _to_bend(spec: PieceSpec, corner: int) -> float:
    return bend_tangent(spec.radii[corner], spec.frames[corner].z, spec.frames[corner + 1].z)


def _opened(spec: PieceSpec, at: Vec) -> PieceSpec:
    """A ring, cut open in the middle of the straight part furthest from `at`."""
    count = len(spec.corners)
    middles = [times(add(spec.corners[k - 1], spec.corners[k]), 0.5) for k in range(count)]
    k = max(range(count), key=lambda k: _apart(middles[k], at))
    turn = lambda things: (*things[k:count], *things[:k])
    frames = turn(spec.frames)
    z = frames[0].z
    return replace(
        spec,
        frames=(*frames, frames[0]),
        corners=turn(spec.corners),
        radii=turn(spec.radii),
        start=middles[k],
        end=middles[k],
        start_cuts=(Plane(middles[k], times(z, -1), "square"),),
        end_cuts=(Plane(middles[k], z, "square"),),
        is_ring=False,
    )
