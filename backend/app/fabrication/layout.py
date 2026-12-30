"""From lines and choices to pieces that can be built: which choice counts at which meeting, runs of lines that are bent as one piece, and
members cut in two at a crossing. No kernel: `lay_out` gives `PieceSpec`s, and `build` makes them.

The `Joint`s, `Note`s (warnings) and `up`s it gives are those of the answer under "Agreed" in docs/fabrications-worker-briefs.md."""

from __future__ import annotations

import math
from dataclasses import dataclass, field, replace
from typing import Sequence

import numpy as np

from app.fabrication.joints import KINDS, Asked, BentCope, Body, Cut, Plane, Settled, can_bend, settle
from app.fabrication.meetings import Meeting, find_meetings
from app.fabrication.placement import NEAR, Frame, MemberLine, carried, frame_of, resolve_up, unit
from app.fabrication.section_shape import STEEL_G_CM3, Outline
from app.sketch3d.models import Vec, add, cross, dot, sub, times

USUAL_BEND = 3.0  # the radius of a bend when neither the choice nor the sketch has one, in depths of the section


@dataclass(frozen=True)
class JointChoice:
    """`ends`: "<member>:a", "<member>:b" (the start and end of its line), "<member>:on". `gap` None is the frame's."""

    ends: tuple[str, ...]
    kind: str
    order: tuple[str, ...] | None = None  # member ids
    radius: float | None = None
    gap: float | None = None


@dataclass(frozen=True)
class Joint:
    ends: tuple[str, ...]
    at: Vec
    kind: str
    order: tuple[str, ...] | None
    radius: float | None
    gap: float
    chosen: bool
    possible: tuple[str, ...]


@dataclass(frozen=True)
class Note:
    code: str
    message: str
    member_ids: tuple[str, ...]
    ends: tuple[str, ...] = ()


@dataclass(frozen=True)
class PieceSpec:
    """One body to be made. `frames`: of each straight part, `z` running from the piece's start to its end, `at` on the middle line. `start`
    and `end`: the middle line beside the meetings there; `corners` where it bends, sharp, with `radii`. A ring starts and ends in the middle
    of its first line and has no cuts."""

    id: str
    line_ids: tuple[str, ...]
    outline: Outline  # as the section has it; `mirrored` says how it stands in the frames
    mirrored: bool
    density: float | None
    frames: tuple[Frame, ...]
    start: Vec
    end: Vec
    corners: tuple[Vec, ...] = ()
    radii: tuple[float, ...] = ()
    start_cuts: tuple[Cut, ...] = ()
    end_cuts: tuple[Cut, ...] = ()
    is_ring: bool = False

    @property
    def profile(self) -> Outline:
        return self.outline.mirrored if self.mirrored else self.outline


@dataclass(frozen=True)
class Contact:
    """A meeting where the kernel has to look whether the pieces in `loose` touch another of `pieces` (places in the list of pieces, and for
    each whether it is its start, its end, or neither that is here)."""

    joint: int
    gap: float
    loose: tuple[tuple[int, str], ...]
    pieces: tuple[int, ...]


@dataclass
class Layout:
    pieces: list[PieceSpec] = field(default_factory=list)
    joints: list[Joint] = field(default_factory=list)
    notes: list[Note] = field(default_factory=list)
    ups: dict[str, Vec] = field(default_factory=dict)
    contacts: list[Contact] = field(default_factory=list)
    joint_at: dict[tuple[int, str], int] = field(default_factory=dict)  # (place of the piece, "start" or "end"): place of the joint


@dataclass
class _Leg:
    """A line in a run: `forward` if the run goes from its a to its b. `frame.at` is on the middle line."""

    line: int
    forward: bool
    frame: Frame


@dataclass
class _Run:
    """Lines bent into one piece; most have one leg. `first`: the line it is named after."""

    first: int
    legs: list[_Leg]
    corners: list[Vec]
    bends: list[_Bend]  # at the corners
    is_ring: bool

    @property
    def radii(self) -> list[float]:
        return [bend.radius for bend in self.bends]


@dataclass
class _Bend:
    meeting: int
    ends: tuple[tuple[int, str], tuple[int, str]]
    radius: float
    least: float  # it has to be more than this
    is_free: bool  # nobody gave a radius, so it can be made smaller


@dataclass
class _Place:
    """A meeting while it is worked out."""

    meeting: Meeting
    tokens: tuple[str, ...]
    choice: JointChoice | None
    gap: float
    bend: _Bend | None = None
    too_tight: bool = False


def lay_out(lines: Sequence[MemberLine], choices: Sequence[JointChoice] = (), gap: float = 0.0) -> Layout:
    """`lines` in the order of their sources, and in each source the order of its sketch."""
    return _LayingOut(lines, choices, gap).run()


class _LayingOut:
    def __init__(self, lines, choices, gap):
        self.lines: list[MemberLine] = [line for line in lines if line.length > NEAR]
        self.out = Layout()
        self.frames = []
        for line in self.lines:
            up, keep, turned_over = resolve_up(line)
            self.out.ups[line.id] = keep
            if turned_over:
                self._note("turned_over", "The line runs along the way this member stood up, so it stands the usual way", [line.id])
            self.frames.append(frame_of(line, up))
        self.usual, self.bigger = _orders(self.lines)
        self._passing: dict[int, list[int]] | None = None
        self.places = [self._place(meeting, choices, gap) for meeting in find_meetings(self.lines)]

    def _note(self, code: str, message: str, member_ids, ends=()) -> None:
        self.out.notes.append(Note(code, message, tuple(member_ids), tuple(ends)))

    def _place(self, meeting: Meeting, choices: Sequence[JointChoice], gap: float) -> _Place:
        tokens = [f"{self.lines[i].id}:{end}" for i, end in meeting.ends] + [f"{self.lines[i].id}:on" for i, _ in meeting.through]
        choice = choice_for(set(tokens), choices)
        return _Place(meeting, tuple(tokens), choice, choice.gap if choice and choice.gap is not None else gap)

    def run(self) -> Layout:
        self._find_bends()
        runs = self._runs()
        while self._make_room(runs):
            runs = self._runs()
        leg_of = {leg.line: (r, k) for r, run in enumerate(runs) for k, leg in enumerate(run.legs)}
        end_cuts: dict[tuple[int, str], tuple[int, tuple[Cut, ...]]] = {}
        splits: dict[int, list] = {}
        settled = []
        for index, place in enumerate(self.places):
            done = self._settle(place, runs, leg_of)
            settled.append(done)
            at = place.meeting.at
            for (line, end), cuts in zip(place.meeting.ends, done.ends):
                end_cuts[line, end] = index, tuple(cut.moved(at) for cut in cuts)
            for (line, _), pieces in zip(place.meeting.through, done.split):
                if pieces:
                    splits.setdefault(line, []).append((index, *(tuple(cut.moved(at) for cut in cuts) for cuts in pieces)))
        places_of = self._pieces(runs, end_cuts, splits)
        for index, (place, done) in enumerate(zip(self.places, settled)):
            self._answer(index, place, done, places_of)
        if len(self.lines) > 1:
            met = {line for place in self.places for line, _ in place.meeting.ends + place.meeting.through}
            for i, line in enumerate(self.lines):
                if i not in met:
                    self._note("member_touches_nothing", "This member meets no other", [line.id])
        return self.out

    # --- Bends

    def _find_bends(self) -> None:
        for index, place in enumerate(self.places):
            asked = self._asked(place)
            ends = [place.meeting.ends[i] for i in asked.ends] if asked else list(place.meeting.ends)
            if (asked is not None and asked.kind != "bend") or len(ends) != 2 or place.meeting.through:
                continue
            drawn = next((r for i, end in ends if (r := self.lines[i].bends["ab".index(end)])), None)
            if asked is None and drawn is None:
                continue
            bodies = [self._body(i, self.frames[i], self.lines[i].profile, place.meeting.at, end) for i, end in ends]
            if not self._one_piece(ends) or not can_bend(*bodies):
                continue
            radius = place.choice.radius if asked and place.choice.radius else drawn
            is_free = radius is None
            if is_free:
                radius = USUAL_BEND * _depth(*bodies)
                room = min(self.lines[i].length for i, _ in ends) / 2  # the other half is for a bend at the other end
                radius = min(radius, room / bend_tangent(1, times(bodies[0].out, -1), bodies[1].out))
            least = _tightest(*bodies)
            if radius <= least:
                place.too_tight = True
            else:
                place.bend = _Bend(index, tuple(ends), radius, least, is_free)

    def _one_piece(self, ends) -> bool:
        one, other = (self.lines[i] for i, _ in ends)
        return one is not other and one.outline.key == other.outline.key and one.density == other.density

    def _runs(self) -> list[_Run]:
        next_to = {}
        for index, place in enumerate(self.places):
            if place.bend:
                one, other = place.bend.ends
                next_to[one], next_to[other] = (other, index), (one, index)
        runs, seen = [], set()
        for first in range(len(self.lines)):
            if first in seen:
                continue
            run = _Run(first, [_Leg(first, True, self.frames[first])], [], [], False)
            seen.add(first)
            for onwards in (True, False):
                while True:
                    leg = run.legs[-1] if onwards else run.legs[0]
                    joined = next_to.get((leg.line, "b" if leg.forward == onwards else "a"))
                    if joined is None:
                        break
                    (line, end), index = joined
                    place = self.places[index]
                    corner, frame = self._carried(leg, line, end, place.meeting.at, onwards)
                    if line in seen:  # back at the start: a ring
                        run.is_ring = True
                        run.corners.append(corner)
                        run.bends.append(place.bend)
                        break
                    seen.add(line)
                    # Going on, the next line starts at the corner; going back, it ends there.
                    new = _Leg(line, (end == "a") == onwards, frame)
                    at = len(run.legs) if onwards else 0
                    run.legs.insert(at, new)
                    run.corners.insert(len(run.corners) if onwards else 0, corner)
                    run.bends.insert(len(run.bends) if onwards else 0, place.bend)
                if run.is_ring:
                    break
            runs.append(run)
        return runs

    def _carried(self, leg: _Leg, line: int, end: str, at: Vec, onwards: bool) -> tuple[Vec, Frame]:
        """The corner of the middle line, and the frame of the next line: turned with the bend."""
        away = self.lines[line].way if end == "a" else times(self.lines[line].way, -1)
        z = away if onwards else times(away, -1)
        out = times(leg.frame.z, -1 if onwards else 1)
        middle = _beside(leg.frame, at)
        n = unit(sub(out, away))
        corner = add(middle, times(out, dot(sub(at, middle), n) / dot(out, n)))
        return corner, carried(leg.frame, corner, z)

    def _make_room(self, runs: list[_Run]) -> bool:
        """Whether a bend had to change because it runs into another one, into a member that meets the line there, or past the end of its line.
        One without a given radius is made smaller; else it goes. First those that do not fit by themselves, so that a bend with much too
        large a radius does not cost its neighbour its own."""
        leg_of = {leg.line: (run, leg) for run in runs for leg in run.legs}
        shared = []
        for run in runs:
            if not run.corners:
                continue
            ends, count = self._run_ends(run), len(run.legs)
            each = [bend_tangent(1, run.legs[k].frame.z, run.legs[(k + 1) % count].frame.z) for k in range(len(run.bends))]  # per mm of radius
            for k, leg in enumerate(run.legs):
                before = (k - 1) % count if k > 0 or run.is_ring else None
                after = k if k < len(run.corners) else None
                start = run.corners[before] if before is not None else ends[0]
                finish = run.corners[after] if after is not None else ends[1]
                room = dot(sub(finish, start), leg.frame.z)
                here = [(c, sign) for c, sign in ((before, 1), (after, -1)) if c is not None]
                for c, sign in here:
                    alone = min(room, self._clear_from(leg_of, leg, run.corners[c], sign))
                    if run.bends[c].radius * each[c] > alone + 1e-6:
                        self._tighten(run.bends[c], alone / each[c])
                        return True
                if len(here) == 2:
                    shared.append((room, [(run.bends[c], each[c]) for c, _ in here]))
        # Two given radii first: a free one is not made smaller for a bend that then goes.
        for room, bends in sorted(shared, key=lambda one: any(bend.is_free for bend, _ in one[1])):
            used = [bend.radius * each for bend, each in bends]
            if sum(used) <= room + 1e-6:
                continue
            free = [k for k in (0, 1) if bends[k][0].is_free]
            k = max(free or (0, 1), key=lambda k: (round(used[k], 6), bends[k][0].meeting))
            left = max(room - used[1 - k], room / 2 if len(free) == 2 else 0)
            self._tighten(bends[k][0], left / bends[k][1])
            return True
        return False

    def _tighten(self, bend: _Bend, radius: float) -> None:
        if bend.is_free and radius > bend.least:
            bend.radius = radius
        else:
            self.places[bend.meeting].bend, self.places[bend.meeting].too_tight = None, True

    def _clear_from(self, leg_of, leg: _Leg, corner: Vec, sign: int) -> float:
        """How far from a corner along a leg (`sign`: 1 if the leg starts there, -1 if it ends there) the first member begins that meets it on
        the way: to those a bent part would be neither flat nor where they look for it."""
        nearest, z = math.inf, leg.frame.z
        own = self.lines[leg_of[leg.line][0].first].profile
        half = math.hypot(own.width, own.height) / 2
        for place in self.places:
            if not any(line == leg.line for line, _ in place.meeting.through):
                continue
            middle = _beside(leg.frame, place.meeting.at)
            for line, _ in place.meeting.ends + place.meeting.through:
                run, other = leg_of[line]
                way = other.frame.z
                across = sub(way, times(z, dot(way, z)))
                size = math.sqrt(dot(across, across))
                if line == leg.line or size < 0.05:
                    continue
                # Its section, moved along it to beside the middle of the leg; and what its slope adds within the depth of the leg.
                points = replace(other.frame, at=_beside(other.frame, place.meeting.at)).points(self.lines[run.first].profile.samples)
                aside = np.array(cross(z, way)) / size
                theirs, ours = points @ aside, replace(leg.frame, at=middle).points(own.samples) @ aside
                if theirs.min() > ours.max() + place.gap or ours.min() > theirs.max() + place.gap:
                    continue  # it passes beside
                far = (np.array(middle) - points) @ np.array(across) / (size * size)
                along = sign * ((points + far[:, None] * np.array(way) - np.array(corner)) @ np.array(z))
                nearest = min(nearest, float(along.min()) - half * abs(dot(way, z)) / size)
        return nearest

    def _run_ends(self, run: _Run) -> tuple[Vec, Vec]:
        """The middle line beside the free ends of its first and last line."""
        first, last = run.legs[0], run.legs[-1]
        a, b = self.lines[first.line], self.lines[last.line]
        return _beside(first.frame, a.a if first.forward else a.b), _beside(last.frame, b.b if last.forward else b.a)

    # --- Meetings

    def _asked(self, place: _Place) -> Asked | None:
        choice, meeting = place.choice, place.meeting
        if choice is None or choice.kind not in KINDS:
            return None
        named = set(choice.ends)
        ends = tuple(i for i in range(len(meeting.ends)) if place.tokens[i] in named)
        passing = tuple(i for i in range(len(meeting.through)) if place.tokens[len(meeting.ends) + i] in named)
        order: tuple[tuple[str, int], ...] = ()
        if choice.kind == "through":
            everyone = self._bigger_here(meeting) if passing and not ends else self._usual_here(meeting)
            here = [who for who in everyone if who[1] in (ends if who[0] == "end" else passing)]
            wanted = {member: k for k, member in reversed(list(enumerate(choice.order or ())))}
            order = tuple(sorted(here, key=lambda who: wanted.get(self._id_of(meeting, who), len(wanted))))
        return Asked(choice.kind, ends, passing, order)

    def _id_of(self, meeting: Meeting, who: tuple[str, int]) -> str:
        role, i = who
        return self.lines[(meeting.ends if role == "end" else meeting.through)[i][0]].id

    def _usual_here(self, meeting: Meeting) -> list[tuple[str, int]]:
        return self._sorted_here(meeting, self.usual)

    def _bigger_here(self, meeting: Meeting) -> list[tuple[str, int]]:
        return self._sorted_here(meeting, self.bigger)

    def _sorted_here(self, meeting: Meeting, rank: list[int]) -> list[tuple[str, int]]:
        everyone = [(rank[line], "end", i) for i, (line, _) in enumerate(meeting.ends)]
        everyone += [(rank[line], "on", i) for i, (line, _) in enumerate(meeting.through)]
        return [(role, i) for _, role, i in sorted(everyone)]

    def _body(self, line: int, frame: Frame, profile: Outline, at: Vec, end: str | None, bend: BentCope | None = None) -> Body:
        beside = replace(frame, at=sub(_beside(frame, at), at))
        way = self.lines[line].way
        out = frame.z if end is None else way if end == "a" else times(way, -1)
        return Body(profile, beside, out, end is not None, bend)

    def _settle(self, place: _Place, runs: list[_Run], leg_of) -> Settled:
        meeting, at = place.meeting, place.meeting.at
        bend = self._bent_cope(place, runs, leg_of) if place.bend else None

        def body(line: int, end: str | None) -> Body:
            run, k = leg_of[line]
            bent = bend if place.bend and (line, end) in place.bend.ends else None
            return self._body(line, runs[run].legs[k].frame, self.lines[runs[run].first].profile, at, end, bent)

        ends = [body(line, end) for line, end in meeting.ends]
        passing = [body(line, None) for line, _ in meeting.through]
        if place.bend:
            asked = Asked("bend", tuple(meeting.ends.index(end) for end in place.bend.ends), ())
        else:
            asked = self._asked(place)
            if asked is not None and asked.kind == "bend" and place.too_tight:
                asked = None
        usual = tuple(i for role, i in self._usual_here(meeting) if role == "end")
        one_piece = len(meeting.ends) == 2 and self._one_piece(meeting.ends)
        return settle(ends, passing, usual, tuple(self._bigger_here(meeting)), asked, place.gap, one_piece)

    def _bent_cope(self, place: _Place, runs: list[_Run], leg_of) -> BentCope:
        """The bent piece at its corner, for others to be cut around."""
        (one, end), (other, _) = place.bend.ends
        r, k = leg_of[one]
        run = runs[r]
        if (end == "b") != run.legs[k].forward:  # the corner is at the start of this leg, so it follows the other
            k = leg_of[other][1]
        before, after, corner = run.legs[k].frame, run.legs[(k + 1) % len(run.legs)].frame, sub(run.corners[k], place.meeting.at)
        outline = self.lines[run.first].profile
        more = bend_tangent(run.radii[k], before.z, after.z) + 3 * max(outline.width, outline.height)
        start = sub(corner, times(before.z, more))
        return BentCope(outline.filled, replace(before, at=start), corner, add(corner, times(after.z, more)), run.radii[k])

    # --- Pieces

    def _pieces(self, runs: list[_Run], end_cuts, splits) -> dict[tuple[int, str], list[tuple[int, str]]]:
        """Fills in the pieces. Gives back which are at each meeting: (place of the piece, "start", "end" or "") by (meeting, token)."""
        here: dict[tuple[int, str], list[tuple[int, str]]] = {}
        for run in runs:
            first = self.lines[run.first]
            # Where the run is cut, from its start: (leg, how far along it, the middle line there, meeting, cuts before, cuts after).
            stops = []
            for k, leg in enumerate(run.legs):
                for index, before, after in splits.get(leg.line, ()):
                    p = _beside(leg.frame, self.places[index].meeting.at)
                    stops.append((k, dot(sub(p, leg.frame.at), leg.frame.z), p, index, before, after))
            stops.sort(key=lambda stop: stop[:2])
            count = len(run.legs)
            if run.is_ring:
                if stops:
                    # Opened where it is first cut, and round to there again.
                    parts = list(zip(stops, stops[1:] + [(stops[0][0] + count, *stops[0][1:])]))
                else:
                    middle = _beside(run.legs[0].frame, times(add(first.a, first.b), 0.5))  # a ring starts with the line it is named after
                    parts = [((0, 0, middle, None, (), ()), (count, 0, middle, None, (), ()))]
            else:
                stops = [self._free_end(run, 0, end_cuts), *stops, self._free_end(run, -1, end_cuts)]
                parts = list(zip(stops, stops[1:]))
            for number, (start, end) in enumerate(parts, 1):
                legs = [run.legs[k % count] for k in range(start[0], end[0] + 1)]
                corners = range(start[0], end[0])
                place = len(self.out.pieces)
                self.out.pieces.append(
                    PieceSpec(
                        id=first.id if number == 1 else f"{first.id}_{number}",
                        line_ids=tuple(dict.fromkeys(self.lines[leg.line].id for leg in legs)),
                        outline=first.outline,
                        mirrored=first.mirror,
                        density=first.density,
                        frames=tuple(leg.frame for leg in legs),
                        start=start[2],
                        end=end[2],
                        corners=tuple(run.corners[k % count] for k in corners),
                        radii=tuple(run.radii[k % count] for k in corners),
                        start_cuts=start[5],
                        end_cuts=end[4],
                        is_ring=run.is_ring and not stops,
                    )
                )
                for (k, _, _, index, _, _), side in ((start, "start"), (end, "end")):
                    if index is not None:
                        here.setdefault((index, run.legs[k % count].line), []).append((place, side))
                        self.out.joint_at[place, side] = index
                for leg in legs:
                    for index in self._passes(leg.line):
                        p = _beside(leg.frame, self.places[index].meeting.at)
                        if (run.is_ring and not stops) or (leg is not legs[0] or dot(sub(p, start[2]), leg.frame.z) > NEAR) and (
                            leg is not legs[-1] or dot(sub(end[2], p), leg.frame.z) > NEAR
                        ):
                            here.setdefault((index, leg.line), []).append((place, ""))
        return here

    def _passes(self, line: int) -> list[int]:
        """The meetings along the line, and those where it is bent."""
        if self._passing is None:
            self._passing = {}
            for index, place in enumerate(self.places):
                bent = place.bend.ends if place.bend else ()
                for i, _ in (*place.meeting.through, *bent):
                    self._passing.setdefault(i, []).append(index)
        return self._passing.get(line, [])

    def _free_end(self, run: _Run, k: int, end_cuts):
        leg = run.legs[k]
        line = self.lines[leg.line]
        end = "a" if leg.forward == (k == 0) else "b"
        point = line.a if end == "a" else line.b
        index, cuts = end_cuts.get((leg.line, end), (None, ()))
        middle = _beside(leg.frame, point)
        if index is None:
            cuts = (Plane(middle, line.way if end == "b" else times(line.way, -1), "square"),)
        k = k % len(run.legs)
        return k, dot(sub(middle, leg.frame.at), leg.frame.z), middle, index, cuts, cuts

    # --- What is said about it

    def _answer(self, index: int, place: _Place, done: Settled, places_of) -> None:
        meeting = place.meeting
        order = tuple(dict.fromkeys(self._id_of(meeting, who) for who in done.order)) if done.kind == "through" else None
        fell_back = done.fell_back or (place.too_tight and place.choice is not None and place.choice.kind == "bend")
        chosen = place.choice is not None and place.choice.kind in KINDS and not fell_back
        possible = done.possible
        if place.too_tight:
            possible = tuple(kind for kind in possible if kind != "bend")
        radius = place.bend.radius if place.bend else None
        self.out.joints.append(Joint(place.tokens, meeting.at, done.kind, order, radius, place.gap, chosen, possible))
        ids = tuple(dict.fromkeys(token.rsplit(":", 1)[0] for token in place.tokens))
        if place.too_tight:
            self._note("bend_too_tight", "There is no room for this bend: a line is too short, another member meets it where it curves, or the section is too deep", ids, place.tokens)
        if fell_back:
            self._note("joint_fell_back", f"A {place.choice.kind} joint is not possible here any more", ids, place.tokens)
        for role, i, *_ in sorted(done.sharp):
            token = place.tokens[i if role == "end" else len(meeting.ends) + i]
            message = "Under 20 degrees between these members: this end comes to a very long point"
            self._note("sharp_corner", message, [token.rsplit(":", 1)[0]], [token])
        if not done.loose:
            return
        at_line = {line: places_of.get((index, line), []) for line, _ in meeting.ends + meeting.through}
        loose = []
        for role, i, *part in done.loose:
            pieces = at_line[(meeting.ends if role == "end" else meeting.through)[i][0]]
            # A member cut in two has the piece that ends here first, the one that starts here second.
            loose += [piece for piece in pieces if not part or piece[1] == ("end", "start")[part[0]]]
        everyone = tuple(dict.fromkeys(place for pieces in at_line.values() for place, _ in pieces))
        self.out.contacts.append(Contact(index, place.gap, tuple(dict.fromkeys(loose)), everyone))


# --- Small things --------------------------------------------------------------------------------------------------------------------------


def choice_for(here: set[str], choices: Sequence[JointChoice]) -> JointChoice | None:
    """The one with the most of its ends here, two at least; then the larger share of its own ends; then the earlier."""
    best, best_rank = None, (1, 0.0)
    for choice in choices:
        named = set(choice.ends)
        count = len(named & here)
        rank = (count, count / len(named) if named else 0.0)
        if count >= 2 and rank > best_rank:
            best, best_rank = choice, rank
    return best


def _orders(lines: list[MemberLine]) -> tuple[list[int], list[int]]:
    """The rank of each member in the usual order (upright, bigger, longer, then as they come), and with bigger before upright."""
    weights = [line.outline.area * (line.density or STEEL_G_CM3) for line in lines]
    big = [(-round(line.outline.width * line.outline.height, 3), -round(weight, 3)) for line, weight in zip(lines, weights)]
    usual = [(not line.is_upright, *big[i], -round(line.length, 2), i) for i, line in enumerate(lines)]
    ranks = []
    for keys in (usual, [(*big[i], usual[i]) for i in range(len(lines))]):
        rank = [0] * len(lines)
        for k, i in enumerate(sorted(range(len(lines)), key=lambda i: keys[i])):
            rank[i] = k
        ranks.append(rank)
    return ranks[0], ranks[1]


def _beside(frame: Frame, point: Vec) -> Vec:
    """The middle line of the section, level with a point."""
    return add(frame.at, times(frame.z, dot(sub(point, frame.at), frame.z)))


def _towards(e: Body, x: Body) -> tuple[float, float]:
    """The way the bend's centre lies, in the section of `e`."""
    way = unit(sub(x.out, times(e.out, dot(x.out, e.out))))
    return dot(way, e.frame.x), dot(way, e.frame.y)


def _tightest(e: Body, x: Body) -> float:
    """The radius at which the inside of the bend has none left."""
    return e.outline.support(*_towards(e, x)) + NEAR


def _depth(e: Body, x: Body) -> float:
    wx, wy = _towards(e, x)
    return e.outline.support(wx, wy) + e.outline.support(-wx, -wy)


def bend_tangent(radius: float, z1: Vec, z2: Vec) -> float:
    """How far from the sharp corner a bend begins, for two lines that run on into each other."""
    return radius * math.tan(math.acos(max(-1.0, min(1.0, dot(z1, z2)))) / 2)
