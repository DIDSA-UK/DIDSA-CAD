"""Fabrications in a Part (docs/fabrications-scope.md, section 4): from the sources of a `FabricationFeature` to lines, and from those to the
frame `app.fabrication` builds. The HTTP calls are in `fabrication_routes`.

`made_frame` is the one way to a frame, for a rebuild and for an answer; what is asked twice is worked out once. It never fails for a line that
is gone: its member is left out, and `Read.lost` says why."""

from __future__ import annotations

import dataclasses
import hashlib
import logging
import math
from dataclasses import dataclass, field
from functools import lru_cache
from typing import Collection, Iterator, Mapping

import numpy as np
from fastapi import HTTPException
from OCC.Core.BRepAdaptor import BRepAdaptor_Curve
from OCC.Core.GeomAbs import GeomAbs_Line
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Shape, topods

from app.document.create_plane import resolve_sketch_basis
from app.document.extrude import _unify_same_domain, resolve_subshape_from_bodies
from app.document.graph import base_feature_id, build_feature_graph, sketch_feature_id_for_sketch
from app.document.models import FabricationFeature, Feature, MaterialAssignment, Part, Produces, Sketch3DFeature, SketchFeature, SketchOrEdgeRef, SubShapeRef
from app.document.sketch_3d import resolved_sketch_3d
from app.document.subshape_identity import find_refs, iter_subshape_refs
from app.fabrication.build import BUILD_ERRORS, Fabrication, build_frame
from app.fabrication.cache import Cache
from app.fabrication.layout import JointChoice, Note
from app.fabrication.placement import NEAR, MemberLine, default_up, resolve_up, unit
from app.fabrication.state import FabricationState, MemberChoice, Source, UsedSection
from app.sketch.models import Line, Sketch
from app.sketch.store import all_sketches
from app.sketch3d.models import Vec, dot, sub

logger = logging.getLogger(__name__)

Bodies = Mapping[str, TopoDS_Shape]

# Why the line of a source is not there. The first two are what the reports of other Features call them.
LINE_MISSING, SKETCH_MISSING, NO_PLACE, CONSTRUCTION = "line_missing", "sketch_missing", "sketch_has_no_place", "construction"
EDGE_LOST, NOT_STRAIGHT, NO_LENGTH = "edge_lost", "not_straight", "no_length"
FAILED = "not_built"
_SAME_WAY = 1e-6  # between two directions, as lengths of one
_LOST_WORDS = {
    LINE_MISSING: "Its line is gone, so this member is left out",
    SKETCH_MISSING: "The sketch it is taken from is gone, so its members are left out",
    NO_PLACE: "The plane of its sketch is gone, so its members are left out",
    CONSTRUCTION: "Its line is a construction line now, so this member is left out",
    EDGE_LOST: "Its edge is gone, so this member is left out",
    NOT_STRAIGHT: "Its edge is not straight any more, so this member is left out",
    NO_LENGTH: "Its line has no length, so this member is left out",
}


# --- Ids -----------------------------------------------------------------------------------------------------------------------------------


@lru_cache(maxsize=4096)
def member_id(of: str) -> str:
    """`of`: "<sketch feature id>/<line id>", or the id of its source for the edge of a body."""
    return "m" + hashlib.sha1(of.encode()).hexdigest()[:12]


def steady_line_id(sketch: Sketch, line_id: str) -> str:
    """The id of a pattern copy with its row and column for its number (`<pattern>#<i>,<j>#<line>`), which would mean another copy once the
    pattern's second count changes (`Sketch._expand_pattern_instance`). Any other id as it is."""
    pattern_id, _, rest = line_id.partition("#")
    number, _, copied = rest.partition("#")
    pattern = sketch.pattern_instances.get(pattern_id)
    if pattern is None or not copied or not number.isdecimal():
        return line_id
    row, column = divmod(int(number), max(pattern.count_2, 1))
    return f"{pattern_id}#{row},{column}#{copied}"


def named_copies(state: FabricationState) -> set[str]:
    """The pattern and mirror copies that its sources name."""
    of_lines = {s.line.sketch_entity_ref.entity_id for s in state.sources if s.line is not None and s.line.sketch_entity_ref is not None}
    return {line_id for line_id in of_lines.union(*(s.excepted for s in state.sources)) if "#" in line_id}


def with_steady_ids(part: Part, state: FabricationState, known: Collection[str] = ()) -> FabricationState:
    """`state` as it is stored: every pattern copy it names by row and column, and a copy that lies on another line by that line, which is the
    one that has a member. Those in `known` stay: the two may have been apart when such a one was named."""
    twins: dict[str, dict[str, str]] = {}

    def on_its_line(sketch: Sketch, line_id: str) -> str:
        line_id = steady_line_id(sketch, line_id)
        if "#" not in line_id or line_id in known:
            return line_id
        if sketch.id not in twins:
            twins[sketch.id] = _twins(sketch.expand_pattern_and_mirror_instances())
        return twins[sketch.id].get(line_id, line_id)

    def steady(source: Source) -> Source:
        ref = source.line.sketch_entity_ref if source.line is not None else None
        feature = part.get_feature(source.sketch_feature_id) if source.sketch_feature_id is not None else None
        sketch = all_sketches().get(ref.sketch_id if ref is not None else getattr(feature, "sketch_id", None))
        if sketch is None:
            return source
        if ref is not None:
            line = dataclasses.replace(ref, entity_id=on_its_line(sketch, ref.entity_id))
            return dataclasses.replace(source, line=SketchOrEdgeRef(sketch_entity_ref=line))
        return dataclasses.replace(source, excepted=tuple(dict.fromkeys(on_its_line(sketch, line_id) for line_id in source.excepted)))

    return dataclasses.replace(state, sources=tuple(steady(source) for source in state.sources))


# --- The lines of one sketch ----------------------------------------------------------------------------------------------------------------


def _drawn_lines(sketch: Sketch) -> Iterator[tuple[str, Line, bool]]:
    """The straight lines of a 2D sketch with its patterns and mirrors, by steady id, in its order; whether each is a construction line.
    `sketch` is expanded already. Reference lines (projected, or along an axis) are no lines of the sketch."""
    for line_id, line in sketch.entities.items():
        if isinstance(line, Line) and line_id not in sketch.reference_ids:
            yield steady_line_id(sketch, line_id), line, line.construction


@dataclass(frozen=True)
class _SketchLines:
    """`ends` of the lines that can be members. `bends`: the radius at each end. `twins`: `_twins`."""

    ends: dict[str, tuple[Vec, Vec]]
    construction: frozenset[str]
    bends: dict[str, tuple[float | None, float | None]] = field(default_factory=dict)
    twins: dict[str, str] = field(default_factory=dict)

    @property
    def everyone(self) -> tuple[tuple[Vec, Vec], ...]:
        return tuple(self.ends.values())


def _read_sketch(part: Part, feature_id: str | None, bodies: Bodies, excluded: frozenset[str]) -> _SketchLines | str:
    """Its lines in space, or why there are none."""
    feature = part.get_feature(feature_id) if feature_id is not None else None
    if isinstance(feature, Sketch3DFeature):
        solved = resolved_sketch_3d(part, feature, bodies, excluded)
        places, state = solved.places(), solved.answer.state
        radius = {bend.point_id: bend.radius for bend in state.bends}
        lines = [line for line in state.lines if not line.construction]
        return _SketchLines(
            {line.id: (places[line.a], places[line.b]) for line in lines},
            frozenset(line.id for line in state.lines if line.construction),
            {line.id: (radius.get(line.a), radius.get(line.b)) for line in lines},
        )
    sketch = all_sketches().get(feature.sketch_id) if isinstance(feature, SketchFeature) else None
    if sketch is None:
        return SKETCH_MISSING
    try:
        basis = resolve_sketch_basis(part, feature, bodies, excluded)
    except (HTTPException, RuntimeError):  # RuntimeError: OCCT. The plane it is on is gone.
        return NO_PLACE
    expanded = sketch.expand_pattern_and_mirror_instances()

    def at(point_id: str) -> Vec:
        point = expanded.points[point_id]
        return tuple(basis.origin[k] + point.x * basis.x_axis[k] + point.y * basis.y_axis[k] for k in range(3))

    lines = list(_drawn_lines(expanded))
    ends = {line_id: (at(line.start_point_id), at(line.end_point_id)) for line_id, line, construction in lines if not construction}
    return _SketchLines(ends, frozenset(line_id for line_id, _, construction in lines if construction), twins=_twins(expanded))


def _twins(expanded: Sketch) -> dict[str, str]:
    """Each pattern or mirror copy that lies on another line (a post on the mirror line), and that other one. A whole sketch has one member
    there, the other one's. Two lines that were drawn on each other are two."""
    lines = [(line_id, line) for line_id, line, construction in _drawn_lines(expanded) if not construction]
    if not any("#" in line_id for line_id, _ in lines):
        return {}
    points = expanded.points
    ends = np.array([[(points[i].x, points[i].y) for i in (line.start_point_id, line.end_point_id)] for _, line in lines])
    twins: dict[str, str] = {}
    for n, (line_id, _) in enumerate(lines):
        if "#" in line_id:
            apart = [np.linalg.norm(ends[:n] - way_round, axis=2).max(axis=1) for way_round in (ends[n], ends[n][::-1])]
            others = (lines[i][0] for i in np.flatnonzero(np.minimum(*apart) <= NEAR))
            if (other := next((i for i in others if i not in twins), None)) is not None:
                twins[line_id] = other
    return twins


def _edge_ends(bodies: Bodies, ref: SubShapeRef, stored: Vec | None) -> tuple[Vec, Vec] | str:
    """`stored`: which way it ran when it was taken."""
    try:
        curve = BRepAdaptor_Curve(topods.Edge(resolve_subshape_from_bodies(bodies, ref)))
        if curve.GetType() != GeomAbs_Line:
            return NOT_STRAIGHT
        ends = [(p.X(), p.Y(), p.Z()) for p in (curve.Value(curve.FirstParameter()), curve.Value(curve.LastParameter()))]
    except (HTTPException, RuntimeError):
        return EDGE_LOST
    # Which end is the start is told by where they are: the kernel may turn an edge round when the body is built another way. By the longest side
    # alone, an edge that comes to lean the other way more would turn round, and with it its section and the joints chosen for its ends.
    way = sub(ends[1], ends[0])
    along = dot(way, stored) if stored is not None else 0.0
    if abs(along) <= _SAME_WAY * math.dist(*ends):  # square to it, where a rounding error would decide
        along = way[max(range(3), key=lambda k: round(abs(way[k]), 6))]
    return (ends[0], ends[1]) if along > 0 else (ends[1], ends[0])


def with_ways(state: FabricationState, stored: FabricationState, bodies: Bodies) -> FabricationState:
    """`state` with the way each edge has now. A source goes on from the stored one, so that an edge can turn right round in steps, unless the
    one that is sent lies closer along the edge: that is Undo, after the edge has been turned back."""
    ways = {source.id: source.way for source in stored.sources if source.way is not None}

    def going_on(source: Source) -> Source:
        had, sent = ways.get(source.id), source.way
        if had is None or had == sent:
            return source
        ends = _edge_ends(bodies, source.line.edge_ref, None) if sent is not None else EDGE_LOST
        if not isinstance(ends, str) and abs(dot(unit(sent), sub(*ends))) > abs(dot(unit(had), sub(*ends))):
            return source
        return dataclasses.replace(source, way=had)

    return dataclasses.replace(state, sources=tuple(going_on(s) if s.line is not None and s.line.edge_ref is not None else s for s in state.sources))


# --- All the lines of a fabrication ----------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Read:
    """`lines` in the order `build_frame` wants: by source, then as in the sketch. `source_of`, `section_of` by member id. `lost`: (place of the
    source, the member if it is one line, why). `unsaved_way`: by id of the source, the way of an edge where the state has
    none, or another by now."""

    lines: list[MemberLine]
    source_of: dict[str, Source]
    section_of: dict[str, UsedSection]
    lost: list[tuple[int, str | None, str]]
    unsaved_up: frozenset[str]  # members whose `up` is the default, worked out now: the state has none
    unsaved_way: dict[str, Vec] = field(default_factory=dict)

    def with_ups(self, state: FabricationState) -> FabricationState:
        """`state` with the `up` of every member that is here, and the way of every edge."""
        if self.unsaved_way:
            sources = tuple(dataclasses.replace(s, way=self.unsaved_way.get(s.id, s.way)) for s in state.sources)
            state = dataclasses.replace(state, sources=sources)
        ups = {line.id: line.up for line in self.lines if line.id in self.unsaved_up}
        added = {member: dataclasses.replace(state.members.get(member) or MemberChoice(), up=up) for member, up in ups.items()}
        return dataclasses.replace(state, members={**state.members, **added}) if added else state

    @property
    def notes(self) -> list[Note]:
        return [Note("line_lost", _LOST_WORDS[why], (member,) if member is not None else ()) for _, member, why in self.lost]


def _sketch_of_line(part: Part, ref: SketchOrEdgeRef) -> tuple[str | None, str]:
    """The Feature of the sketch a line is in, and the id of the line there."""
    if ref.sketch_3d_ref is not None:
        return ref.sketch_3d_ref.feature_id, ref.sketch_3d_ref.entity_id
    flat = ref.sketch_entity_ref
    sketch = all_sketches().get(flat.sketch_id)
    return sketch_feature_id_for_sketch(part, flat.sketch_id), steady_line_id(sketch, flat.entity_id) if sketch is not None else flat.entity_id


def read_lines(part: Part, state: FabricationState, bodies: Bodies, excluded: frozenset[str]) -> Read:
    """`bodies`: those before the fabrication."""
    sketches: dict[str | None, _SketchLines | str] = {}
    found: dict[str, tuple[int, tuple[Vec, Vec], tuple, _SketchLines | None]] = {}
    of_edge: dict[SubShapeRef, str] = {}
    twins: dict[str, str] = {}  # `_twins`, by member
    ways: dict[str, Vec] = {}
    lost: list[tuple[int, str | None, str]] = []

    def sketch(feature_id: str | None) -> _SketchLines | str:
        if feature_id not in sketches:
            sketches[feature_id] = _read_sketch(part, feature_id, bodies, excluded)
        return sketches[feature_id]

    def take(index: int, member: str, ends: tuple[Vec, Vec], bends=(None, None), of: _SketchLines | None = None) -> None:
        if math.dist(*ends) <= NEAR:
            lost.append((index, member, NO_LENGTH))
            return
        found.pop(member, None)  # taken twice, the later source wins, and gives it its place
        found[member] = (index, ends, bends, of)

    for index, source in enumerate(state.sources):
        if source.line is None:
            lines = sketch(source.sketch_feature_id)
            if isinstance(lines, str):
                lost.append((index, None, lines))
                continue
            left_out = {*source.excepted, *lines.twins}
            for line_id, ends in lines.ends.items():
                if line_id not in left_out:
                    take(index, member_id(f"{source.sketch_feature_id}/{line_id}"), ends, lines.bends.get(line_id, (None, None)), lines)
        elif (edge := source.line.edge_ref) is not None:
            member, ends = member_id(source.id), _edge_ends(bodies, edge, source.way)
            if isinstance(ends, str):
                lost.append((index, member, ends))
                continue
            found.pop(of_edge.get(edge), None)
            of_edge[edge] = member
            if math.dist(*ends) > NEAR:
                way = unit(sub(ends[1], ends[0]))
                if source.way is None or math.dist(way, source.way) > _SAME_WAY:
                    ways[source.id] = way
            take(index, member, ends)
        else:
            feature_id, line_id = _sketch_of_line(part, source.line)
            member, lines = member_id(f"{feature_id}/{line_id}"), sketch(feature_id)
            if isinstance(lines, str) or line_id not in lines.ends:
                why = lines if isinstance(lines, str) else CONSTRUCTION if line_id in lines.construction else LINE_MISSING
                lost.append((index, member, why))
                continue
            if line_id in lines.twins:
                twins[member] = member_id(f"{feature_id}/{lines.twins[line_id]}")
            take(index, member, lines.ends[line_id], lines.bends.get(line_id, (None, None)), lines)

    last: dict[str, str] = {}
    for copy, other in twins.items():
        found.pop(copy if other in found else last.get(other), None)
        last[other] = copy
    made, source_of, section_of, unsaved = [], {}, {}, set()
    for member, (index, ends, bends, of) in found.items():
        source = state.sources[index]
        choice = state.members.get(member) or MemberChoice()
        used = state.used(choice.section or source.section)
        outline = used.section.drawn
        # "origin" is a place in a section the user drew; in any other the line runs in the middle.
        anchor = 5 if choice.anchor == "origin" and outline.origin is None else choice.anchor
        source_of[member], section_of[member] = source, used
        everyone = of.everyone if of is not None else ()
        up = choice.up
        if up is None:
            unsaved.add(member)
            up = default_up(*ends, everyone)
        made.append(
            MemberLine(
                member,
                *ends,
                outline,
                used.material.density_g_cm3 if used.material is not None else None,
                up,
                choice.turn,
                choice.mirror,
                anchor,
                choice.shift,
                bends,
                everyone,
            )
        )
    return Read(made, source_of, section_of, lost, frozenset(unsaved), ways)


# --- The frame -----------------------------------------------------------------------------------------------------------------------------


# Frames that were built, so that the answer to a change and the rebuild after it are one piece of work.
_frames = Cache(128)  # more than the fabrications of one Part, which the cut list goes through for every answer


def _built(lines: list[MemberLine], choices: tuple[JointChoice, ...], gap: float) -> Fabrication:
    # All that `build_frame` looks at; the rest of a line's sketch only through the `up` it gives.
    of_line = lambda line: (
        *(line.id, line.a, line.b, line.outline.key, line.density, resolve_up(line), line.turn, line.mirror),
        *(line.outline.anchor(line.anchor), line.shift, line.bends),
    )
    try:
        key = (tuple(of_line(line) for line in lines), choices, gap)
        frame = _frames.get(key)
        return frame if frame is not None else _frames.put(key, build_frame(lines, choices, gap))
    except BUILD_ERRORS:
        # Nobody could open the Part, or put the choice right that did it, if every answer about the Part failed.
        logger.exception("A fabrication could not be built")
        return Fabrication([], [], [Note(FAILED, "This frame could not be built", ())], {})


def made_frame(part: Part, state: FabricationState, bodies: Bodies, excluded: frozenset[str] = frozenset()) -> tuple[Read, Fabrication]:
    """`bodies`: those before the fabrication. Change nothing in the frame: others hold it too."""
    read = read_lines(part, state, bodies, excluded)
    return read, _built(read.lines, state.joints, state.gap)


_whole = Cache(1024)


def _with_whole_faces(shape: TopoDS_Shape) -> TopoDS_Shape:
    """`shape` as every body of a Part is, with faces that lie in one another made one (the straight and the bent part of a tube's flat side).
    Once for each shape that members share, not once each: it is slow, and they would no longer share it, nor its mesh."""
    place = shape.Location()
    alone = shape.Located(TopLoc_Location())
    whole = _whole.get(alone)
    if whole is None:
        whole = _whole.put(alone, _unify_same_domain(alone))
    return whole.Moved(place)


def add_members_to_bodies(part: Part, feature: FabricationFeature, bodies: dict[str, TopoDS_Shape], excluded: frozenset[str]) -> None:
    _, frame = made_frame(part, feature.state, bodies, excluded)
    for member in frame.members:
        bodies[body_id_of(feature.id, member.id)] = _with_whole_faces(member.shape)


def body_id_of(feature_id: str, member: str) -> str:
    return f"{feature_id}#{member}"


# --- What a member's body is made of ---------------------------------------------------------------------------------------------------------


def section_of_body(part: Part, body_id: str) -> UsedSection | None:
    """The section of the member that `body_id` is, or is a piece of. Nothing is built."""
    feature = part.get_feature(base_feature_id(body_id))
    if not isinstance(feature, FabricationFeature):
        return None
    member = _member_of(body_id)
    state = feature.state
    choice = state.members.get(member)
    if choice is not None and choice.section is not None:
        return state.used(choice.section)
    keys = {source.section for source in state.sources}
    if len(keys) == 1:
        return state.used(*keys)
    for source in reversed(state.sources):
        if member in members_of(part, source):
            return state.used(source.section)
    return None


def members_of(part: Part, source: Source) -> set[str]:
    """The members it has when all is well. Told without a place for any of them, so also of a sketch whose plane is gone."""
    if source.line is not None:
        if source.line.edge_ref is not None:
            return {member_id(source.id)}
        return {member_id("/".join(map(str, _sketch_of_line(part, source.line))))}
    feature = part.get_feature(source.sketch_feature_id)
    if isinstance(feature, Sketch3DFeature):
        line_ids = [line.id for line in feature.state.lines if not line.construction]
    else:
        sketch = all_sketches().get(getattr(feature, "sketch_id", None))
        drawn = _drawn_lines(sketch.expand_pattern_and_mirror_instances()) if sketch is not None else ()
        line_ids = [line_id for line_id, _, construction in drawn if not construction]
    return {member_id(f"{source.sketch_feature_id}/{line_id}") for line_id in line_ids if line_id not in source.excepted}


def section_material(part: Part, body_id: str) -> MaterialAssignment | None:
    used = section_of_body(part, body_id)
    return used.material if used is not None else None


def body_name(part: Part, body_id: str) -> str | None:
    """The name of its section, for a member of a fabrication."""
    used = section_of_body(part, body_id)
    return used.section.name if used is not None else None


# --- What a delete takes with it -------------------------------------------------------------------------------------------------------------


def deleted_with(part: Part, feature_id: str) -> set[str]:
    """What goes when `feature_id` is deleted: it and its `transitive_dependents`, but for a fabrication that also has lines of something else.
    That one keeps its other members, their joints and all that was chosen for them, and reports what it has lost, as when a line is deleted:
    there is no Undo for a deleted Feature. Lines lost earlier count as something else, so that two deletes in a row take no more than was said
    of each. What is made on the members that do go (a plane on a face, a hole in them alone) goes too: a sketch without its plane would stop the
    whole Part."""
    nodes = {node.id: node.depends_on for node in build_feature_graph(part)}
    if feature_id not in nodes:
        return set()
    frames = {feature.id: feature.state.sources for feature in part.features if isinstance(feature, FabricationFeature)}
    makers = {f.id for f in part.features if f.produces not in (Produces.SKETCH, Produces.PLANE)}
    lost: dict[str, set[str]] = {}  # by fabrication that stays
    gone: set[str] = set()
    more = {feature_id}
    while more:
        gone |= more
        frames = {frame: sources for frame, sources in frames.items() if frame not in gone}
        before = None
        while before != lost:  # a frame may have a source on an edge of a member of another
            before = lost
            lost = {frame: set().union(*(members_of(part, s) for s in sources if _is_taken(part, s, gone, before))) for frame, sources in frames.items()}
        more = set()
        for node, needs in nodes.items():
            if node in gone:
                continue
            if node in frames:
                goes = bool(frames[node]) and all(_is_taken(part, source, gone, lost) for source in frames[node])
            else:
                goes = not gone.isdisjoint(needs) or (any(lost.get(of) for of in needs) and _is_made_on(part.get_feature(node), lost, makers))
            if goes:
                more.add(node)
    return gone


def _is_taken(part: Part, source: Source, gone: set[str], lost: Mapping[str, set[str]]) -> bool:
    """Whether the line or sketch of `source` is in what goes. Not if it was lost before."""
    if source.line is None:
        return source.sketch_feature_id in gone
    if (edge := source.line.edge_ref) is not None:
        return base_feature_id(edge.body_id) in gone or _is_lost(edge.body_id, lost)
    return _sketch_of_line(part, source.line)[0] in gone


def _is_lost(body_id: str, lost: Mapping[str, set[str]]) -> bool:
    return _member_of(body_id) in lost.get(base_feature_id(body_id), ())


def _is_made_on(feature: Feature, lost: Mapping[str, set[str]], makers: set[str]) -> bool:
    """Whether it has a face, edge or corner of a member in `lost` (by fabrication), or works on such members only. `makers`: all that make bodies."""
    if any(_is_lost(ref.body_id, lost) for _, ref in iter_subshape_refs(feature)):
        return True
    bodies = {text for _, text in find_refs(feature, str) if text != feature.id and base_feature_id(text) in makers}
    return bool(bodies) and all(_is_lost(body_id, lost) for body_id in bodies)


def _member_of(body_id: str) -> str:
    """The member that a body is, or is a piece of: `<feature>#<member>_2`, `<feature>#<member>#0`."""
    return body_id.partition("#")[2].partition("#")[0].partition("_")[0]
