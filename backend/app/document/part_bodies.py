"""The Bodies of a Part while it is rebuilt, by Body id. No OCCT here."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Iterable


@dataclass(frozen=True)
class Copy:
    """What a Body that was made as a copy was made from. `of`: the id of the Body that is no copy. `made_by`: (Feature, instance) of each
    copying on the way, the first one first. `mirrored`: it is the mirror image of `of`."""

    of: str
    made_by: tuple[tuple[str, int], ...] = ()
    mirrored: bool = False

    def again(self, feature_id: str, instance: int, mirrored: bool) -> "Copy":
        return Copy(self.of, (*self.made_by, (feature_id, instance)), self.mirrored != mirrored)


class PartBodies(dict):
    """A plain dict of Bodies, with beside it each 3D sketch as it was solved at its own place in the history (`sketches_3d`, by Feature
    id). A tube is swept along a sketch as the sketch stood then, whatever has been done to the Part's Bodies in between.

    Beside it too, for the cut list of a fabrication: which Body each copy was made from (`copies`, by the copy's Body id), and what has been
    joined into a Body (`inside`, by its id). Ask with `copy_of` and `joined_into`: they answer for the pieces of a split Body too.

    Copy one with `PartBodies(other)`: `dict(other)` and `other.copy()` leave all that out, and the sketches are then solved against the
    Bodies at hand."""

    def __init__(self, other: dict[str, Any] | None = None):
        super().__init__(other or {})
        self.sketches_3d: dict[str, Any] = dict(getattr(other, "sketches_3d", {}))
        self.copies: dict[str, Copy] = dict(getattr(other, "copies", {}))
        self.inside: dict[str, frozenset[Copy]] = dict(getattr(other, "inside", {}))

    def copy_of(self, body_id: str) -> Copy | None:
        return _of_it_or_what_it_was_split_from(self.copies, body_id)

    def joined_into(self, body_id: str) -> frozenset[Copy]:
        return _of_it_or_what_it_was_split_from(self.inside, body_id) or frozenset()

    def add_copy(self, body_id: str, source_id: str, feature_id: str, instance: int, mirrored: bool) -> None:
        """`body_id` is made as a copy of `source_id`, with all that has been joined into that one."""
        self.copies[body_id] = (self.copy_of(source_id) or Copy(source_id)).again(feature_id, instance, mirrored)
        inside = frozenset(one.again(feature_id, instance, mirrored) for one in self.joined_into(source_id))
        if inside:
            self.inside[body_id] = inside

    def add_joined(self, body_id: str, source_ids: Iterable[str], feature_id: str, instance: int, mirrored: bool) -> None:
        """Copies of `source_ids` are made and joined into `body_id` at once: they are never Bodies of their own."""
        made = set(self.joined_into(body_id))
        for source_id in source_ids:
            for one in (self.copy_of(source_id) or Copy(source_id), *self.joined_into(source_id)):
                made.add(one.again(feature_id, instance, mirrored))
        self.inside[body_id] = frozenset(made)

    def join(self, body_id: str, others: Iterable[str]) -> None:
        """The Bodies `others` become part of `body_id`, one of them or not."""
        made = set(self.joined_into(body_id))
        for other in others:
            made |= self.joined_into(other)
            if other != body_id:
                made.add(self.copy_of(other) or Copy(other))
        if made:
            self.inside[body_id] = frozenset(made)


def _of_it_or_what_it_was_split_from(found: dict[str, Any], body_id: str) -> Any:
    while body_id not in found and "#" in body_id:
        body_id = body_id.rpartition("#")[0]
    return found.get(body_id)
