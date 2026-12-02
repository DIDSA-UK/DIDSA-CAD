"""Insert a feature at a point (`docs/assembly-tree/spec.md` section 13, "A feature made while rolled back"; tree overhaul scope 14.2,
D3, #17): the optional query parameter `insert_before=<feature id>` on every route that adds a Feature, on the coarse previews, on
`DELETE /parts/{id}/features/{feature_id}` (a client's preview of a create is a real feature it deletes again) and on the AI plan's
validate call.

One decorator does it for every route (`takes_insert_before`). While the route runs, the Part's feature list is cut just before
`insert_before`: every check and build the route makes sees the Part as it was at that point (the anchor and every later feature
left out, as `rollback_excluded_feature_ids` leaves them out of a mesh), and whatever the route appends lands there. When the route
returns (or fails), the later features are put back after it, so the new feature is stored just before the anchor and the later
features rebuild on the next build (a later feature that loses a reference shows `lost_reference`, as for any edit upstream of it).
Without the parameter nothing changes.

The route runs under the session's request lock (`app.session_hooks`: every non-GET of a session is serialised), so no other edit
sees the shortened list; a plain GET of the same session that arrives while the route runs could, as it can see any edit half made.
"""

from __future__ import annotations

import functools
import inspect
import threading
import typing
from contextlib import contextmanager
from typing import Iterator

from fastapi import HTTPException, Query

from app.document.models import Part
from app.document.store import get_part_or_404

_DESCRIPTION = (
    "Rolled back (spec 13): make the feature as if the history stopped just before this feature, and store it there; the later "
    "features rebuild after it. Absent: at the end."
)


# The features held back while a Part's list is cut, by Part object. A background job (`app.document.jobs`) adds its feature from
# its own thread, outside the request lock: `append_feature` puts it after them, at the end, where it belongs.
_cut_lock = threading.Lock()
_held_back: dict[int, list] = {}


def _anchor_index(part: Part, insert_before: str) -> int:
    index = next((i for i, feature in enumerate(part.features) if feature.id == insert_before), None)
    if index is None:
        raise HTTPException(
            status_code=422,
            detail={"type": "insert_before_not_found", "message": "insert_before is not a feature of this Part", "feature_id": insert_before},
        )
    return index


@contextmanager
def feature_insert_point(part: Part, insert_before: str) -> Iterator[None]:
    """The Part's features cut just before `insert_before` for the duration; whatever the route appends meanwhile lands before it."""
    with _cut_lock:
        index = _anchor_index(part, insert_before)
        later = part.features[index:]
        part.features = part.features[:index]
        _held_back[id(part)] = later
    try:
        yield
    finally:
        with _cut_lock:
            del _held_back[id(part)]
            part.features = [*part.features, *later]


def append_feature(part: Part, feature) -> None:
    """`part.add_feature` for a caller outside the request (a background job): at the very end, after any features held back."""
    with _cut_lock:
        held = _held_back.get(id(part))
        if held is not None:
            held.append(feature)
        else:
            part.add_feature(feature)


def held_back_features(part: Part) -> list:
    """The features after the cut while `part`'s list is cut (empty otherwise): what the whole history still has after it."""
    with _cut_lock:
        return list(_held_back.get(id(part), []))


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
        if insert_before is None:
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
        if insert_before is not None:
            raise HTTPException(
                status_code=422,
                detail={"type": "insert_before_unsupported", "message": "this feature is made by a background job and is always appended"},
            )
        return endpoint(*args, **kwargs)

    return _with_parameter(endpoint, wrapper)
