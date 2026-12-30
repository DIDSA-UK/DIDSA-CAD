"""Wrap feature HTTP routes (create, update, the unrolled face), in their own file like `spring_routes.py`: they share the document router's
helpers, so `router.py` includes `wrap_router` after its own definitions. Do not import this module directly."""

import dataclasses
import uuid

from fastapi import APIRouter, HTTPException, Query

from app.document.extrude import refuse_loop
from app.document.feature_insert import takes_insert_before
from app.document.graph import base_feature_id
from app.document.models import Feature, MergeFeature, Part, Produces, SplitFeature, SubShapeRef, SubShapeType, WrapFeature
from app.document.router import _feature_response, _require_closed_sketch_feature, _sketch_entity_ref_to_domain, _subshape_ref_to_domain
from app.document.schemas import UnrolledFaceResponse, WrapFeatureCreate, WrapFeatureResponse, WrapFeatureUpdate
from app.document.store import get_part_or_404
from app.document.wrap import resolve_wrap, unrolled_face, wrap_error

wrap_router = APIRouter()


@wrap_router.post("/parts/{part_id}/wrap-features", response_model=WrapFeatureResponse, status_code=201)
@takes_insert_before
def create_wrap_feature(part_id: str, payload: WrapFeatureCreate) -> WrapFeatureResponse:
    """Lays a sketch on a round face. Built before it is kept; the refusals are in docs/wrap-worker-briefs.md."""
    part = get_part_or_404(part_id)
    _require_closed_sketch_feature(part, payload.sketch_feature_id)
    feature = WrapFeature(
        id=str(uuid.uuid4()),
        sketch_feature_id=payload.sketch_feature_id,
        profile_refs=[_sketch_entity_ref_to_domain(ref) for ref in payload.profile_refs],
        face_ref=_subshape_ref_to_domain(payload.face_ref),
        output=payload.output,
        height=payload.height,
        other_side=payload.other_side,
        turn_degrees=payload.turn_degrees,
        mirrored=payload.mirrored,
    )
    resolve_wrap(part, feature)
    part.add_feature(feature)
    return _feature_response(part, feature)


def _get_wrap_feature_or_404(part: Part, feature_id: str) -> WrapFeature:
    feature = part.get_feature(feature_id)
    if not isinstance(feature, WrapFeature):
        raise HTTPException(status_code=404, detail="Wrap feature not found")
    return feature


def _is_used_as_a_solid(part: Part, feature_id: str) -> bool:
    """Whether a feature cuts, joins or splits the body `feature_id` made, or cuts with it. It would leave nothing of a surface. (A Delete Body
    takes surfaces too, and what stands on a face of it is left out with a reason.)"""
    return any(base_feature_id(body_id) == feature_id for other in part.features for body_id in _solids_used(other))


def _solids_used(feature: Feature) -> list[str]:
    if isinstance(feature, MergeFeature):
        return feature.body_ids
    if isinstance(feature, SplitFeature):
        return [feature.target_body_id]
    return [*getattr(feature, "target_body_ids", ()), *getattr(feature, "tool_body_ids", ())]


@wrap_router.patch("/parts/{part_id}/wrap-features/{feature_id}", response_model=WrapFeatureResponse)
def update_wrap_feature(part_id: str, feature_id: str, payload: WrapFeatureUpdate) -> WrapFeatureResponse:
    """Omitted fields keep their values; the changed wrap is built before anything is stored."""
    part = get_part_or_404(part_id)
    feature = _get_wrap_feature_or_404(part, feature_id)
    changes = {
        name: getattr(payload, name)
        for name in ("output", "height", "other_side", "turn_degrees", "mirrored")
        if getattr(payload, name) is not None
    }
    if payload.profile_refs is not None:
        changes["profile_refs"] = [_sketch_entity_ref_to_domain(ref) for ref in payload.profile_refs]
    if payload.face_ref is not None:
        changes["face_ref"] = _subshape_ref_to_domain(payload.face_ref)
    candidate = dataclasses.replace(feature, **changes)
    _require_closed_sketch_feature(part, candidate.sketch_feature_id)
    if candidate.produces == Produces.SURFACE and feature.produces != Produces.SURFACE and _is_used_as_a_solid(part, feature.id):
        raise wrap_error("wrap_solid_in_use")
    refuse_loop(part, candidate)
    resolve_wrap(part, candidate)
    for name in changes:
        setattr(feature, name, getattr(candidate, name))
    return _feature_response(part, feature)


@wrap_router.get("/parts/{part_id}/bodies/{body_id}/faces/{index}/unrolled", response_model=UnrolledFaceResponse)
def get_unrolled_face(
    part_id: str, body_id: str, index: int, sketch_feature_id: str, rollback_excluded_feature_ids: list[str] = Query(default=[])
) -> UnrolledFaceResponse:
    """A round face laid flat in a sketch's coordinates, for the app to show what a wrap of that sketch has to fit on.
    `rollback_excluded_feature_ids` as for the mesh whose face `index` was picked (editing an earlier wrap)."""
    part = get_part_or_404(part_id)
    face_ref = SubShapeRef(body_id=body_id, shape_type=SubShapeType.FACE, index=index)
    outline, period = unrolled_face(part, face_ref, sketch_feature_id, frozenset(rollback_excluded_feature_ids))
    return UnrolledFaceResponse(outline=outline, period=period)
