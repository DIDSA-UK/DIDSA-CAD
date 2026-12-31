"""The solids of a frame (docs/fabrications-worker-briefs.md, brief A). `build_frame` takes lines, choices and a gap, and gives for each piece
its body, length, volume, mass and ends, the joints, and the warnings.

**Pieces that are the same are built once.** Before anything is built, each piece is written down in a frame of its own (`_canonical`): its
section, how long it is, and its cuts, of a cope the outline and place of what it is made by. That is the build key. Of all the ways a section
can lie on itself, and the two ways round, the least is taken, so the four legs of a table are one shape, placed four times with `Moved`: the
copies share it, and so its mesh. The key is for building only; `Member.shape_key` says which finished pieces are alike.

**What fails still gives a frame.** A cope the kernel cannot make becomes a flat cut, and one that then touches nothing is told of."""

from __future__ import annotations

import logging
import math
from dataclasses import dataclass, field, replace
from functools import cached_property
from typing import Sequence

import numpy as np
from OCC.Core.Bnd import Bnd_Box
from OCC.Core.BOPAlgo import BOPAlgo_GlueFull
from OCC.Core.BRepAdaptor import BRepAdaptor_Surface
from OCC.Core.BRepAlgoAPI import BRepAlgoAPI_Cut, BRepAlgoAPI_Fuse
from OCC.Core.BRepBndLib import brepbndlib
from OCC.Core.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCC.Core.BRepCheck import BRepCheck_Analyzer
from OCC.Core.BRepClass3d import BRepClass3d_SolidClassifier
from OCC.Core.BRepExtrema import BRepExtrema_DistShapeShape
from OCC.Core.BRepGProp import brepgprop
from OCC.Core.BRepPrimAPI import BRepPrimAPI_MakePrism, BRepPrimAPI_MakeRevol
from OCC.Core.gp import gp_Ax1, gp_Ax3, gp_Dir, gp_Pln, gp_Pnt, gp_Trsf, gp_Vec
from OCC.Core.GeomAbs import GeomAbs_Cylinder
from OCC.Core.GProp import GProp_GProps
from OCC.Core.TopAbs import TopAbs_FACE, TopAbs_IN, TopAbs_SOLID
from OCC.Core.TopExp import TopExp_Explorer
from OCC.Core.TopLoc import TopLoc_Location
from OCC.Core.TopoDS import TopoDS_Shape
from OCC.Core.TopTools import TopTools_ListOfShape

from app.fabrication.cache import Cache
from app.fabrication.joints import BentCope, Cope, Cut, Plane, starts_at, starts_at_cope, wall_points
from app.fabrication.layout import Joint, JointChoice, Layout, Note, PieceSpec, bend_tangent, lay_out
from app.fabrication.placement import NEAR, Frame, MemberLine, carried
from app.fabrication.section_shape import Circle, Outline
from app.fabrication.shape_key import leans, shape_key, tip
from app.sketch3d.models import Vec, add, cross, dot, norm, sub, times

logger = logging.getLogger(__name__)

_MOST_PIECES = 1024  # built pieces kept
BUILD_ERRORS = (RuntimeError, ArithmeticError, ValueError)  # what building can raise; RuntimeError: OCCT
_MARGIN = 2.0  # mm that a cutting block stands out all round


# --- What comes out ------------------------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class End:
    """`angle_deg`: how far the cut is from square. `plane_deg`: which way it leans, as the direction round the section (from its x towards its
    y) in which the piece is longest; 0 for a square one. Of a cope, those of the member it goes round. `cut`: `square`, `mitre` (one sloping
    plane, whatever the joint), `cope`, or `compound` (several cuts, with the angle of the steepest)."""

    angle_deg: float
    plane_deg: float
    cut: str

    @property
    def is_plain(self) -> bool:
        """One saw cut."""
        return self.cut in ("square", "mitre")


@dataclass(frozen=True)
class Member:
    """One body. `start` and `end` are on the middle line of the section, beside the ends of its line (or where it is cut in two). `length` is
    tip to tip, along the middle line if it is bent. `mass` in kg, None without a density."""

    id: str
    line_ids: tuple[str, ...]
    shape: TopoDS_Shape
    start: Vec
    end: Vec
    length: float
    volume: float
    mass: float | None
    ends: tuple[End, End]
    piece: Piece

    @property
    def shape_key(self) -> str:
        """The same for finished pieces of the same shape to 0.1 mm, whichever way round. Compare section and material too."""
        return self.piece.shape_key

    @property
    def mirror_key(self) -> str:
        """The `shape_key` of its mirror image; the same as its own if that is the same piece."""
        return self.piece.mirror_key


@dataclass(frozen=True)
class Fabrication:
    members: list[Member]
    joints: list[Joint]
    notes: list[Note]
    ups: dict[str, Vec]  # by line id: the `up` to store


def build_frame(lines: Sequence[MemberLine], choices: Sequence[JointChoice] = (), gap: float = 0.0) -> Fabrication:
    """`lines` in the order of their sources, and in each source the order of its sketch. A line with no length is left out."""
    layout = lay_out(lines, choices, gap)
    made = _all_placed(layout)
    return Fabrication([_member(spec, one) for spec, one in zip(layout.pieces, made)], layout.joints, layout.notes, layout.ups)


# --- From a piece to what is said about it --------------------------------------------------------------------------------------------------


def _member(spec: PieceSpec, made: _Placed) -> Member:
    piece = made.piece
    mass = None if spec.density is None else piece.volume * spec.density * 1e-6
    ends = (_end_of(spec, made, "start"), _end_of(spec, made, "end"))
    return Member(spec.id, spec.line_ids, made.shape, spec.start, spec.end, piece.length, piece.volume, mass, ends, piece)


def _end_of(spec: PieceSpec, made: _Placed, side: str) -> End:
    """In the axes of the member's own section, whichever way round the piece was built."""
    if spec.is_ring or made.piece.emptied:
        return End(0.0, 0.0, "square")
    frame, cuts = (spec.frames[0], spec.start_cuts) if side == "start" else (spec.frames[-1], spec.end_cuts)
    if made.side(side) in made.piece.flat:
        cuts = _flattened(cuts)
    copes = [cut for cut in cuts if not isinstance(cut, Plane)]
    planes = [cut for cut in cuts if isinstance(cut, Plane)]
    leaning = []
    for plane in planes:
        x, y, z = frame.turned_into(plane.normal)
        angle = math.degrees(math.atan2(math.hypot(x, y), abs(z)))
        leaning.append((angle, 0.0 if angle < 0.005 else math.degrees(math.atan2(-y, -x)) % 360))
    angle, plane_deg = max(leaning, default=(0.0, 0.0))
    saw_cuts = sum(plane.role != "middle" for plane in planes)
    if copes:
        cut = "cope" if saw_cuts == 0 and len(copes) == 1 else "compound"
    elif len(planes) > 1:
        cut = "compound"
    else:
        cut = "square" if angle < 0.005 else "mitre"
    return End(round(angle, 6) + 0.0, round(plane_deg, 6) + 0.0, cut)


def _notes_of(layout: Layout, place: int, spec: PieceSpec, made: _Placed) -> None:
    if made.piece.emptied or made.piece.length < max(spec.outline.width, spec.outline.height):
        layout.notes.append(Note("shorter_than_section", "This member is shorter than its section is deep", (spec.id,)))
    if made.piece.emptied:
        return
    for side in ("start", "end"):
        if made.side(side) in made.piece.flat and (place, side) in layout.joint_at:
            _fell_back(layout, layout.joint_at[place, side], spec)


def _fell_back(layout: Layout, joint: int, spec: PieceSpec) -> None:
    ends = layout.joints[joint].ends
    note = Note("joint_fell_back", "This end could not be cut to the shape it meets, so it is cut flat", (spec.id,), ends)
    if note not in layout.notes:
        layout.notes.append(note)


# --- Whether they touch --------------------------------------------------------------------------------------------------------------------

_distances = Cache(4 * _MOST_PIECES)


def _look_at_contacts(layout: Layout, made: list[_Placed]) -> None:
    """For the ends that were not seen to touch anything (`joints.settle`), the kernel looks. One that was coped and touches nothing is cut
    flat instead, if that helps."""
    for contact in layout.contacts:
        others = lambda place: [made[k] for k in contact.pieces if k != place]
        near = contact.gap + 2 * NEAR
        apart = []
        for place, side in contact.loose:
            if any(_distance(made[place], other) <= near for other in others(place)):
                continue
            spec = layout.pieces[place]
            cuts = spec.start_cuts if side == "start" else spec.end_cuts
            if any(not isinstance(cut, Plane) and cut.instead is not None for cut in cuts):
                again = _placed(spec, frozenset({side}))
                if any(_distance(again, other) <= near for other in others(place)):
                    made[place] = again
                    flat = _flattened(cuts)
                    layout.pieces[place] = replace(spec, **{f"{side}_cuts": flat})
                    _fell_back(layout, contact.joint, spec)
                    continue
            apart.append(spec.id)
        if apart:
            joint = layout.joints[contact.joint]
            if joint.kind == "mitre":
                message = "The walls of these members do not meet: one lies inside the other"
            else:
                message = "This member does not touch the others here"
            layout.notes.append(Note("walls_do_not_meet", message, tuple(dict.fromkeys(apart)), joint.ends))


def _distance(one: _Placed, other: _Placed) -> float:
    axes = one.frame.axes
    beside = axes @ (np.array(other.frame.at) - np.array(one.frame.at))
    key = (one.key, other.key, tuple(_r(beside)), tuple(_r((axes @ other.frame.axes.T).ravel(), 6)))
    known = _distances.get(key)
    if known is None:
        known = _distances.put(key, BRepExtrema_DistShapeShape(one.shape, other.shape).Value())
    return known


def built_shapes(layout: Layout) -> list[TopoDS_Shape]:
    """The bodies of a layout, one for each of its pieces; what happens on the way is added to its notes."""
    return [one.shape for one in _all_placed(layout)]


def _all_placed(layout: Layout) -> list[_Placed]:
    made = [_placed(spec) for spec in layout.pieces]
    _look_at_contacts(layout, made)
    for place, (spec, one) in enumerate(zip(layout.pieces, made)):
        _notes_of(layout, place, spec, one)
    return made


# --- One piece in its own frame ------------------------------------------------------------------------------------------------------------


@dataclass
class Piece:
    """A piece as it is built, in a frame of its own: `z` along it from the start, and the section as `outline` has it. `frames`, `start`, `end`
    and `corners` are those of its `PieceSpec` in that frame. `flat`: at which ends ("start", "end") a cope had to become a flat cut. `emptied`:
    its joints left nothing, so it is cut square at the meetings instead."""

    outline: Outline
    frames: tuple[Frame, ...]
    start: Vec
    end: Vec
    corners: tuple[Vec, ...]
    radii: tuple[float, ...]
    start_cuts: tuple[Cut, ...]
    end_cuts: tuple[Cut, ...]
    is_ring: bool
    solid: TopoDS_Shape = field(default=None)
    volume: float = 0.0
    length: float = 0.0
    flat: frozenset[str] = frozenset()
    emptied: bool = False

    @cached_property
    def shape_key(self) -> str:
        return shape_key(self, mirrored=False)

    @cached_property
    def mirror_key(self) -> str:
        return shape_key(self, mirrored=True)


@dataclass(frozen=True)
class _Placed:
    piece: Piece
    key: tuple
    frame: Frame  # of the piece, in space
    turned_round: bool  # the piece's start is the end of the member

    def side(self, side: str) -> str:
        """Which end of the piece is the member's `side`."""
        return {"start": "end", "end": "start"}[side] if self.turned_round else side

    @property
    def shape(self) -> TopoDS_Shape:
        return self.piece.solid.Moved(TopLoc_Location(_trsf(self.frame)))


_pieces = Cache(_MOST_PIECES)
_ways = Cache(4 * _MOST_PIECES)


def _placed(spec: PieceSpec, flat: frozenset[str] = frozenset()) -> _Placed:
    """The piece of `spec`, from the cache or built; `flat`: the ends of the member at which a cope is to be a flat cut."""
    if flat:
        spec = replace(
            spec,
            start_cuts=_flattened(spec.start_cuts) if "start" in flat else spec.start_cuts,
            end_cuts=_flattened(spec.end_cuts) if "end" in flat else spec.end_cuts,
        )
    base = replace(spec.frames[0], at=spec.start)
    raw = (spec.outline.key, spec.mirrored, spec.is_ring, _key_in(spec, base))
    way = _ways.get(raw)
    if way is None:
        key, frame, turned_round = _canonical(spec)
        # Kept as it lies in the frame of the member's start, so that it serves for every member like this one.
        axes, at = frame.axes @ base.axes.T, base.axes @ (np.array(frame.at) - np.array(base.at))
        way = _ways.put(raw, (key, axes, at, turned_round))
    key, axes, at, turned_round = way
    x, y, z = (tuple(float(c) for c in row) for row in axes @ base.axes)
    frame = Frame(add(base.at, tuple(float(c) for c in at @ base.axes)), x, y, z)
    piece = _pieces.get(key)
    if piece is None:
        piece = _pieces.put(key, _built(_piece_in(spec, frame, turned_round)))
    return _Placed(piece, key, frame, turned_round)


def _flattened(cuts: tuple[Cut, ...]) -> tuple[Cut, ...]:
    """Every cope replaced by the flat cut that stands in for it, and what is left of the cope gone, unless nothing else is left."""
    planes = [cut for cut in cuts if isinstance(cut, Plane)]
    flat = [plane for plane in planes if plane.role != "middle"]
    return tuple(flat + [cut.instead for cut in cuts if not isinstance(cut, Plane) and cut.instead is not None]) or tuple(planes)


# --- The build key


def _r(v, places: int = 4) -> tuple[float, ...]:
    return tuple(round(float(c), places) + 0.0 for c in v)


def _marks(outline: Outline) -> list[tuple[float, float]]:
    loop = outline.loops[0]
    return [loop.centre] if isinstance(loop, Circle) else [p for side in loop for p in (side.start, *([side.mid] if side.mid else []))]


def _cut_key(cut: Cut, frame: Frame) -> tuple:
    """What a cut takes off, in the piece's frame. A cope is the same whichever way its member runs, and however long it is."""
    if isinstance(cut, Plane):
        n = frame.turned_into(cut.normal)
        return "plane", _r(n, 6), round(dot(n, frame.local(cut.point)), 4) + 0.0
    loop = cut.outline.loops[0]
    size = round(loop.d, 4) if isinstance(loop, Circle) else 0.0
    points = [frame.local(cut.frame.point(x, y, 0)) for x, y in _marks(cut.outline)]
    if isinstance(cut, BentCope):
        ends = _r(frame.local(cut.turn_at)) + _r(frame.local(cut.finish))
        return "bent", size, tuple(sorted(_r(p) for p in points)), ends, round(cut.radius, 4)
    axis = frame.turned_into(cut.frame.z)
    if _r(axis, 6) < _r(times(axis, -1), 6):
        axis = times(axis, -1)
    flat = tuple(sorted(_r(sub(p, times(axis, dot(p, axis)))) for p in points))
    return "cope", size, _r(axis, 6), flat, tuple(sorted(_cut_key(plane, frame) for plane in cut.planes))


def _key_in(spec: PieceSpec, frame: Frame, turned_round: bool = False) -> tuple:
    ends = [tuple(sorted((_cut_key(cut, frame) for cut in cuts), key=repr)) for cuts in (spec.start_cuts, spec.end_cuts)]
    path = [_r(frame.local(p)) for p in spec.corners]
    radii = [round(r, 4) for r in spec.radii]
    if turned_round:
        ends, path, radii = ends[::-1], path[::-1], radii[::-1]
    return *ends, tuple(path), tuple(radii)


def _canonical(spec: PieceSpec) -> tuple[tuple, Frame, bool]:
    """The build key, the frame it is written in, and whether that runs from the member's end to its start."""
    best = None
    for matrix, shift in _ways_to_lie(spec):
        turned_round = np.linalg.det(matrix) < 0
        base, point = (spec.frames[-1], spec.end) if turned_round else (spec.frames[0], spec.start)
        z = times(base.z, -1) if turned_round else base.z
        x, y = (tuple(float(c) for c in row @ base.axes[:2]) for row in matrix)
        frame = Frame(add(point, times(add(times(x, shift[0]), times(y, shift[1])), -1)), x, y, z)
        # From where its first cut would begin, not from the meeting: a rail between wider posts is the same piece as one drawn shorter.
        planes = [cut for cut in (spec.end_cuts if turned_round else spec.start_cuts) if isinstance(cut, Plane)]
        if planes:
            local = [_plane_in(plane, frame) for plane in planes]
            frame = replace(frame, at=add(frame.at, times(z, max(_least_start(spec.outline, plane) for plane in local))))
        key = _key_in(spec, frame, turned_round)
        if best is None or repr(key) < best[0]:
            best = (repr(key), key, frame, turned_round)
    _, key, frame, turned_round = best
    return (spec.outline.key, spec.is_ring, round(math.dist(spec.start, spec.end), 4) if spec.is_ring else 0, key), frame, turned_round


def _ways_to_lie(spec: PieceSpec) -> list[tuple[np.ndarray, np.ndarray]]:
    """From the section as it stands in the member's frame to the section as it is built; mirror images go with turning the piece round."""
    flip = np.diag([-1.0, 1.0])
    if not spec.outline.is_round:
        ways = [(matrix @ flip if spec.mirrored else matrix, shift) for matrix, shift in spec.outline.symmetries]
        # Bent pieces are carried along their middle line, so it has to stay where it is (a triangle has ways that move it).
        return [way for way in ways if not spec.corners or np.abs(way[1]).max() < 1e-6]
    ways = []
    for angle in leans(spec.frames[0], spec.frames[-1], spec.start_cuts, spec.end_cuts, spec.frames):
        c, s = math.cos(angle), math.sin(angle)
        back = np.array([[c, s], [-s, c]])  # turns that lean onto x
        ways += [(back, np.zeros(2)), (np.diag([1.0, -1.0]) @ back, np.zeros(2))]
    return ways


def _plane_in(plane: Plane, frame: Frame) -> Plane:
    return Plane(frame.local(plane.point), frame.turned_into(plane.normal), plane.role)


def _frame_in(inner: Frame, frame: Frame) -> Frame:
    return Frame(frame.local(inner.at), frame.turned_into(inner.x), frame.turned_into(inner.y), frame.turned_into(inner.z))


def _cut_in(cut: Cut, frame: Frame) -> Cut:
    if isinstance(cut, Plane):
        return _plane_in(cut, frame)
    instead = _plane_in(cut.instead, frame) if cut.instead else None
    inner = _frame_in(cut.frame, frame)
    if isinstance(cut, BentCope):
        return replace(cut, frame=inner, turn_at=frame.local(cut.turn_at), finish=frame.local(cut.finish), instead=instead)
    return replace(cut, frame=inner, planes=tuple(_plane_in(plane, frame) for plane in cut.planes), instead=instead)


def _piece_in(spec: PieceSpec, frame: Frame, turned_round: bool) -> Piece:
    points = [frame.local(p) for p in (spec.start, *spec.corners, spec.end)]
    frames = [_frame_in(f, frame) for f in spec.frames]
    radii, cuts = list(spec.radii), [tuple(_cut_in(cut, frame) for cut in cuts) for cuts in (spec.start_cuts, spec.end_cuts)]
    if turned_round:
        points, frames, radii, cuts = points[::-1], frames[::-1], radii[::-1], cuts[::-1]
    # Each straight part again, but with the axes the section is built in.
    x, y, z = (1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)
    own = [Frame((0.0, 0.0, points[0][2]), x, y, z)]
    for corner, after in zip(points[1:-1], frames[1:]):
        way = times(after.z, -1) if turned_round else after.z
        own.append(carried(own[-1], corner, way))
    return Piece(spec.outline, tuple(own), points[0], points[-1], tuple(points[1:-1]), tuple(radii), *cuts, spec.is_ring)



# --- The kernel ----------------------------------------------------------------------------------------------------------------------------


class _Failed(RuntimeError):
    """A `RuntimeError`, as the kernel throws, so that whoever catches `BUILD_ERRORS` also catches this: one member must not stop the Part."""


def _built(piece: Piece) -> Piece:
    """Fills in the solid. If it does not come out as one sound solid, the copes at one end, at the other or at both become flat cuts."""
    whole = piece.start_cuts, piece.end_cuts
    copes = [side for side, cuts in zip(("start", "end"), whole) if any(not isinstance(cut, Plane) for cut in cuts)]
    tries = [(), *((side,) for side in copes), *([("start", "end")] if len(copes) == 2 else [])]
    for flat in tries:
        piece.start_cuts = _flattened(whole[0]) if "start" in flat else whole[0]
        piece.end_cuts = _flattened(whole[1]) if "end" in flat else whole[1]
        # A second time in another order: the kernel now and then leaves a cope out where several round ones meet at a point.
        for backwards in (False, True):
            try:
                piece.solid = _solid_of(piece, backwards)
            except RuntimeError as failure:  # `_Failed`, or what the kernel throws
                logger.info("A piece of a fabrication failed (flat at %s, backwards %s): %s", flat, backwards, failure)
                continue
            piece.flat = frozenset(flat)
            break
        if piece.solid is not None:
            break
    else:
        piece.emptied = True
        piece.start_cuts = (Plane(piece.start, times(piece.frames[0].z, -1), "square"),)
        piece.end_cuts = (Plane(piece.end, piece.frames[-1].z, "square"),)
        piece.solid = _solid_of(piece)
    piece.volume = _volume(piece.solid)
    piece.length = _length(piece)
    return piece


def _solid_of(piece: Piece, backwards: bool = False) -> TopoDS_Shape:
    starts, ends = ([cut for cut in cuts if isinstance(cut, Plane)] for cuts in (piece.start_cuts, piece.end_cuts))
    copes = [(cut, cuts is piece.start_cuts) for cuts in (piece.start_cuts, piece.end_cuts) for cut in cuts if not isinstance(cut, Plane)]
    copes = copes[::-1] if backwards else copes
    # Of a round tube cut by round ones, the inside is what takes long: with several copes it is bored out after them, once.
    bored = not backwards and len(copes) > 2 and not piece.corners and piece.outline.is_round and len(piece.outline.loops) == 2
    outline = piece.outline.filled if bored else piece.outline
    if piece.corners:
        solid, blocks = _bent(piece, starts, ends)
    else:
        if not _leaves_something(piece, starts, ends):
            raise _Failed("nothing is left")
        solid, blocks = _straight(outline, piece.frames[0], starts, ends)
    solid = _less(solid, blocks)
    for cut, at_start in copes:
        solid = _kept(_less(solid, [[_tool(cut)]]), piece, at_start)
    if bored:
        low, high = (_box(solid).Get()[k] for k in (2, 5))
        bore = Outline(piece.outline.loops[1:])
        solid = _less(solid, [[_straight(bore, piece.frames[0], [], [], low - _MARGIN - piece.start[2], high + _MARGIN - piece.start[2])[0]]])
        for at_start in {at_start for _, at_start in copes}:
            solid = _kept(solid, piece, at_start)
    solid = _kept(solid, piece, True)
    if not BRepCheck_Analyzer(solid).IsValid():
        raise _Failed("not a sound solid")
    if copes and any(_is_in(solid, point) for cut, point in _should_be_gone(piece) if not _shows(solid, cut, [other for other, _ in copes])):
        raise _Failed("a cut took nothing off")
    return solid


def _should_be_gone(piece: Piece) -> list[tuple[Cope, Vec]]:
    """The copes that alone take something off, each with a point of that."""
    found = []
    flat = wall_points(piece.outline)
    for cuts, frame, sign in ((piece.start_cuts, piece.frames[0], 1), (piece.end_cuts, piece.frames[-1], -1)):
        points, out = frame.points(flat), times(frame.z, sign)
        straight = [cut for cut in cuts if not isinstance(cut, BentCope)]
        starts = [starts_at(out, cut, points) if isinstance(cut, Plane) else starts_at_cope(out, cut, points) for cut in straight]
        for i, cut in enumerate(straight):
            if isinstance(cut, Plane):
                continue
            more = starts[i] - np.max(starts[:i] + starts[i + 1 :], axis=0)
            fibres = np.flatnonzero(np.isfinite(more) & (more > 0.2))
            inside = points[fibres] + (starts[i][fibres] - np.minimum(more[fibres] / 2, 0.5))[:, None] * np.array(out)
            taken = cut.outline.holds(((inside - np.array(cut.frame.at)) @ cut.frame.axes.T)[:, :2])
            for plane in cut.planes:
                taken &= (inside - np.array(plane.point)) @ np.array(plane.normal) < 0
            if taken.any():
                found.append((cut, tuple(float(c) for c in inside[taken][int(np.argmax(more[fibres][taken]))])))
    return found


def _shows(solid: TopoDS_Shape, cut: Cope, copes: list[Cut]) -> bool:
    """Whether a round cope has left its surface on the solid: that takes no time, and `_is_in` some 10 to 30 ms on round faces. Not certain
    if another of `copes` has the same surface (the two halves of one tube)."""
    along = lambda other: abs(dot(other.frame.z, cut.frame.z)) > 1 - 1e-6 and math.hypot(*cut.frame.local(other.frame.at)[:2]) < 0.01
    if not cut.outline.is_round or sum(isinstance(other, Cope) and along(other) for other in copes) > 1:
        return False
    explorer = TopExp_Explorer(solid, TopAbs_FACE)
    while explorer.More():
        surface = BRepAdaptor_Surface(explorer.Current())
        if surface.GetType() == GeomAbs_Cylinder:
            tube = surface.Cylinder()
            at, way = tube.Axis().Location(), tube.Axis().Direction()
            x, y, _ = cut.frame.local((at.X(), at.Y(), at.Z()))
            along = abs(dot((way.X(), way.Y(), way.Z()), cut.frame.z)) > 1 - 1e-9
            if along and abs(tube.Radius() - cut.outline.loops[0].d / 2) < 1e-4 and math.hypot(x, y) < 1e-4:
                return True
        explorer.Next()
    return False


def _is_in(solid: TopoDS_Shape, point: Vec) -> bool:
    return BRepClass3d_SolidClassifier(solid, gp_Pnt(*point), 1e-6).State() == TopAbs_IN


def _leaves_something(piece: Piece, starts: list[Plane], ends: list[Plane]) -> bool:
    points = piece.frames[0].points(piece.outline.samples)
    n = lambda plane: np.array(plane.normal)
    fibres = [((np.array(plane.point) - points) @ n(plane)) / plane.normal[2] for plane in (*starts, *ends)]
    return bool((np.min(fibres[len(starts) :], axis=0) - np.max(fibres[: len(starts)], axis=0)).max() > NEAR)


def _straight(
    outline: Outline, frame: Frame, starts: list[Plane], ends: list[Plane], low: float = -math.inf, high: float = math.inf
) -> tuple[TopoDS_Shape, list[list[TopoDS_Shape]]]:
    """The outline carried along `frame.z`, no further than `low` and `high`, and the blocks still to be cut off it: those at its start, and
    those at its end. A square cut needs none."""
    raw, blocks = [], []
    for planes, sign, limit in ((starts, -1, low), (ends, 1, high)):
        local = [_plane_in(plane, frame) for plane in planes]
        if sign < 0:
            reach = [_least_start(outline, plane) for plane in local]
        else:
            reach = [-_least_start(outline, _reversed(plane)) for plane in local]
        # Beyond the plane that cuts off the most everywhere, nothing is left in any case.
        best = max(range(len(local)), key=lambda i: -sign * reach[i], default=None)
        square = best is not None and _is_square(local[best])
        to = limit if best is None else reach[best] if square else reach[best] + sign
        raw.append(max(to, limit) if sign < 0 else min(to, limit))
        blocks.append([plane for plane in local if not _is_square(plane)])
    if raw[1] - raw[0] <= NEAR:
        raise _Failed("nothing is left")
    solid = BRepPrimAPI_MakePrism(_at(outline.face(), replace(frame, at=frame.point(0, 0, raw[0]))), _vec(times(frame.z, raw[1] - raw[0]))).Shape()
    return solid, [[_block(outline, frame, plane, to) for plane in planes] for planes, to in zip(blocks, raw)]


def _is_square(plane: Plane) -> bool:
    """In a frame whose z is the member's."""
    return math.hypot(plane.normal[0], plane.normal[1]) < 1e-7


def _reversed(plane: Plane) -> Plane:
    """The same plane, seen with the member turned end for end."""
    (x, y, z), (nx, ny, nz) = plane.point, plane.normal
    return Plane((x, y, -z), (nx, ny, -nz), plane.role)


def _least_start(outline: Outline, plane: Plane) -> float:
    """The least z at which a plane at the start of a member (whose frame it is in) meets the outside of its section."""
    nx, ny, nz = plane.normal
    if nz > -1e-9:
        raise _Failed("a cut along the member")
    return (-outline.support(-nx, -ny) - dot(plane.normal, plane.point)) / -nz


def _block(outline: Outline, frame: Frame, plane: Plane, raw: float) -> TopoDS_Shape:
    """All of the member between `plane` (in its frame) and its raw end at `raw`, as a block that stands on the plane. Never an endless half
    space: several of those in one cut leave nothing at all, and one would cut the far leg of a bent member too."""
    n = plane.normal
    u = cross(n, (0.0, 0.0, 1.0))
    u = times(u, 1 / norm(u))
    v = cross(n, u)
    x0, y0, x1, y1 = outline.box
    points = []
    for x, y in ((x0, y0), (x1, y0), (x1, y1), (x0, y1)):
        on = (dot(n, plane.point) - n[0] * x - n[1] * y) / n[2]
        points += [(x, y, on), (x, y, raw)]
    us, vs = [dot(sub(p, plane.point), u) for p in points], [dot(sub(p, plane.point), v) for p in points]
    deep = max(dot(sub(p, plane.point), n) for p in points) + _MARGIN
    axes = gp_Ax3(gp_Pnt(*frame.point(*plane.point)), gp_Dir(*_out_of(frame, n)), gp_Dir(*_out_of(frame, u)))
    face = BRepBuilderAPI_MakeFace(gp_Pln(axes), min(us) - _MARGIN, max(us) + _MARGIN, min(vs) - _MARGIN, max(vs) + _MARGIN).Face()
    return BRepPrimAPI_MakePrism(face, _vec(times(_out_of(frame, n), deep))).Shape()


def _tool(cut: Cope | BentCope) -> TopoDS_Shape:
    if isinstance(cut, BentCope):
        after = sub(cut.finish, cut.turn_at)
        frames = [cut.frame, carried(cut.frame, cut.turn_at, times(after, 1 / norm(after)))]
        return _swept(cut.outline, frames, [cut.frame.at, cut.turn_at, cut.finish], [cut.radius], False)
    starts = [plane for plane in cut.planes if dot(plane.normal, cut.frame.z) < 0]
    ends = [plane for plane in cut.planes if dot(plane.normal, cut.frame.z) > 0]
    return _less(*_straight(cut.outline, cut.frame, starts, ends, cut.low, cut.high))


def _bent(piece: Piece, starts: list[Plane], ends: list[Plane]) -> tuple[TopoDS_Shape, list[list[TopoDS_Shape]]]:
    points = [piece.start, *piece.corners, piece.end]
    if piece.is_ring:
        return _swept(piece.outline, list(piece.frames), points, list(piece.radii), True), []
    blocks = []
    for planes, frame, at_start in ((starts, piece.frames[0], True), (ends, piece.frames[-1], False)):
        local = [_plane_in(plane, frame) for plane in planes]
        reach = [_least_start(piece.outline, plane) if at_start else -_least_start(piece.outline, _reversed(plane)) for plane in local]
        best = max(range(len(local)), key=lambda i: reach[i] if at_start else -reach[i])
        raw = reach[best] if _is_square(local[best]) else reach[best] - (1 if at_start else -1)
        # No further than where the bend begins: a cut that reaches into it takes the rest off as a block.
        corner = frame.local(piece.corners[0 if at_start else -1])[2]
        off = bend_tangent(piece.radii[0 if at_start else -1], *(f.z for f in (piece.frames[:2] if at_start else piece.frames[-2:])))
        raw = min(raw, corner - off) if at_start else max(raw, corner + off)
        points[0 if at_start else -1] = frame.point(0, 0, raw)
        blocks.append([_block(piece.outline, frame, plane, raw) for plane in local if not _is_square(plane)])
    return _swept(piece.outline, list(piece.frames), points, list(piece.radii), False), blocks


def _swept(outline: Outline, frames: list[Frame], points: list[Vec], radii: list[float], is_ring: bool) -> TopoDS_Shape:
    """Straight parts and turned ones between them, joined. `points`: the middle line, with sharp corners."""
    parts, begin = [], points[0]
    for k, frame in enumerate(frames):
        last = k == len(frames) - 1
        off = 0.0
        if not last:
            after = frames[k + 1].z
            turn = _turn(frame, frames[k + 1])
            off = bend_tangent(radii[k], frame.z, frames[k + 1].z)
        finish = sub(points[k + 1], times(frame.z, off))
        length = dot(sub(finish, begin), frame.z)
        if length > 1e-6:
            parts.append(BRepPrimAPI_MakePrism(_at(outline.face(), replace(frame, at=begin)), _vec(times(frame.z, length))).Shape())
        if last:
            break
        axis = cross(frame.z, after)
        axis = times(axis, 1 / norm(axis))
        centre = add(finish, times(cross(axis, frame.z), radii[k]))
        face = _at(outline.face(), replace(frame, at=finish))
        parts.append(BRepPrimAPI_MakeRevol(face, gp_Ax1(gp_Pnt(*centre), gp_Dir(*axis)), turn).Shape())
        begin = add(points[k + 1], times(after, off))
    if len(parts) == 1:
        return parts[0]
    first, others = TopTools_ListOfShape(), TopTools_ListOfShape()
    first.Append(parts[0])
    for part in parts[1:]:
        others.Append(part)
    fuse = BRepAlgoAPI_Fuse()
    fuse.SetArguments(first)
    fuse.SetTools(others)
    fuse.SetGlue(BOPAlgo_GlueFull)
    fuse.SetToFillHistory(False)
    fuse.Build()
    if not fuse.IsDone():
        raise _Failed("the parts of a bent member do not join")
    return fuse.Shape()


def _turn(before: Frame, after: Frame) -> float:
    return math.acos(max(-1.0, min(1.0, dot(before.z, after.z))))


def _less(solid: TopoDS_Shape, blocks: list[list[TopoDS_Shape]]) -> TopoDS_Shape:
    """The first block of each end together, then the second of each, and so on: at one end a plane at a time is up to 14 times as quick as all
    at once."""
    for k in range(max((len(of_end) for of_end in blocks), default=0)):
        for tools in _apart([of_end[k] for of_end in blocks if k < len(of_end)]):
            arguments, cutters = TopTools_ListOfShape(), TopTools_ListOfShape()
            arguments.Append(solid)
            for tool in tools:
                cutters.Append(tool)
            cut = BRepAlgoAPI_Cut()
            cut.SetArguments(arguments)
            cut.SetTools(cutters)
            cut.SetToFillHistory(False)
            cut.Build()
            if not cut.IsDone():
                raise _Failed("a cut")
            solid = cut.Shape()
    return solid


def _apart(tools: list[TopoDS_Shape]) -> list[list[TopoDS_Shape]]:
    """Two blocks in one cut, unless they run into each other (a short member)."""
    if len(tools) == 2 and not _box(tools[0]).IsOut(_box(tools[1])):
        return [[tools[0]], [tools[1]]]
    return [tools]


def _kept(solid: TopoDS_Shape, piece: Piece, at_start: bool) -> TopoDS_Shape:
    """The piece nearest the far end: what a cut leaves inside or behind the other member goes."""
    found, explorer = [], TopExp_Explorer(solid, TopAbs_SOLID)
    while explorer.More():
        found.append(explorer.Current())
        explorer.Next()
    if not found:
        raise _Failed("nothing is left")
    if len(found) == 1:
        return found[0]
    if piece.corners:
        return max(found, key=_volume)
    return max(found, key=lambda one: _box(one).Get()[5] if at_start else -_box(one).Get()[2])


def _box(shape: TopoDS_Shape) -> Bnd_Box:
    box = Bnd_Box()
    brepbndlib.AddOptimal(shape, box, False, False)
    return box


def _volume(shape: TopoDS_Shape) -> float:
    """To one part in a million: without a limit, the kernel is out by 30 times that where round meets round."""
    found = GProp_GProps()
    brepgprop.VolumeProperties(shape, found, 1e-6)
    return found.Mass()


def _length(piece: Piece) -> float:
    if not piece.corners:
        low, high = (_box(piece.solid).Get()[k] for k in (2, 5))
        return high - low
    points = [piece.start, *piece.corners, piece.end]
    length = sum(math.dist(p, q) for p, q in zip(points, points[1:]))
    for before, after, radius in zip(piece.frames, piece.frames[1:], piece.radii):
        length += radius * _turn(before, after) - 2 * bend_tangent(radius, before.z, after.z)
    if piece.is_ring:
        return length
    length += tip(piece.outline, replace(piece.frames[0], at=piece.start), piece.start_cuts, True)
    return length + tip(piece.outline, replace(piece.frames[-1], at=piece.end), piece.end_cuts, False)


def _at(shape: TopoDS_Shape, frame: Frame) -> TopoDS_Shape:
    return shape.Moved(TopLoc_Location(_trsf(frame)))


def _trsf(frame: Frame) -> gp_Trsf:
    made = gp_Trsf()
    made.SetTransformation(gp_Ax3(gp_Pnt(*frame.at), gp_Dir(*frame.z), gp_Dir(*frame.x)), gp_Ax3())
    return made


def _vec(v: Vec) -> gp_Vec:
    return gp_Vec(*v)


def _out_of(frame: Frame, v: Vec) -> Vec:
    """A direction given in the frame's own axes."""
    return sub(frame.point(*v), frame.at)
