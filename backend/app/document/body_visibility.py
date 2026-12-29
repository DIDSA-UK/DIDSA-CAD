"""Hide / Show of one Body (bug report 2026-12-29, brief A). The one place that answers "is this Body hidden" and that changes the answer.

A Body is hidden when the Feature that made it is in `Part.hidden_feature_ids`, or it is itself in `Part.hidden_body_ids`. The second set
only ever holds some of the Bodies of a Feature that made several (`<feature id>#0`, `#1`...): a Feature with one Body has that Body's id, so
it is hidden as the Feature, and when every Body of a Feature is hidden the Feature is. No OCCT here: the caller says which Bodies there are."""

from __future__ import annotations

from collections.abc import Iterable

from app.document.graph import base_feature_id
from app.document.models import Part


def body_is_hidden(part: Part, body_id: str, also_hidden: frozenset[str] | set[str] = frozenset()) -> bool:
    """`also_hidden`: Feature ids that this request alone hides (the mesh routes' query parameter)."""
    feature_id = base_feature_id(body_id)
    return feature_id in part.hidden_feature_ids or feature_id in also_hidden or body_id in part.hidden_body_ids


def set_features_hidden(part: Part, feature_ids: set[str], hidden: bool) -> None:
    """Hide or Show of whole Features: what was said of their Bodies one by one no longer counts."""
    if hidden:
        part.hidden_feature_ids |= feature_ids
    else:
        part.hidden_feature_ids -= feature_ids
    part.forget_hidden_bodies(feature_ids)


def set_bodies_hidden(part: Part, body_ids: set[str], hidden: bool, current_body_ids: Iterable[str]) -> None:
    """Hide or Show of single Bodies, given every Body the Part has now. An id that is not one of them changes nothing, except the bare id
    of a Feature, which is that Feature."""
    features = {f.id for f in part.features}
    whole = body_ids & features
    if whole:
        set_features_hidden(part, whole, hidden)
    siblings: dict[str, set[str]] = {}
    for body_id in current_body_ids:
        siblings.setdefault(base_feature_id(body_id), set()).add(body_id)
    for feature_id, of_feature in siblings.items():
        targets = (body_ids & of_feature) - whole
        if not targets or feature_id not in features or feature_id in whole:
            continue
        if hidden:
            if feature_id in part.hidden_feature_ids:
                continue
            part.hidden_body_ids |= targets
            if of_feature <= part.hidden_body_ids:
                set_features_hidden(part, {feature_id}, True)
        elif feature_id in part.hidden_feature_ids:
            set_features_hidden(part, {feature_id}, False)
            part.hidden_body_ids |= of_feature - targets
        else:
            part.hidden_body_ids -= targets
