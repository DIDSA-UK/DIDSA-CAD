"""Insert a feature at a point (`docs/assembly-tree/spec.md` section 13, "A feature made while rolled back"; tree overhaul scope 14.2,
D3, #17): the optional query parameter `insert_before=<feature id>` on every route that adds a Feature, on the coarse previews, on
`DELETE /parts/{id}/features/{feature_id}` (a client's preview of a create is a real feature it deletes again) and on the AI plan's
validate call.

One decorator does it for every route (`takes_insert_before`). While the route runs it reads a request-scoped stand-in for the Part
(`get_part_or_404`, `app.document.store.part_stand_in`) whose features stop just before `insert_before`: every check and build the
route makes sees the Part as it was at that point (the anchor and every later feature left out, as `rollback_excluded_feature_ids`
leaves them out of a mesh), and whatever the route appends lands there. When the route returns, its features go into the real list in
one step, just before the anchor; the later features rebuild on the next build (a later feature that loses a reference shows
`lost_reference`, as for any edit upstream of it). A failed route changes no feature list. Without the parameter nothing changes.

The real Part is never cut (manager review of D2+D3, finding 1): another request (the presenter's own GETs, a save) and a background
job's thread read the whole history while the route runs, and see the new feature once it is spliced in.
"""

from __future__ import annotations

import copy
import dataclasses
import functools
import inspect
import threading
import typing
from contextlib import contextmanager
from contextvars import ContextVar
from typing import Iterator

from fastapi import HTTPException, Query

from app.document.models import Part
from app.document.store import get_part_or_404, part_stand_in

_DESCRIPTION = (
    "Rolled back (spec 13): make the feature as if the history stopped just before this feature, and store it there; the later "
    "features rebuild after it. Absent: at the end."
)


# Splicing the new features into the real list and a background job's append (`app.document.jobs`, from its own thread, outside
# the request lock) take this lock, so neither loses the other's change.
_splice_lock = threading.Lock()
# The insertion the current request is making: (the stand-in, the real Part, the anchor's index in the real list).
_insertion: ContextVar[tuple | None] = ContextVar("feature_insertion", default=None)


def _anchor_index(part: Part, insert_before: str) -> int:
    index = next((i for i, feature in enumerate(part.features) if feature.id == insert_before), None)
    if index is None:
        raise HTTPException(
            status_code=422,
            detail={"type": "insert_before_not_found", "message": "insert_before is not a feature of this Part", "feature_id": insert_before},
        )
    return index


@contextmanager
def feature_insert_point(part: Part, insert_before: str) -> Iterator[Part]:
    """While the block runs, the request reads a stand-in for `part` (`get_part_or_404`) whose features stop just before
    `insert_before`; the real Part is never cut, so a save, a mesh or a job reading it meanwhile sees the whole history. When the block
    ends without an error, the stand-in's features (the prefix, plus whatever the route made or removed) are put in the real list in one
    step, before the anchor and everything after it, and any other field the route changed on the stand-in (replaced, or its list, dict or set changed in place) is copied over. After an
    error nothing of the real Part has changed: the stand-in owns its own copy of every container."""
    with _splice_lock:
        index = _anchor_index(part, insert_before)
        # The stand-in owns a copy of every list, dict and set the Part holds (the items are shared): a route's in-place change
        # (`body_appearances.setdefault`, `hidden_feature_ids.add`, `face_appearances.append`) reaches the stand-in only, so a route that
        # fails leaves the real Part's containers as they were (D2-7).
        stand_in = dataclasses.replace(part, features=part.features[:index], **_copied_containers(part))
    # Each other field as the stand-in started (a second copy, to compare with): only a field the route itself changed, replaced or
    # changed in place, is copied back, so a change another request or a job made to the real Part meanwhile is kept.
    started = {f.name: _copy_of(getattr(stand_in, f.name)) for f in dataclasses.fields(Part) if f.name != "features"}
    token = _insertion.set((stand_in, part, index))
    try:
        with part_stand_in(part.id, stand_in):
            yield stand_in
    finally:
        _insertion.reset(token)
    with _splice_lock:
        part.features = [*stand_in.features, *part.features[index:]]
        for name, value in started.items():
            now = getattr(stand_in, name)
            if (now != value) if isinstance(value, _CONTAINERS) else (now is not value):
                setattr(part, name, now)


_CONTAINERS = (list, dict, set)


def _copy_of(value):
    return copy.copy(value) if isinstance(value, _CONTAINERS) else value


def _copied_containers(part: Part) -> dict:
    return {f.name: copy.copy(getattr(part, f.name)) for f in dataclasses.fields(Part) if f.name != "features" and isinstance(getattr(part, f.name), _CONTAINERS)}


def append_feature(part: Part, feature) -> None:
    """`part.add_feature` for a caller outside the request (a background job), never lost to a splice made at the same moment."""
    with _splice_lock:
        part.add_feature(feature)


def held_back_features(part: Part) -> list:
    """When `part` is the current request's stand-in: the real Part's features from the anchor on (what the whole history still has
    after the bar). Else empty."""
    insertion = _insertion.get()
    if insertion is None or insertion[0] is not part:
        return []
    _, real, index = insertion
    return list(real.features[index:])


def _with_parameter(endpoint, wrapper):
    """`wrapper` given `endpoint`'s signature plus a keyword-only `insert_before` query parameter (annotations resolved, so FastAPI
    reads them in the endpoint's own module)."""
    hints = typing.get_type_hints(endpoint, include_extras=True)
    signature = inspect.signature(endpoint)
    parameters = [p.replace(annotation=hints.get(p.name, p.annotation)) for p in signature.parameters.values()]
    parameters.append(
        inspect.Parameter(
            "insert_before", inspect.Parameter.KEYWORD_ONLY, default=Query(None, description=_DESCRIPTION), annotation=typing.Optional[str]
        )
    )
    # The return annotation as written (`-> None` must stay `None`, not `NoneType`, or FastAPI reads it as a response model).
    wrapper.__signature__ = signature.replace(parameters=parameters)
    return wrapper


def takes_insert_before(endpoint):
    """Route decorator (under the `@router.post(...)` line): the route takes `insert_before` (module docstring). The route's path
    must have `{part_id}`."""

    @functools.wraps(endpoint)
    def wrapper(*args, insert_before: str | None = None, **kwargs):
        if not insert_before:  # absent, or `?insert_before=` (empty: absent, as `""` is for a move's `folder_id`)
            return endpoint(*args, **kwargs)
        part = get_part_or_404(kwargs["part_id"])
        with feature_insert_point(part, insert_before):
            return endpoint(*args, **kwargs)

    return _with_parameter(endpoint, wrapper)


def refuses_insert_before(endpoint):
    """For a route that adds its feature later, from a background job (the bevel pair and planetary gear jobs): `insert_before` is
    refused (422 `insert_before_unsupported`) rather than ignored, so a client never gets a feature at the end it meant at the bar."""

    @functools.wraps(endpoint)
    def wrapper(*args, insert_before: str | None = None, **kwargs):
        if insert_before:
            raise HTTPException(
                status_code=422,
                detail={"type": "insert_before_unsupported", "message": "this feature is made by a background job and is always appended"},
            )
        return endpoint(*args, **kwargs)

    return _with_parameter(endpoint, wrapper)
