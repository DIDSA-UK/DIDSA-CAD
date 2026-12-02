"""Moving a placed occurrence: reorder within its level, or restructure into another assembly level, carrying mates
(`docs/assembly-tree/spec.md` section 16; tree overhaul scope 14.2, D2, #16).

`POST /parts/{root}/occurrence-moves?dry_run=` with `{from, to_parent, before, folder_id}` and its undo,
`POST /parts/{root}/occurrence-moves/undo`. Split out of `router.py` like `tree_folders_routes.py`.

**Atomic.** The move is planned and made on copies of every Part's assembly state (occurrences, mates, user folders, appearance
overrides, scenes; never the features), and only copied back when every step has passed; a dry run makes it the same way and copies
nothing back. **Paths** are lists of occurrence ids from the root Part (a mate path's segments; a pattern copy's segment is
`<source>#pattern:<pattern id>:<index>`).

**Which records are carried.** Let the moved occurrence be `s_k` of its old parent Part `F`, reached by `from = [s_0 .. s_k]` through
the levels `L_0` (the root) .. `L_k` (`F`), and let the target level `T` be reached by `to_parent = [t_0 .. t_(m-1)]`. The two paths
share their first `c` segments (`L_c` is their lowest common level). A record (a mate reference, an appearance override, a scene
override) held by `L_i`, whose path from `L_i` starts with `from[i:]`, reaches the moved occurrence **by this placement**: it is
carried. Any other record whose path passes through `F`'s `s_k` reaches it through another placement of `F` (which loses it too) and
is dropped. Records inside the moved occurrence's own Part never pass through `F` and are untouched."""

from __future__ import annotations

import copy
import dataclasses
import uuid
from dataclasses import dataclass, field

from fastapi import APIRouter, HTTPException, Query

from app.document.appearance import PATTERN_SEGMENT, base_segment, split_path
from app.document.assembly import compose, invert_transform, resolve_pattern_copy_transform
from app.document.models import Document, Mate, MateEntityRef, Occurrence, Part, RigidTransform
from app.document.native_format import NativeFormatError, assembly_state_from_dict, assembly_state_to_dict
from app.document.occurrence_paths import path_goes_through, placements_of
from app.document.schemas import (
    OccurrenceMoveMateDropped,
    OccurrenceMoveMateMoved,
    OccurrenceMoveMateRewritten,
    OccurrenceMoveRequest,
    OccurrenceMoveResponse,
    OccurrenceMoveUndo,
    OccurrenceMoveUndoPart,
    OccurrenceMoveUndoResponse,
)
from app.document.store import get_document, get_part_or_404
from app.document.subshape_identity import refresh_mate_references
from app.document.tree_folders_routes import ordered_members

occurrence_moves_router = APIRouter()

KIND_REORDER = "reorder"
KIND_RESTRUCTURE = "restructure"
KIND_NONE = "none"


class MoveRefused(Exception):
    """A 422 refusal (`type` names it); nothing has changed."""

    def __init__(self, type_: str, message: str, **extra: object) -> None:
        super().__init__(message)
        self.detail = {"type": type_, "message": message, **extra}


@dataclass
class _Chain:
    """The levels a path walks through: `parts[j]` is the Part at depth j (`parts[0]` the root), `world[j]` its frame in the
    root's frame (compose of the placements down to it)."""

    parts: list[Part]
    world: list[RigidTransform]


@dataclass
class MovePlan:
    """What a move did, on the copies (`shadow`): the answer's fields, before the commit."""

    kind: str
    occurrence_id: str
    path: list[str]
    old_parent: Part
    target: Part
    mates_rewritten: list[tuple[str, str]] = field(default_factory=list)
    mates_moved: list[tuple[str, str, str, str]] = field(default_factory=list)
    mates_dropped: list[tuple[str, Mate]] = field(default_factory=list)
    appearance_overrides_dropped: int = 0
    scene_overrides_dropped: int = 0


def _child_part(document: Document, part: Part, segment: str) -> tuple[Occurrence | None, Part | None, RigidTransform | None]:
    """The occurrence a segment names in `part`, the Part it places (None when not loaded) and its local transform (None for a pattern
    copy that is not live)."""
    occurrence = next((o for o in part.occurrences if o.id == base_segment(segment)), None)
    if occurrence is None:
        return None, None, None
    if PATTERN_SEGMENT in segment:
        try:
            local = resolve_pattern_copy_transform(part, segment)
        except KeyError:
            return None, None, None
    else:
        local = occurrence.transform
    child = document.parts.get(occurrence.part_id) if occurrence.part_id else None
    return occurrence, child, local


def _walk(document: Document, root: Part, segments: list[str], *, target: bool) -> _Chain:
    """Walk `segments` from the root. Every segment must name an occurrence (a live pattern copy for a copy segment) whose Part is
    loaded. For the target path, its last node must be an assembly (a loaded Part placing components, not a pattern copy)."""
    chain = _Chain(parts=[root], world=[RigidTransform.identity()])
    for position, segment in enumerate(segments):
        last = position == len(segments) - 1
        occurrence, child, local = _child_part(document, chain.parts[-1], segment)
        path = segments[: position + 1]
        if occurrence is None or local is None:
            raise MoveRefused("occurrence_not_found", "no occurrence at this path", path=path)
        if target and last and PATTERN_SEGMENT in segment:
            raise MoveRefused("target_not_assembly", "a pattern copy is not a level to move into", path=path)
        if child is None:
            if target and last:
                raise MoveRefused("target_not_assembly", "the target's file is missing", path=path)
            raise MoveRefused("occurrence_not_found", "this path passes through a missing file", path=path)
        chain.parts.append(child)
        chain.world.append(compose(chain.world[-1], local))
    if target and not chain.parts[-1].occurrences and chain.parts[-1].features:
        # A Part with neither occurrences nor features is an empty assembly (a sub-assembly a move emptied): it can take one back.
        raise MoveRefused("target_not_assembly", "the target is a part, not an assembly", path=segments)
    return chain


def _places(document: Document, part: Part, target_id: str, seen: set[str] | None = None) -> bool:
    """Whether `part` places the Part `target_id` at any depth (pattern copies place what their source places)."""
    seen = set() if seen is None else seen
    if part.id in seen:
        return False
    seen.add(part.id)
    for occurrence in part.occurrences:
        child = document.parts.get(occurrence.part_id) if occurrence.part_id else None
        if child is None:
            continue
        if child.id == target_id or _places(document, child, target_id, seen):
            return True
    return False


def _shadow(document: Document) -> Document:
    """The document with every Part's assembly state copied (features shared, never changed here)."""
    parts = {
        pid: dataclasses.replace(
            part,
            occurrences=copy.deepcopy(part.occurrences),
            mates=copy.deepcopy(part.mates),
            tree_folders=copy.deepcopy(part.tree_folders),
            appearance_overrides=list(part.appearance_overrides),
            scenes=copy.deepcopy(part.scenes),
        )
        for pid, part in document.parts.items()
    }
    return Document(id=document.id, parts=parts, root_part_id=document.root_part_id)


# A face / edge / vertex reference's re-validation fields: an ordinary read (`GET .../mates`, an export or a save: N1b's
# `refresh_mate_references`) persists a re-found index or an adopted signature, which is not a change by the user and must not make the
# undo stale (manager review of D2+D3, finding 2). A re-pick of the reference by the user must (medium review of the fix).
_REVALIDATED = ("index", "signature", "lineage")


def _is_reference(value: dict) -> bool:
    return "shape_type" in value and "body_id" in value


def _same_reference(after: dict, now: dict) -> bool:
    """`now` is `after` or what a re-validation of it stores: a signed reference keeps its signature (its index may be re-found); an
    unsigned one keeps its index (a signature may be adopted). Anything else is a re-pick."""
    kept = {k for k in after if k not in _REVALIDATED}
    if kept != {k for k in now if k not in _REVALIDATED} or not all(_unchanged(after[k], now[k]) for k in kept):
        return False
    if after.get("signature") is not None:
        return _unchanged(after["signature"], now.get("signature"))
    return _unchanged(after.get("index"), now.get("index"))


def _unchanged(after, now) -> bool:
    """`now` (a Part's assembly state, native shapes) is the state the move left (`after`), up to re-validation. Numbers compare by
    value, so an `after` that went through a float-only client (`3.0`) still matches."""
    if isinstance(after, dict) and isinstance(now, dict):
        if _is_reference(after) and _is_reference(now):
            return _same_reference(after, now)
        return after.keys() == now.keys() and all(_unchanged(after[k], now[k]) for k in after)
    if isinstance(after, list) and isinstance(now, list):
        return len(after) == len(now) and all(_unchanged(a, b) for a, b in zip(after, now))
    return after == now


def _still_as_left(document: Document, entry: OccurrenceMoveUndoPart, known: set[str]) -> bool:
    """The Part is as the move left it (`entry.after`), or as an ordinary read of it since has stored it.

    A read (`GET .../mates`, an export, a save: `refresh_mate_references`) stores a re-found index, an adopted signature, **or a new
    signature at the same index** (the face moved and the topology did not: an extrude's depth edited in a child Part). The first two
    `_unchanged` accepts by shape. The third it cannot tell from a re-pick (a pick stores a signature measured at its index too), so
    the references of `after` are re-validated here against the geometry **now**, as that read would, and the Part must equal that.
    A re-pick cannot pass: it names another face, so its index and signature differ from the ones `after`'s reference is re-found at.
    (If the geometry drifted again after the read, the stored signature is the earlier one and the undo is refused: it was a change
    to a face the move's mates name, which the user can see and redo the move over.)"""
    now = assembly_state_to_dict(document.parts[entry.part_id])
    if _unchanged(entry.after, now):
        return True
    part = document.parts[entry.part_id]
    if not part.mates:
        return False
    try:
        left = assembly_state_from_dict(entry.after, part, known)
    except NativeFormatError:
        return False
    # Every assembly field of `after`, not only the mates: the comparison below must still see a change to the others.
    scratch = dataclasses.replace(
        part, occurrences=left.occurrences, mates=left.mates, tree_folders=left.tree_folders, appearance_overrides=left.appearance_overrides, scenes=left.scenes
    )
    refresh_mate_references(document, scratch, persist=True)  # never raises; `scratch.mates` now hold what a read would store
    return _unchanged(assembly_state_to_dict(scratch), now)


def _placements(document: Document, root: Part, part: Part) -> int:
    return 1 if part.id == root.id else placements_of(document, root, part.id)


def plan_move(
    document: Document, root: Part, from_path: list[str], to_parent: list[str], before: str | None, folder_id: str | None
) -> tuple[Document, MovePlan]:
    """Make the move on a shadow copy of `document` and say what it did. Raises `MoveRefused`; `document` is never changed."""
    if not from_path:
        raise MoveRefused("occurrence_not_found", "`from` names no occurrence", path=[])
    shadow = _shadow(document)
    root_copy = shadow.parts[root.id]
    moved_segment = from_path[-1]
    if PATTERN_SEGMENT in moved_segment:
        raise MoveRefused("pattern_member", "a pattern copy follows its source and cannot move on its own", path=from_path)
    from_chain = _walk(shadow, root_copy, from_path[:-1], target=False)
    old_parent = from_chain.parts[-1]
    moved = next((o for o in old_parent.occurrences if o.id == moved_segment), None)
    if moved is None:
        raise MoveRefused("occurrence_not_found", "no occurrence at this path", path=from_path)
    if any(moved.id in p.source_occurrence_ids for p in old_parent.component_patterns):
        raise MoveRefused("pattern_member", "this occurrence seeds a component pattern", path=from_path)
    to_chain = _walk(shadow, root_copy, to_parent, target=True)
    target = to_chain.parts[-1]
    moved_part = shadow.parts.get(moved.part_id) if moved.part_id else None
    if moved_part is not None and (moved_part.id == target.id or _places(shadow, moved_part, target.id)):
        raise MoveRefused("cycle", "the target is inside the moved component (or is the same Part)", path=to_parent)
    folder_id = folder_id or None
    folder = next((f for f in target.tree_folders if f.id == folder_id), None) if folder_id else None
    if folder_id and folder is None:
        raise MoveRefused("folder_not_found", "the target level has no such folder", folder_id=folder_id)

    reorder = target.id == old_parent.id
    if before is not None:
        if reorder and before == moved.id:
            # The moved occurrence's own id, in its own level: it stays where it is (into `folder_id` when one is named).
            if folder is None or moved.id in folder.occurrence_ids:
                return shadow, MovePlan(KIND_NONE, moved.id, [*to_parent, moved.id], old_parent, target)
            _put_in_folder(target, folder, moved.id)
            return shadow, MovePlan(KIND_REORDER, moved.id, [*to_parent, moved.id], old_parent, target)
        # In another Part, the target's own occurrence may share the moved one's id (the clash case): it is a fine `before`.
        if not any(o.id == before for o in target.occurrences if o is not moved):
            raise MoveRefused("before_not_in_target", "`before` is not an occurrence of the target level", before=before)

    if reorder:
        old_parent.occurrences.remove(moved)
        _insert(target, moved, before)
        if folder is not None:
            _put_in_folder(target, folder, moved.id)
        # The new path is read through `to_parent` (another placement of the same Part is still a reorder).
        return shadow, MovePlan(KIND_REORDER, moved.id, [*to_parent, moved.id], old_parent, target)

    common = 0
    while common < min(len(from_path) - 1, len(to_parent)) and from_path[common] == to_parent[common]:
        common += 1
    new_id = moved.id if not any(o.id == moved.id for o in target.occurrences) else str(uuid.uuid4())
    plan = MovePlan(KIND_RESTRUCTURE, new_id, [*to_parent, new_id], old_parent, target)
    carry = _Carry(shadow, from_path, to_parent, from_chain, to_chain, common, new_id)

    # Every record is classified against the tree as it is before the move (the walks need the old paths), then rewritten.
    carry.carry_mates(plan)
    carry.carry_appearance_overrides(plan)
    carry.carry_scene_overrides(plan)

    # The occurrence itself: out of its old Part (and its folders, join item (a)), into the target, keeping its world pose.
    world_from, world_to = from_chain.world[-1], to_chain.world[-1]
    old_parent.occurrences.remove(moved)
    old_parent.remove_from_tree_folders(moved.id)
    moved.id = new_id
    moved.transform = compose(invert_transform(world_to), compose(world_from, moved.transform))
    _insert(target, moved, before)
    if folder is not None:
        _put_in_folder(target, folder, new_id)  # join item (b)
    return shadow, plan


def _insert(part: Part, occurrence: Occurrence, before: str | None) -> None:
    index = next((i for i, o in enumerate(part.occurrences) if o.id == before), None) if before is not None else None
    part.occurrences.insert(len(part.occurrences) if index is None else index, occurrence)


def _put_in_folder(part: Part, folder, occurrence_id: str) -> None:
    part.remove_from_tree_folders(occurrence_id)
    folder.occurrence_ids = ordered_members(part, dataclasses.replace(folder, occurrence_ids=[*folder.occurrence_ids, occurrence_id]))


@dataclass
class _Carry:
    """The record rewriting of a restructure (see the module docstring for `L_i`, `c` and "by this placement")."""

    document: Document
    from_path: list[str]
    to_parent: list[str]
    from_chain: _Chain
    to_chain: _Chain
    common: int
    new_id: str

    @property
    def _k(self) -> int:
        return len(self.from_path) - 1

    def _old_parent(self) -> Part:
        return self.from_chain.parts[-1]

    def classify(self, holder: Part, path: str) -> tuple[str, int, list[str]]:
        """`("untouched", -1, [])`, `("carried", i, rest)` (held by `L_i`, `rest` the segments below the moved occurrence) or
        `("dropped", -1, [])`."""
        if not path or not path_goes_through(self.document, holder, path, self._old_parent().id, self.from_path[-1]):
            return "untouched", -1, []
        segments = split_path(path)
        for i, level in enumerate(self.from_chain.parts):
            tail = self.from_path[i:]
            if level.id == holder.id and segments[: len(tail)] == tail:
                return "carried", i, segments[len(tail):]
        return "dropped", -1, []

    def new_path(self, i: int, rest: list[str]) -> tuple[int, list[str]]:
        """A carried path's new segments, from the level `base` it is now read in: `L_i` itself when it is on the common chain
        (`i <= c`), else the lowest common level `L_c`."""
        base = min(i, self.common)
        return base, [*self.to_parent[base:], self.new_id, *rest]

    def lifted(self, i: int, path: str) -> list[str]:
        """An uncarried path of a record held by `L_i`, read from `min(i, c)` instead."""
        base = min(i, self.common)
        return [*self.from_path[base:i], *split_path(path)]

    def home(self, base: int, paths: list[list[str]]) -> int:
        """The lowest level (a depth on the target chain) that holds every one of `paths` (read from `base`): their common prefix,
        never into the moved occurrence or through a pattern copy (a mate there would apply to every copy)."""
        depth = base
        limit = len(self.to_parent)
        while depth < limit and PATTERN_SEGMENT not in self.to_parent[depth]:
            offset = depth - base
            segment = self.to_parent[depth]
            if not all(len(p) > offset and p[offset] == segment for p in paths):
                break
            depth += 1
        return depth

    def carry_mates(self, plan: MovePlan) -> None:
        additions: dict[str, list[Mate]] = {}
        for holder in list(self.document.parts.values()):
            kept: list[Mate] = []
            for mate in holder.mates:
                ref_paths = _mate_paths(mate)
                verdicts = [self.classify(holder, p) for p in ref_paths]
                if any(v[0] == "dropped" for v in verdicts):
                    plan.mates_dropped.append((holder.id, mate))
                    continue
                carried = [v for v in verdicts if v[0] == "carried"]
                if not carried:
                    kept.append(mate)
                    continue
                i = carried[0][1]
                base = min(i, self.common)
                new_paths: list[list[str]] = []
                for path, verdict in zip(ref_paths, verdicts):
                    if verdict[0] == "carried":
                        new_paths.append(self.new_path(verdict[1], verdict[2])[1])
                    elif i <= self.common:
                        new_paths.append(split_path(path))
                    else:
                        new_paths.append(self.lifted(i, path))
                depth = self.home(base, new_paths)
                home = self.to_chain.parts[depth]
                cut = depth - base
                rewritten = _with_paths(mate, ["/".join(p[cut:]) for p in new_paths])
                if home.id == holder.id:
                    kept.append(rewritten)
                    plan.mates_rewritten.append((holder.id, mate.id))
                else:
                    rewritten.id = str(uuid.uuid4())
                    additions.setdefault(home.id, []).append(rewritten)
                    plan.mates_moved.append((holder.id, mate.id, home.id, rewritten.id))
            holder.mates = kept
        for part_id, mates in additions.items():
            self.document.parts[part_id].mates.extend(mates)

    def carry_appearance_overrides(self, plan: MovePlan) -> None:
        """Held on the common chain: the path rewritten in place. Held below it (in the old parent's branch): to the target level,
        whose placements now hold the occurrence (the same key there is replaced). Through another placement: dropped."""
        target = self.to_chain.parts[-1]
        additions = []
        for holder in list(self.document.parts.values()):
            kept = []
            for override in holder.appearance_overrides:
                verdict, i, rest = self.classify(holder, override.path) if override.scope != "same_part" else ("untouched", -1, [])
                if verdict == "untouched":
                    kept.append(override)
                elif verdict == "dropped":
                    plan.appearance_overrides_dropped += 1
                elif i <= self.common:
                    kept.append(dataclasses.replace(override, path="/".join(self.new_path(i, rest)[1])))
                else:
                    additions.append(dataclasses.replace(override, path="/".join([self.new_id, *rest])))
            holder.appearance_overrides = kept
        if additions:
            keys = {_key(o) for o in additions}
            target.appearance_overrides = [o for o in target.appearance_overrides if _key(o) not in keys] + additions

    def carry_scene_overrides(self, plan: MovePlan) -> None:
        """A scene belongs to its Part, so an override is carried only when its scene's Part is on the common chain (the path
        rewritten; a transform set on the moved occurrence itself re-expressed in its new parent's frame, as the occurrence's own);
        any other override that reaches the moved occurrence is dropped."""
        relative = compose(invert_transform(self.to_chain.world[-1]), self.from_chain.world[-1])
        for holder in list(self.document.parts.values()):
            for index, scene in enumerate(holder.scenes):
                overrides = []
                for override in scene.overrides:
                    verdict, i, rest = self.classify(holder, override.path)
                    if verdict == "untouched":
                        overrides.append(override)
                    elif verdict == "dropped" or i > self.common:
                        plan.scene_overrides_dropped += 1
                    else:
                        transform = override.transform
                        if transform is not None and not rest:
                            transform = compose(relative, transform)
                        path = "/".join(self.new_path(i, rest)[1])
                        overrides.append(dataclasses.replace(override, path=path, transform=transform))
                holder.scenes[index] = dataclasses.replace(scene, overrides=overrides)


def _key(override) -> tuple:
    face = override.face
    return (override.path or "", override.scope, override.pattern_id, override.part_id, override.body_id, face.index if face else None)


def _mate_paths(mate: Mate) -> list[str]:
    """Every occurrence path a mate names, in a fixed order: each reference's own, then its mid-plane second face's when set."""
    paths: list[str] = []
    for ref in mate.references:
        paths.append(ref.occurrence_id)
        if ref.midplane is not None and ref.midplane.b_occurrence_id is not None:
            paths.append(ref.midplane.b_occurrence_id)
    return paths


def _with_paths(mate: Mate, paths: list[str]) -> Mate:
    """A copy of `mate` with its paths replaced, in `_mate_paths`' order."""
    queue = list(paths)
    references: list[MateEntityRef] = []
    for ref in mate.references:
        occurrence_id = queue.pop(0)
        midplane = ref.midplane
        if midplane is not None and midplane.b_occurrence_id is not None:
            midplane = dataclasses.replace(midplane, b_occurrence_id=queue.pop(0))
        references.append(dataclasses.replace(ref, occurrence_id=occurrence_id, midplane=midplane))
    return dataclasses.replace(mate, references=references)


def _require_root(document: Document, part_id: str) -> None:
    """422 `not_root` unless `part_id` is the document's root Part: every path is read from the root, so the mates above a focus are seen
    (a focused sub-assembly's id would drop them). The undo asks it too (D2-4): it is the same call's other half."""
    if document.root_part_id is not None and part_id != document.root_part_id:
        raise HTTPException(status_code=422, detail={"type": "not_root", "message": "name the document's root Part", "root_part_id": document.root_part_id})


def _refused(error: MoveRefused) -> HTTPException:
    return HTTPException(status_code=422, detail=error.detail)


@occurrence_moves_router.post("/parts/{part_id}/occurrence-moves", response_model=OccurrenceMoveResponse)
def move_occurrence(part_id: str, payload: OccurrenceMoveRequest, dry_run: bool = Query(False)) -> OccurrenceMoveResponse:
    """Spec section 16. `part_id` is the document's root Part (inside Make Focus or Edit Alone too, so mates above the shown tree
    are seen); every path is read from it."""
    from app.document.router import _mate_response  # router imports this module

    document = get_document()
    root = get_part_or_404(part_id)
    _require_root(document, part_id)
    try:
        shadow, plan = plan_move(document, root, list(payload.from_), list(payload.to_parent), payload.before, payload.folder_id)
    except MoveRefused as error:
        raise _refused(error) from None
    before_states = {pid: assembly_state_to_dict(part) for pid, part in document.parts.items()}
    after_states = {pid: assembly_state_to_dict(part) for pid, part in shadow.parts.items()}
    changed = [pid for pid in document.parts if before_states[pid] != after_states[pid]]
    undo = None
    if changed and not dry_run:
        undo = OccurrenceMoveUndo(
            parts=[OccurrenceMoveUndoPart(part_id=pid, before=before_states[pid], after=after_states[pid]) for pid in changed]
        )
    # The whole answer is built before the commit (manager review, item 5): nothing after the commit can fail, so a move is never made
    # without its undo.
    answer = OccurrenceMoveResponse(
        dry_run=dry_run,
        kind=plan.kind if changed or plan.kind == KIND_NONE else KIND_NONE,
        changed=bool(changed),
        occurrence_id=plan.occurrence_id,
        path=plan.path,
        old_parent_part_id=plan.old_parent.id,
        target_part_id=plan.target.id,
        old_parent_placements=_placements(document, root, document.parts[plan.old_parent.id]),
        target_placements=_placements(document, root, document.parts[plan.target.id]),
        mates_rewritten=[OccurrenceMoveMateRewritten(part_id=p, mate_id=m) for p, m in plan.mates_rewritten],
        mates_moved=[
            OccurrenceMoveMateMoved(old_part_id=op, old_id=oi, new_part_id=np_, new_id=ni) for op, oi, np_, ni in plan.mates_moved
        ],
        mates_dropped=[OccurrenceMoveMateDropped(part_id=p, mate=_mate_response(m)) for p, m in plan.mates_dropped],
        appearance_overrides_dropped=plan.appearance_overrides_dropped,
        scene_overrides_dropped=plan.scene_overrides_dropped,
        changed_part_ids=changed,
        undo=undo,
    )
    if undo is not None:
        for pid in changed:  # the commit: plain assignments, nothing here can fail part-way
            real, done = document.parts[pid], shadow.parts[pid]
            real.occurrences, real.mates, real.tree_folders = done.occurrences, done.mates, done.tree_folders
            real.appearance_overrides, real.scenes = done.appearance_overrides, done.scenes
    return answer


@occurrence_moves_router.post("/parts/{part_id}/occurrence-moves/undo", response_model=OccurrenceMoveUndoResponse)
def undo_occurrence_move(part_id: str, payload: OccurrenceMoveUndo) -> OccurrenceMoveUndoResponse:
    """Puts every Part the move changed back exactly as it was (ids included). 409 `stale_undo` when one of them has changed since
    the move (or is gone); 422 `invalid_undo` for a snapshot that does not read. All or nothing."""
    document = get_document()
    get_part_or_404(part_id)
    _require_root(document, part_id)
    known = set(document.parts)
    stale = [entry.part_id for entry in payload.parts if entry.part_id not in known or not _still_as_left(document, entry, known)]
    if stale:
        raise HTTPException(
            status_code=409, detail={"type": "stale_undo", "message": "a Part changed since the move", "part_ids": stale}
        )
    try:
        states = [(document.parts[e.part_id], assembly_state_from_dict(e.before, document.parts[e.part_id], known)) for e in payload.parts]
    except NativeFormatError as error:
        raise HTTPException(status_code=422, detail={"type": "invalid_undo", "message": str(error)}) from None
    # A Part the move did not change (the moved component's own, say) may since have been made to place the old parent: putting the
    # occurrence back would then close a cycle, which nothing else would stop. Checked on the document as the undo would leave it.
    after = Document(
        id=document.id,
        parts={**document.parts, **{part.id: dataclasses.replace(part, occurrences=state.occurrences) for part, state in states}},
        root_part_id=document.root_part_id,
    )
    cyclic = [part.id for part, _ in states if _places(after, after.parts[part.id], part.id)]
    if cyclic:
        raise HTTPException(
            status_code=409,
            detail={"type": "stale_undo", "message": "putting it back would place a Part inside itself", "part_ids": cyclic},
        )
    for part, state in states:
        part.occurrences, part.mates, part.tree_folders = state.occurrences, state.mates, state.tree_folders
        part.appearance_overrides, part.scenes = state.appearance_overrides, state.scenes
    return OccurrenceMoveUndoResponse(restored_part_ids=[e.part_id for e in payload.parts])
