"""Fabrication HTTP routes (docs/fabrications-worker-briefs.md, "The API"): make one, read it, put a whole state in its place, the ways to
make one of its joints, and the cut list of a Part. In their own file like `sketch_3d_routes.py`; do not import this module directly, `router.py` includes
`fabrication_router` after its own definitions. From lines to a frame is `app.document.fabrication`."""

from __future__ import annotations

import copy
import dataclasses
import logging
import uuid

from fastapi import APIRouter, HTTPException, Request, Response
from pydantic import TypeAdapter

from app.document.ai_plan_fabrication import build as build_plan_fabrication
from app.document.ai_plan_schemas import FabricationStep
from app.document.ai_plan_sketch_3d import PlanSketchError
from app.document.cut_list import bodies_before, item_numbers, part_cut_list
from app.document.extrude import compute_part_bodies, refuse_loop
from app.document.fabrication import (
    FAILED,
    NO_LENGTH,
    NOT_STRAIGHT,
    Read,
    body_id_of,
    made_frame,
    members_of,
    named_copies,
    read_lines,
    with_steady_ids,
    with_ways,
)
from app.document.feature_insert import takes_insert_before
from app.document.graph import base_feature_id
from app.document.mesh import DEFAULT_MESH_QUALITY
from app.document.mesh_cache import keyed_mesh
from app.document.models import FabricationFeature, Feature, Part, Sketch3DFeature, SketchOrEdgeRef, SubShapeType
from app.document.router import _feature_response, _sketch_or_edge_ref_to_domain, _sketch_or_edge_ref_to_schema
from app.document.schemas import (
    CutListRequest,
    CutListResponse,
    FabricationFeatureCreate,
    FabricationFeatureResponse,
    FabricationFromPlanResponse,
    FabricationJointOption,
    FabricationJointOptionsRequest,
    FabricationOptionBody,
    FabricationStateSchema,
    FabricationStateUpdate,
    SketchOrEdgeRefSchema,
)
from app.document.store import get_part_or_404
from app.fabrication.build import BUILD_ERRORS, Fabrication, Member
from app.fabrication.cut_list import Buying, Item, bars_for, csv_file
from app.fabrication.layout import Note
from app.fabrication.options import joint_options
from app.fabrication.placement import resolve_up
from app.fabrication.state import FabricationState, InvalidState, MemberChoice, state_from_dict, state_to_dict
from app.sections.check import check_dims
from app.sketch.models import SketchEntityType

logger = logging.getLogger(__name__)

fabrication_router = APIRouter()

_NO_CHOICE = MemberChoice()


# --- Reading a state that is sent -----------------------------------------------------------------------------------------------------------


def _refusal(type: str, **more) -> HTTPException:
    return HTTPException(status_code=422, detail={"type": type, **more})


def _line_to_domain(schema: dict) -> SketchOrEdgeRef:
    """Refuses what can be no straight line, whatever becomes of the Part."""
    ref = _sketch_or_edge_ref_to_domain(SketchOrEdgeRefSchema.model_validate(schema))
    if ref == SketchOrEdgeRef():
        raise InvalidState("invalid_state", "A line is not named in full.")
    flat, edge = ref.sketch_entity_ref, ref.edge_ref
    if ref.curve_feature_id is not None or (flat is not None and flat.entity_type != SketchEntityType.LINE) or (edge is not None and edge.shape_type != SubShapeType.EDGE):
        raise _refusal("not_a_straight_line")
    return ref


def _state_to_domain(part: Part, schema: FabricationStateSchema, feature: FabricationFeature | None) -> FabricationState:
    """Checked. A section that is stored already is taken as it is: it may be from a time when our checks let it through."""
    try:
        state = state_from_dict(schema.model_dump(by_alias=True), _line_to_domain)
    except InvalidState as error:
        raise _refusal(error.type, reason=error.reason) from None
    known = [used.section for used in feature.state.sections] if feature is not None else []
    for used in state.sections:
        if used.section.shape != "own" and used.section not in known:
            check_dims(used.section.shape, used.section.dims)
    if feature is None:
        return with_steady_ids(part, state)
    had: set[str] = feature.__dict__.setdefault("_had_copies", set())  # kept like `_had_edges`, below
    had |= named_copies(feature.state)
    return with_steady_ids(part, state, had)


def _as_it_was_named(feature: FabricationFeature, state: FabricationState) -> FabricationState:
    """A request names an edge by its index only, which may have moved on since. A source keeps its id, and what it takes from the Part never
    changes, so an edge that a source has or had is still that one (as for a 3D sketch, `sketch_3d_routes._Had`). What it had is kept on the
    Feature but is not a field of it, so it is not saved."""
    had: dict[str, SketchOrEdgeRef] = feature.__dict__.setdefault("_had_edges", {})
    had.update({source.id: source.line for source in feature.state.sources if source.line is not None and source.line.edge_ref is not None})

    def known(source):
        edge, before = source.line.edge_ref if source.line is not None else None, had.get(source.id)
        if edge is None or before is None or before.edge_ref.body_id != edge.body_id:
            return source
        return dataclasses.replace(source, line=before)

    return dataclasses.replace(state, sources=tuple(known(source) for source in state.sources))


def _with_stored_ups(state: FabricationState, stored: FabricationState) -> FabricationState:
    """What is filled in when a state leaves it out: which way up a member is, from the stored state. The rest is as sent, but for the way of
    an edge (`with_ways`)."""
    stored_ups = {member: choice.up for member, choice in stored.members.items() if choice.up is not None}
    missing = {member: up for member, up in stored_ups.items() if state.members.get(member, _NO_CHOICE).up is None}
    members = {member: dataclasses.replace(state.members.get(member, _NO_CHOICE), up=up) for member, up in missing.items()}
    return dataclasses.replace(state, members={**state.members, **members})


def _without_strangers(part: Part, state: FabricationState, sent: FabricationState, read: Read) -> FabricationState:
    """Without what `_with_stored_ups` added for members that this state does not have: an old state put back is that state again."""
    here = {line.id for line in read.lines} | {member for _, member, _ in read.lost} | set(sent.members)
    for index, member, _ in read.lost:
        if member is None:  # a whole sketch whose plane is gone, say: its lines are still known
            here |= members_of(part, state.sources[index])
    return dataclasses.replace(state, members={member: choice for member, choice in state.members.items() if member in here})


# --- Answers --------------------------------------------------------------------------------------------------------------------------------


def _warning(note: Note) -> dict:
    return {"code": note.code, "message": note.message, "member_ids": list(note.member_ids), "ends": list(note.ends)}


def _response(
    part: Part, feature: FabricationFeature, read: Read, frame: Fabrication, stored: Part | None = None, numbered: bool = True
) -> FabricationFeatureResponse:
    """`stored`: the Part as it is, where `part` is one that is only tried. `numbered`: with the numbers of the cut list."""
    item_of = item_numbers(stored or part, {feature.id: (read, frame)}) if numbered else {}
    line_of = {line.id: line for line in read.lines}

    def member(one: Member) -> dict:
        # The line it is named after, which a bent piece is built by: not always the first that it runs along.
        named, body_id = one.id.partition("_")[0], body_id_of(feature.id, one.id)
        material = part.material_with_section(body_id, read.section_of[named].material)
        return {
            "id": one.id,
            "line_ids": list(one.line_ids),
            "body_id": body_id,
            "source_id": read.source_of[named].id,
            "section": read.section_of[named].key,
            "start": one.start,
            "end": one.end,
            "up": resolve_up(line_of[named])[0],
            "length_mm": one.length,
            "mass_kg": one.volume * material.density_g_cm3 * 1e-6 if material is not None else None,
            "item": item_of.get(body_id),
            "ends": [dataclasses.asdict(end) for end in one.ends],
        }

    paths = {}
    for index, _, why in read.lost:
        line = feature.state.sources[index].line
        of = "sketch_feature_id" if line is None else "line." + next(name for name in ("edge_ref", "sketch_3d_ref", "sketch_entity_ref") if getattr(line, name) is not None)
        if line is not None or why != NO_LENGTH:
            paths[f"state.sources[{index}].{of}"] = why
    return FabricationFeatureResponse.model_validate(
        {
            "id": feature.id,
            "state": state_to_dict(read.with_ups(feature.state), lambda ref: _sketch_or_edge_ref_to_schema(ref).model_dump()),
            "unsaved_up": bool(read.unsaved_up),
            "members": [member(one) for one in frame.members],
            "joints": [dataclasses.asdict(joint) for joint in frame.joints],
            "warnings": [_warning(note) for note in (*read.notes, *frame.notes)],
            "locked": part.is_locked(feature.id),
            "produces": feature.produces,
            "has_lost_reference": bool(paths),
            "lost_references": list(paths),
            "reference_reasons": paths,
        }
    )


def fabrication_feature_response(part: Part, feature: FabricationFeature, numbered: bool = True) -> FabricationFeatureResponse:
    """The frame as it is in the Part now: for the feature list, too."""
    return _response(part, feature, *made_frame(part, feature.state, bodies_before(part, feature)), numbered=numbered)


# --- The calls ------------------------------------------------------------------------------------------------------------------------------


@fabrication_router.post("/parts/{part_id}/fabrication-features", response_model=FabricationFeatureResponse, status_code=201)
@takes_insert_before
def create_fabrication_feature(part_id: str, payload: FabricationFeatureCreate) -> FabricationFeatureResponse:
    """Built before it is kept. Nothing can depend on it yet, so it cannot make a loop."""
    part = get_part_or_404(part_id)
    state = _state_to_domain(part, payload.state, None)
    read, frame = made_frame(part, state, compute_part_bodies(part))
    for index, member, why in read.lost:
        source = state.sources[index]
        if why == NOT_STRAIGHT:
            raise _refusal("not_a_straight_line", source_id=source.id)
        if source.line is not None or member is None:
            raise _refusal("line_missing", source_id=source.id, reason=why)
    if not read.lines:
        raise _refusal("no_lines")
    if not frame.members:
        raise _refusal("fabrication_failed", reason=frame.notes[0].message if frame.notes else FAILED)
    feature = FabricationFeature(id=str(uuid.uuid4()), state=read.with_ups(state))
    part.add_feature(feature)
    return _feature_response(part, feature)


@fabrication_router.post("/parts/{part_id}/ai-fabrication-features", response_model=FabricationFromPlanResponse, status_code=201)
@takes_insert_before
def create_fabrication_feature_from_plan(part_id: str, payload: FabricationStep) -> FabricationFromPlanResponse:
    """Makes the frame of an AI plan's `fabrication` step: what the dry run checked, built the same way (`ai_plan_fabrication`). Its
    `sketch` is the id of the 3D sketch feature that the plan's `sketch_3d` step became."""
    part = get_part_or_404(part_id)
    sketch = part.get_feature(payload.sketch)
    if not isinstance(sketch, Sketch3DFeature):
        raise HTTPException(status_code=404, detail="3D sketch feature not found")
    try:
        built = build_plan_fabrication(part, payload, sketch, compute_part_bodies(part), part.default_material)
    except PlanSketchError as error:
        raise HTTPException(status_code=422, detail=error.detail) from None
    feature = FabricationFeature(id=str(uuid.uuid4()), state=built.read.with_ups(built.state))
    part.add_feature(feature)
    answer = _feature_response(part, feature)
    member_bodies = {ident: [body_id_of(feature.id, piece) for piece in pieces] for ident, pieces in built.members.items()}
    return FabricationFromPlanResponse(**dict(answer), member_bodies=member_bodies)


def _get_fabrication_feature_or_404(part: Part, feature_id: str) -> FabricationFeature:
    feature = part.get_feature(feature_id)
    if not isinstance(feature, FabricationFeature):
        raise HTTPException(status_code=404, detail="Fabrication feature not found")
    return feature


@fabrication_router.get("/parts/{part_id}/fabrication-features/{feature_id}", response_model=FabricationFeatureResponse)
def get_fabrication_feature(part_id: str, feature_id: str) -> FabricationFeatureResponse:
    part = get_part_or_404(part_id)
    return _feature_response(part, _get_fabrication_feature_or_404(part, feature_id))


def _refuse_own_members(feature: Feature, state: FabricationState) -> None:
    """The edge of one of its own members: the graph leaves out an edge from a Feature to itself."""
    if any(s.line is not None and s.line.edge_ref is not None and base_feature_id(s.line.edge_ref.body_id) == feature.id for s in state.sources):
        raise _refusal("depends_on_this_feature", feature_id=feature.id)


@fabrication_router.put("/parts/{part_id}/fabrication-features/{feature_id}/state", response_model=FabricationFeatureResponse)
def put_fabrication_state(part_id: str, feature_id: str, payload: FabricationStateUpdate, request: Request) -> FabricationFeatureResponse:
    """The whole state, every time; so this is also Undo. A line that is gone is no reason to refuse it."""
    part = get_part_or_404(part_id)
    feature = _get_fabrication_feature_or_404(part, feature_id)
    sent = _as_it_was_named(feature, _state_to_domain(part, payload.state, feature))
    state = _with_stored_ups(sent, feature.state)
    _refuse_own_members(feature, state)
    candidate = FabricationFeature(id=feature.id, state=state)
    refuse_loop(part, candidate)
    edited = copy.copy(part)
    edited.features = [candidate if other.id == feature.id else other for other in part.features]
    bodies = bodies_before(edited, candidate)
    state = with_ways(state, feature.state, bodies)
    read, frame = made_frame(edited, state, bodies)
    for index, _, why in read.lost:
        line = state.sources[index].line
        if why == NOT_STRAIGHT and line.edge_ref.signature is None:  # not one that it had, and that was straight then
            raise _refusal("not_a_straight_line", source_id=state.sources[index].id)
    candidate.state = read.with_ups(_without_strangers(edited, state, sent, read))
    if payload.dry_run:
        request.state.document_unchanged = True  # for `SessionHooks`
        return _response(edited, candidate, dataclasses.replace(read, unsaved_up=frozenset()), frame, stored=part, numbered=payload.numbered)
    feature.state = candidate.state
    return _feature_response(part, feature, payload.numbered)


_OPTIONS = TypeAdapter(list[FabricationJointOption])


@fabrication_router.post("/parts/{part_id}/fabrication-features/{feature_id}/joint-options", response_model=list[FabricationJointOption])
def post_joint_options(part_id: str, feature_id: str, payload: FabricationJointOptionsRequest) -> Response:
    """Every joint that is possible where exactly these ends meet, with a picture of that corner. Empty when they do not meet any more. It
    changes nothing (`app.session_hooks._NON_MUTATING`)."""
    part = get_part_or_404(part_id)
    feature = _get_fabrication_feature_or_404(part, feature_id)
    lines = read_lines(part, feature.state, bodies_before(part, feature), frozenset()).lines
    try:
        found = joint_options(lines, feature.state.joints, feature.state.gap, payload.ends)
    except BUILD_ERRORS:
        logger.exception("The ways to make a corner could not be worked out")
        found = []
    options = [
        FabricationJointOption(
            ends=list(option.ends),
            kind=option.kind,
            order=list(option.order) if option.order is not None else None,
            radius=option.radius,
            chosen=option.in_force,
            warnings=[_warning(note) for note in option.notes],
            bodies=[FabricationOptionBody(member_id=member, mesh=keyed_mesh(shape, DEFAULT_MESH_QUALITY)[1]) for member, shape in option.bodies],
        )
        for option in found
    ]
    # As `router._part_mesh_response` does: by FastAPI every number would be copied first, and the lists of the mesh cache warned of.
    return Response(_OPTIONS.dump_json(options, warnings=False), media_type="application/json")


# --- The cut list ----------------------------------------------------------------------------------------------------------------------------


def _cut_list(part_id: str, asked: CutListRequest) -> tuple[list[Item], Buying, dict[str, int]]:
    part = get_part_or_404(part_id)
    try:
        listed = part_cut_list(part)
    except BUILD_ERRORS:  # the Part cannot be built (the kernel); an HTTPException says why by itself
        logger.exception("The cut list of a Part could not be made")
        raise _refusal("cut_list_failed") from None
    buying = bars_for(listed.items, asked.stock_mm, asked.by_section, asked.kerf_mm, asked.trim_mm)
    return listed.items, buying, listed.not_counted


def _of_what(of) -> dict:
    """The section and material of an item or a bar."""
    return {"section": of.section.name, "standard": of.section.standard, "material": of.material.name if of.material is not None else None}


@fabrication_router.post("/parts/{part_id}/cut-list", response_model=CutListResponse)
def post_cut_list(part_id: str, payload: CutListRequest) -> CutListResponse:
    """Over every fabrication of the Part, with the copies made of its members. It changes nothing (`app.session_hooks._NON_MUTATING`)."""
    items, buying, not_counted = _cut_list(part_id, payload)
    masses = [item.mass_total for item in items]
    return CutListResponse.model_validate(
        {
            "items": [
                {
                    **_of_what(item),
                    "item": item.item,
                    "quantity": item.quantity,
                    "length_mm": item.length,
                    "ends": [dataclasses.asdict(end) for end in item.ends],
                    "mass_each_kg": item.mass_each,
                    "mass_total_kg": item.mass_total,
                    "body_ids": item.body_ids,
                    "handed": item.handed,
                }
                for item in items
            ],
            "bars": [
                {
                    **_of_what(bar),
                    "stock_mm": bar.stock,
                    "quantity": bar.quantity,
                    "pieces": [{"item": item, "length_mm": length} for item, length in bar.pieces],
                    "offcut_mm": bar.offcut,
                }
                for bar in buying.bars
            ],
            "too_long": [{**_of_what(item), "item": item.item, "quantity": item.quantity, "length_mm": item.length} for item in buying.too_long],
            "totals": {
                "mass_kg": None if None in masses else sum(masses),
                "length_mm": sum(item.length * item.quantity for item in items),
                "bars": sum(bar.quantity for bar in buying.bars),
                "least_bars": buying.least_bars,
            },
            "not_counted": [{"feature_id": feature_id, "count": count} for feature_id, count in not_counted.items()],
        }
    )


@fabrication_router.post("/parts/{part_id}/cut-list.csv")
def post_cut_list_file(part_id: str, payload: CutListRequest) -> Response:
    items, buying, not_counted = _cut_list(part_id, payload)
    return Response(
        csv_file(items, buying, sum(not_counted.values())),
        media_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": 'attachment; filename="cut-list.csv"'},
    )
