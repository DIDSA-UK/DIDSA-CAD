"""3D sketch HTTP routes (docs/3d-sketch-worker-briefs.md, "Agreed between sessions"): make, read, edit, and put a whole state back. Split out
of `app/document/router.py` like `gears_routes.py`; do not import this module directly, `router.py` includes `sketch_3d_router` after its own
definitions. What an edit does is `app.sketch3d.steps`; what a sketch follows is worked out in `app.document.sketch_3d`."""

from __future__ import annotations

import dataclasses
import uuid
from dataclasses import dataclass, field

from fastapi import APIRouter, HTTPException, Request

from app.document.ai_plan_schemas import Sketch3DStep
from app.document.ai_plan_sketch_3d import PlanSketchError, build as build_plan_sketch
from app.document.extrude import refuse_loop
from app.document.feature_insert import held_back_features, takes_insert_before
from app.document.graph import build_feature_graph, sketch_3d_part_dependency, transitive_dependents
from app.document.models import Feature, Part, Sketch3DFeature, Sketch3DPartRef
from app.document.part_bodies import PartBodies
from app.document.router import (
    _feature_response,
    _plane_ref_to_domain,
    _plane_ref_to_schema,
    _subshape_ref_to_domain,
    _subshape_ref_to_schema,
)
from app.document.schemas import (
    Sketch3DEditRequest,
    Sketch3DFeatureCreate,
    Sketch3DFeatureResponse,
    Sketch3DPartRefSchema,
    Sketch3DStateSchema,
    Sketch3DStateUpdate,
    Sketch3DStepSchema,
)
from app.document.sketch_3d import (
    LOST,
    SolvedSketch3D,
    items_with_part,
    planes_of_sizes,
    resolve_part_ref,
    solve_sketch,
)
from app.document.store import get_part_or_404
from app.document.subshape_identity import _rebuild, bodies_before_feature
from app.sketch3d import steps as sketch_steps
from app.sketch3d.equations import measure, positions
from app.sketch3d.models import SAME_PLACE, Bend3D, Line3D, PlaneAt, Point3D, Relation3D, Resolved, Size3D, Sketch3D, Sketch3DError
from app.sketch3d.steps import Answer
from app.sketch3d.validate import check_state, refuse

sketch_3d_router = APIRouter()

_SHAPES = ("edge", "vertex", "circle_centre", "edge_middle")
_NOTHING_LEFT_OUT: frozenset[str] = frozenset()


# --- Schemas to the sketch and back ---------------------------------------------------------------------------------------------------


def _part_ref_to_domain(schema: Sketch3DPartRefSchema) -> Sketch3DPartRef:
    shapes = {name: getattr(schema, name) for name in _SHAPES}
    ref = Sketch3DPartRef(
        plane=_plane_ref_to_domain(schema.plane) if schema.plane is not None else None,
        **{name: _subshape_ref_to_domain(shape) for name, shape in shapes.items() if shape is not None},
    )
    if ref == Sketch3DPartRef() or not ref.is_well_formed():
        raise refuse("wrong_part")
    return ref


def _part_ref_to_schema(ref: Sketch3DPartRef) -> Sketch3DPartRefSchema:
    shapes = {name: getattr(ref, name) for name in _SHAPES}
    return Sketch3DPartRefSchema(
        plane=_plane_ref_to_schema(ref.plane) if ref.plane is not None else None,
        **{name: _subshape_ref_to_schema(shape) for name, shape in shapes.items() if shape is not None},
    )


def _state_to_domain(schema: Sketch3DStateSchema) -> Sketch3D:
    """Raises `Sketch3DError` for a state that is not a sketch. Whether it is solved is not asked."""

    def item(kind, one):
        part = _part_ref_to_domain(one.part) if one.part is not None else None
        return kind(**{**dict(one), "points": list(one.points), "lines": list(one.lines), "part": part})

    state = Sketch3D(
        points=[Point3D(**dict(point)) for point in schema.points],
        lines=[Line3D(**dict(line)) for line in schema.lines],
        bends=[Bend3D(**dict(bend)) for bend in schema.bends],
        relations=[item(Relation3D, relation) for relation in schema.relations],
        sizes=[item(Size3D, size) for size in schema.sizes],
    )
    check_state(state)
    return state


def _state_to_schema(state: Sketch3D) -> Sketch3DStateSchema:
    def item(one) -> dict:
        data = {f.name: getattr(one, f.name) for f in dataclasses.fields(one)}
        return {**data, "part": _part_ref_to_schema(one.part) if one.part is not None else None}

    return Sketch3DStateSchema(
        points=[dataclasses.asdict(point) for point in state.points],
        lines=[dataclasses.asdict(line) for line in state.lines],
        bends=[dataclasses.asdict(bend) for bend in state.bends],
        relations=[item(relation) for relation in state.relations],
        sizes=[item(size) for size in state.sizes],
    )


def _step_to_domain(schema: Sketch3DStepSchema) -> dict:
    """The step as `app.sketch3d.steps` takes it. A field sent as null is one that was not sent, but where null says something."""
    step = {name: getattr(schema, name) for name in schema.model_fields_set}
    step = {name: value for name, value in step.items() if value is not None or name in ("radius", "label")}
    if "points" in step and isinstance(step["points"], dict) != (schema.op == "move"):
        raise refuse("wrong_shape")
    if "part" in step:
        step["part"] = _part_ref_to_domain(step["part"])
    return step


def _refused(error: Sketch3DError) -> HTTPException:
    return HTTPException(status_code=422, detail=error.detail)


# --- Reading --------------------------------------------------------------------------------------------------------------------------


def _bodies_before(part: Part, feature: Sketch3DFeature) -> PartBodies:
    """The Bodies the sketch follows. None when what comes before it cannot be built: the sketch can still be read, and what it follows is
    then reported as lost."""
    try:
        return bodies_before_feature(part, feature.id)
    except (HTTPException, RuntimeError):  # RuntimeError: OCCT, in a Feature before it
        return PartBodies()


def _response(part: Part, feature: Sketch3DFeature, answer: Answer, lost: dict[str, str]) -> Sketch3DFeatureResponse:
    paths = {}
    for name in ("relations", "sizes"):
        for index, item in enumerate(getattr(answer.state, name)):
            if item.id in lost:
                paths[f"state.{name}[{index}].part.{_path_in(item.part)}"] = lost[item.id]
    return Sketch3DFeatureResponse(
        id=feature.id,
        state=_state_to_schema(answer.state),
        solved=answer.solved,
        freedoms=answer.freedoms,
        free_point_ids=answer.free_point_ids,
        shared=answer.shared,
        dropped=answer.dropped,
        made=answer.made,
        warnings=answer.warnings,
        locked=part.is_locked(feature.id),
        produces=feature.produces,
        has_lost_reference=bool(paths),
        lost_references=list(paths),
        reference_reasons=paths,
    )


def _path_in(ref: Sketch3DPartRef) -> str:
    """Where the reference is in a `part`, in the words `refresh_feature_subshape_refs` uses, so that one loss is reported once."""
    if ref.plane is None:
        return next(name for name in _SHAPES if getattr(ref, name) is not None)
    return "plane.face_ref" if ref.plane.face_ref is not None else "plane"


def sketch_3d_feature_response(part: Part, feature: Sketch3DFeature) -> Sketch3DFeatureResponse:
    """The sketch as it is in the Part now: for the feature list, too."""
    solved = solve_sketch(part, feature, _bodies_before(part, feature), _NOTHING_LEFT_OUT)
    return _response(part, feature, solved.answer, solved.lost)


def _refuse_later(ref: Sketch3DPartRef, later: list[Feature]) -> None:
    """`reference_not_upstream` for something made after the sketch in the tree, as an Extrude refuses it: the rebuild would run the sketch,
    and all that is made along it, after that. One that is stored already is let through."""
    if sketch_3d_part_dependency(ref) in {feature.id for feature in later}:
        raise refuse("reference_not_upstream")


def _after(part: Part, feature: Sketch3DFeature) -> list[Feature]:
    return part.features[part.features.index(feature) + 1 :]


# --- Saving ---------------------------------------------------------------------------------------------------------------------------


@dataclass
class _Had:
    """What a sketch had before its edits, so that Undo and Cancel get back the same corner or face and not whatever has its index now
    (a request names it by index only), and the plane a size was measured from. By relation and size id: an id is used once, and what a
    relation takes from the Part never changes. That is why this does not go by index, as `remember_replaced_refs` does: an index in an
    old state may have moved on since. Kept on the Feature but not a field of it, so not saved and not part of the body cache."""

    parts: dict[str, Sketch3DPartRef] = field(default_factory=dict)
    planes: dict[str, list[PlaneAt]] = field(default_factory=dict)  # the latest first


def _had(feature: Sketch3DFeature) -> _Had:
    """What `feature` has had, with what it has now."""
    had: _Had = feature.__dict__.setdefault("_had", _Had())
    had.parts.update({item.id: item.part for item in items_with_part(feature.state)})
    for size_id, plane in feature.planes.items():
        known = had.planes.setdefault(size_id, [])
        if plane in known:
            known.remove(plane)
        known.insert(0, plane)
    return had


def _save(feature: Sketch3DFeature, state: Sketch3D, planes: dict[str, PlaneAt]) -> None:
    _had(feature)
    feature.state, feature.planes = state, planes


def _but_for_index(ref: Sketch3DPartRef) -> Sketch3DPartRef:
    return _rebuild(ref, "", lambda _, shape: dataclasses.replace(shape, index=0))


def _put_back_parts(had: _Had, state: Sketch3D) -> None:
    for item in items_with_part(state):
        known = had.parts.get(item.id)
        if known is not None and _but_for_index(known) == _but_for_index(item.part):
            item.part = known


def _put_back_planes(had: _Had, state: Sketch3D, now: Resolved) -> dict[str, PlaneAt]:
    """For each `to_plane` size, the plane its point was solved against: the one the point is that far from. A state does not say, and
    the plane may have moved since it was made."""
    planes = planes_of_sizes(state, now, {})
    at = positions(state)
    for size in state.sizes:
        if size.kind == "to_plane":
            for plane in had.planes.get(size.id, []):
                if abs(measure(size, at, {}, {size.id: plane}) - size.value) < SAME_PLACE:
                    planes[size.id] = plane
                    break
    return planes


# --- The calls ------------------------------------------------------------------------------------------------------------------------


@sketch_3d_router.post("/parts/{part_id}/sketch-3d-features", response_model=Sketch3DFeatureResponse, status_code=201)
@takes_insert_before
def create_sketch_3d_feature(part_id: str, payload: Sketch3DFeatureCreate) -> Sketch3DFeatureResponse:
    """Makes a 3D sketch, empty or from a whole `state`. Nothing can depend on it yet, so it cannot make a loop."""
    part = get_part_or_404(part_id)
    try:
        state = _state_to_domain(payload.state) if payload.state is not None else Sketch3D()
        for item in items_with_part(state):
            _refuse_later(item.part, held_back_features(part))
    except Sketch3DError as error:
        raise _refused(error) from None
    feature = Sketch3DFeature(id=str(uuid.uuid4()), state=state)
    part.add_feature(feature)
    solved = solve_sketch(part, feature, _bodies_before(part, feature), _NOTHING_LEFT_OUT)
    feature.planes = planes_of_sizes(state, solved.resolved, {})
    return _feature_response(part, feature)


@sketch_3d_router.post("/parts/{part_id}/ai-sketch-3d-features", response_model=Sketch3DFeatureResponse, status_code=201)
@takes_insert_before
def create_sketch_3d_feature_from_plan(part_id: str, payload: Sketch3DStep) -> Sketch3DFeatureResponse:
    """Makes the 3D sketch of an AI plan's `sketch_3d` step: what the dry run checked, built the same way (`ai_plan_sketch_3d`)."""
    part = get_part_or_404(part_id)
    try:
        state = build_plan_sketch(payload).state
    except PlanSketchError as error:
        raise HTTPException(status_code=422, detail=error.detail) from None
    feature = Sketch3DFeature(id=str(uuid.uuid4()), state=state)
    part.add_feature(feature)
    return _feature_response(part, feature)


def _get_sketch_3d_feature_or_404(part: Part, feature_id: str) -> Sketch3DFeature:
    feature = part.get_feature(feature_id)
    if not isinstance(feature, Sketch3DFeature):
        raise HTTPException(status_code=404, detail="3D sketch feature not found")
    return feature


@sketch_3d_router.get("/parts/{part_id}/sketch-3d-features/{feature_id}", response_model=Sketch3DFeatureResponse)
def get_sketch_3d_feature(part_id: str, feature_id: str) -> Sketch3DFeatureResponse:
    part = get_part_or_404(part_id)
    return _feature_response(part, _get_sketch_3d_feature_or_404(part, feature_id))


def _read_steps(part: Part, feature: Sketch3DFeature, schemas: list[Sketch3DStepSchema], bodies: PartBodies) -> tuple[list[dict], Resolved]:
    """The steps, and what each new `part` is now. One that is lost is left out, and `steps.edit` refuses its step."""
    after = transitive_dependents(build_feature_graph(part), feature.id)
    steps, resolved = [], {}
    for index, schema in enumerate(schemas):
        try:
            step = _step_to_domain(schema)
            ref = step.get("part")
            if ref is not None and "id" in step:
                if sketch_3d_part_dependency(ref) in after:
                    raise Sketch3DError("depends_on_this_feature")
                _refuse_later(ref, _after(part, feature))
                where = resolve_part_ref(part, bodies, ref, _NOTHING_LEFT_OUT)
                if not isinstance(where, str):
                    resolved[step["id"]] = where
                elif where != LOST:
                    raise refuse(where)
        except Sketch3DError as error:
            error.detail["index"] = index
            raise
        steps.append(step)
    return steps, resolved


@sketch_3d_router.post("/parts/{part_id}/sketch-3d-features/{feature_id}/edit", response_model=Sketch3DFeatureResponse)
def edit_sketch_3d_feature(part_id: str, feature_id: str, payload: Sketch3DEditRequest, request: Request) -> Sketch3DFeatureResponse:
    """Does the steps in order and solves once: all of it, or nothing. They start from the sketch as it is in the Part now, so a saved edit
    also saves where it had followed the Part to."""
    part = get_part_or_404(part_id)
    feature = _get_sketch_3d_feature_or_404(part, feature_id)
    bodies = _bodies_before(part, feature)
    now: SolvedSketch3D = solve_sketch(part, feature, bodies, _NOTHING_LEFT_OUT)
    try:
        steps, resolved = _read_steps(part, feature, payload.steps, bodies)
        resolved = {**now.resolved, **resolved}
        # A sketch that could not follow the Part is still where it was, and so are the sides its points are on.
        answer = sketch_steps.edit(now.answer.state, steps, resolved, before=None if now.answer.solved else feature.planes)
        check_state(answer.state)  # so that nothing is saved that a file could not be opened with
    except Sketch3DError as error:
        raise _refused(error) from None
    if payload.dry_run:
        request.state.document_unchanged = True  # for `SessionHooks`
        return _response(part, feature, answer, now.lost)
    _save(feature, answer.state, planes_of_sizes(answer.state, resolved, feature.planes))
    response = _feature_response(part, feature)
    response.dropped, response.made, response.warnings = answer.dropped, answer.made, answer.warnings
    return response


@sketch_3d_router.put("/parts/{part_id}/sketch-3d-features/{feature_id}/state", response_model=Sketch3DFeatureResponse)
def put_sketch_3d_state(part_id: str, feature_id: str, payload: Sketch3DStateUpdate) -> Sketch3DFeatureResponse:
    """Puts a whole state back, for Undo and Cancel. Checked, not solved; but the answer is, as every answer, the sketch in the Part now."""
    part = get_part_or_404(part_id)
    feature = _get_sketch_3d_feature_or_404(part, feature_id)
    had = _had(feature)
    try:
        state = _state_to_domain(payload.state)
        _put_back_parts(had, state)
        refuse_loop(part, candidate := Sketch3DFeature(id=feature.id, state=state))
        for item in items_with_part(state):
            if item.part is not had.parts.get(item.id):
                _refuse_later(item.part, _after(part, feature))
    except Sketch3DError as error:
        raise _refused(error) from None
    now = solve_sketch(part, candidate, _bodies_before(part, feature), _NOTHING_LEFT_OUT)
    _save(feature, state, _put_back_planes(had, state, now.resolved))
    return _feature_response(part, feature)
