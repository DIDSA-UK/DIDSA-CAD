"""The Bodies of a Part while it is rebuilt, by Body id. No OCCT here."""

from __future__ import annotations

from typing import Any


class PartBodies(dict):
    """A plain dict of Bodies, with beside it each 3D sketch as it was solved at its own place in the history (`sketches_3d`, by Feature
    id). A tube is swept along a sketch as the sketch stood then, whatever has been done to the Part's Bodies in between.

    Copy one with `PartBodies(other)`: `dict(other)` and `other.copy()` leave the sketches out, and they are then solved against the
    Bodies at hand."""

    def __init__(self, other: dict[str, Any] | None = None):
        super().__init__(other or {})
        self.sketches_3d: dict[str, Any] = dict(getattr(other, "sketches_3d", {}))
